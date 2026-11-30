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
      { host, config, ... }:
      let
        owner = host.system-owner;
        home = config.users.users.${owner}.home;
        # The owner's daemon serves its sockets at fixed paths here, so genie's units (env,
        # BindPaths, the readiness wait) never depend on the managed namespace or the
        # legacy <rt>/xmsg link (xmsg-opj0).
        xmsgSockets = "/run/user/${toString config.users.users.${owner}.uid}/xmsg-sockets";
        node = "${owner}.${host.name}";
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
            keyFile = "${home}/.config/hyperqwen/api-key";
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

        # guard.enable also declares a local genie-guard unit; screening stays on, the
        # unit does not.
        systemd.services.genie-guard.enable = false;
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
