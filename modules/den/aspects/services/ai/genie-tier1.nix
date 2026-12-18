# genie-tier1: genie-agent's Tier 1 (github:sini/genie-agent, nixosModules.default), the
# composition root that answers @genie mentions routed to it (plan GI-5). It runs as
# the system owner and registers as the service `genie` on the owner's xmsg bus, beside
# the bot; matrix-xmsg routes rooms to it per room (services/matrix-xmsg.nix
# `roomRoutes`).
#
#   model      hyperqwen on cortex-cuda, keyed by the owner's hyperqwen-client secret,
#              loaded by systemd as a credential (never in the store)
#   guard-in   the pod guard, the bot's own (kubernetes/services/ai/genie-guard.nix);
#              the module's local genie-guard unit stays off, since the owner's bus
#              already serves `genie-guard` (mcp/xmsg.nix)
#   guard-out  on, against the same model
#   experts    genie-support, unless the host includes genie-experts (GI-6)
{ inputs, lib, ... }:
let
  stateDir = "/var/lib/genie-agent";
in
{
  den.aspects.services.ai.genie-tier1 = {
    nixos =
      {
        host,
        config,
        pkgs,
        ...
      }:
      let
        owner = host.system-owner;
        home = config.users.users.${owner}.home;
        # The owner's daemon serves its sockets at fixed paths here, so genie's units (env,
        # BindPaths, the readiness wait) never depend on the managed namespace or the
        # legacy <rt>/xmsg link (xmsg-opj0).
        xmsgSockets = "/run/user/${toString config.users.users.${owner}.uid}/xmsg-sockets";
        node = "${owner}.${host.name}";
        keyFile = "${home}/.config/hyperqwen/api-key";
        preserve.serviceConfig.RuntimeDirectoryPreserve = "yes";
      in
      {
        imports = [ inputs.genie-agent.nixosModules.default ];

        services.genie-agent = {
          enable = true;
          user = owner;
          xmsgSocket = config.home-manager.users.${owner}.programs.xmsg.server.sockets.dir;
          inherit stateDir;
          model = {
            baseUrl = "http://10.9.2.2:18020/v1";
            id = "qwen3.8-27b";
            inherit keyFile;
          };
          tier1.searxngUrl = host.settings.applications.dev.ai.mcp.searxng.endpoint;
          hindsightUrl = "http://10.11.0.20:8888";
          s3 = null;
          guardRef = "genie-guard@genie-guard.genie";
          experts = {
            public = lib.mkDefault "genie-support@${node}";
            trusted = lib.mkDefault "genie-support@${node}";
          };
        };

        home-manager.users.${owner}.programs.xmsg.server.sockets.dir = xmsgSockets;

        systemd.services = {
          # guard.enable also declares a local genie-guard unit; screening stays on, the
          # unit does not.
          genie-guard.enable = false;

          # The model key is the owner's home-manager agenix secret, decrypted inside
          # user@<uid> a few seconds after genie-agent's first start at boot, so its
          # LoadCredential failed with 243/CREDENTIALS (bitstream, 2026-12-18). Wait for it,
          # bounded; on timeout genie-agent starts anyway and Restart= retries as before.
          genie-agent-key-wait = {
            description = "Wait for genie-agent's model key (the owner's agenix secret)";
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = pkgs.writeShellScript "genie-agent-key-wait" ''
                for _ in $(${pkgs.coreutils}/bin/seq 120); do
                  [ -r ${lib.escapeShellArg keyFile} ] && exit 0
                  ${pkgs.coreutils}/bin/sleep 1
                done
                echo "genie-agent-key-wait: ${keyFile} not readable after 120s" >&2
              '';
            };
          };

          # All genie units share RuntimeDirectory=genie-agent: a failed start of one removed
          # /run/genie-agent while another set up its namespace (226/NAMESPACE). Keep it.
          genie-agent = preserve // {
            wants = [ "genie-agent-key-wait.service" ];
            after = [ "genie-agent-key-wait.service" ];
          };
        }
        // lib.optionalAttrs config.services.genie-agent.experts.enable (
          lib.mergeAttrsList (
            map
              (tier: {
                # A dispatcher Requires= its herdr, so a herdr that fails at boot cancels the
                # dispatcher's start, and Restart= never retries a dependency failure. Upholds=
                # starts the dispatcher whenever its herdr is active again.
                "genie-herdr@${tier}" = preserve // {
                  upholds = [ "genie-dispatcher@${tier}.service" ];
                };
                "genie-dispatcher@${tier}" = preserve;
              })
              [
                "public"
                "trusted"
              ]
          )
        );
      };

    persist =
      { host, ... }:
      {
        directories = [
          {
            directory = stateDir;
            user = host.system-owner;
            group = "users";
            mode = "0700";
          }
        ];
      };
  };
}
