# Mission Control, internal pilot: xmsg's session issuer turned on in the existing
# fleet-observer collector (sini.collector, applications/dev/ai/mcp/xmsg.nix
# federation.collector), which already polls every node it may observe over the
# tailnet. The collector keeps its sources, identity and introspection login; this adds
# the `mission_control` issuer (docs: operations/fleet-observer.mdx, "Mission Control
# issuer") and serves it to the LAN with web_tls.
#
# Path: browser -> mc.json64.dev (internal DNS only, the cluster record in
# kubernetes/services/ai/mission-control.nix) -> axon gateway (terminates TLS, re-encrypts
# to this host, host-upstreams' "https" protocol) -> the collector on this host's LAN
# address. Mission Control does its own OIDC (the kanidm confidential client
# `mission-control`, admins only), so the gateway runs no OIDC filter. Lifecycle commands
# (dispatch, stop) are on for this node's executor (owner, 2026-12-05).
#
# Two things the home-manager module cannot express, so the unit is overridden here:
#   - `--listen`: the module passes only --config and --state-dir;
#   - the allowlist (the owner's verified email) inline in a config the module writes
#     to the Nix store. ExecStartPre renders the config at runtime (0600) instead,
#     reading the allowlist from its agenix secret.
#
# This host is in another environment than the gateway's cluster (cortex is dev, axon
# prod), so the record, the names, the issuer and the client secret are the cluster
# environment's, named explicitly; the environment-scoped k3s-nodes is empty here.
#
# The certificate is the cluster environment's name, so it is ordered with that
# environment's DNS token (this host's own environment token is not valid for it). The
# collector runs as a user service whose manager predates any new group, so it cannot
# read the key through a group: a root oneshot copies the pair into /run (owned by sini,
# 0600) at boot and after each renewal, and a user path unit restarts the collector
# when the key changes (it has no live reload).
#
# Later unit (not here): the collector in a pod on axon, as a fleet-level collector
# entry independent of this host, with tailnet egress or node-relay sources.
{
  den,
  lib,
  config,
  ...
}:
let
  port = 9428;
  cluster = config.den.clusters.axon;
  prod = config.den.environments.${cluster.environment};
  domain = prod.getDomainFor "mc";
  # Mission Control runs as the cluster's pod instead (kubernetes/services/ai/mission-control.nix):
  # this host then serves none of it.
  inCluster = cluster.settings.kubernetes.services.ai.mission-control.collector.enable;
in
{
  den.aspects.services.ai.mission-control = {
    includes = [ den.aspects.services.security.acme ];

    gateway-upstreams =
      { environment, host, ... }:
      {
        # No environment withdraws the record from every gateway once the pod serves the name.
        environment = if inCluster then null else cluster.environment;
        host = host.name;
        name = "${host.name}-mission-control";
        address = environment.addressOn "default" host;
        inherit port;
        proxyProtocol = false;
        protocol = "https";
        exclude = [ ];
        # The name's DNS belongs to the cluster record (internal only); this host
        # publishes none.
        domains = [ domain ];
        # GET / is the static sign-in shell.
        healthPath = "/";
      };

    age-secrets =
      _:
      let
        # The kanidm persons Mission Control admits, by their mail as kanidm provisions it
        # (services/security/kanidm.nix: identity.email, else <name>@<mail domain>): the
        # owner's login person json, and shuo (admins, owner 2026-12-05).
        mailOf =
          name:
          let
            u = den.users.registry.${name} or { };
          in
          if (u.identity.email or null) != null then u.identity.email else "${name}@${prod.email.domain}";
        allowed = map mailOf [
          "json"
          "shuo"
        ];
      in
      {
        age.secrets = lib.optionalAttrs (!inCluster) {
          # The cluster environment's DNS token, for this name's certificate only.
          mission-control-cloudflare-api-key = {
            rekeyFile = prod.secretPath + "/cloudflare-api-key.age";
          };
          # The same secret kanidm holds for the client (kanidm.nix mkOidcSecret).
          mission-control-oidc-client-secret = {
            rekeyFile = prod.secretPath + "/oidc/mission-control-oidc-client-secret.age";
            owner = "sini";
            generator = {
              tags = [ "oidc" ];
              script = "rfc3986-secret";
            };
          };
          # Mission Control's key for refresh tokens it stores (32 random bytes, 0600,
          # apart from the collector's database): offline access and the daily upstream
          # re-validation, so a kanidm group removal ends sessions promptly.
          mission-control-upstream-token-key = {
            rekeyFile = prod.secretPath + "/mission-control/upstream-token-key.age";
            owner = "sini";
            generator.script = { pkgs, ... }: "${pkgs.coreutils}/bin/head -c 32 /dev/urandom";
          };
          # Kept out of the rendered config: the collector's allowlist.
          mission-control-allowlist = {
            rekeyFile = prod.secretPath + "/mission-control/allowlist.age";
            owner = "sini";
            # One address per line.
            generator.script = { ... }: "printf '%s\\n' ${lib.escapeShellArgs allowed}";
          };
        };
      };

    nixos =
      {
        config,
        environment,
        host,
        pkgs,
        ...
      }:
      let
        address = environment.addressOn "default" host;
        certDir = config.security.acme.certs.${domain}.directory;
        # The gateway's source address: Cilium masquerades pod egress outside the pod
        # CIDR to the node IP (services/networking/gateway-upstream.nix); the axon nodes
        # are on the cluster's control-plane network.
        nodes = cluster.networks.control-plane.cidr;
      in
      lib.mkIf (!inCluster) {
        security.acme.certs.${domain} = {
          credentialFiles.CLOUDFLARE_DNS_API_TOKEN_FILE =
            config.age.secrets.mission-control-cloudflare-api-key.path;
          reloadServices = [ "xmsg-mission-control-tls.service" ];
        };
        # The pair for the collector, owned by sini (see the header).
        systemd.services.xmsg-mission-control-tls = {
          description = "Copy Mission Control's certificate for the fleet observer";
          wantedBy = [ "multi-user.target" ];
          after = [ "acme-${domain}.service" ];
          wants = [ "acme-${domain}.service" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            [ -r ${certDir}/key.pem ] || exit 0
            ${pkgs.coreutils}/bin/install -d -m 700 -o sini -g users /run/xmsg-mission-control
            ${pkgs.coreutils}/bin/install -m 600 -o sini -g users ${certDir}/fullchain.pem ${certDir}/key.pem /run/xmsg-mission-control/
          '';
        };
        # The gateway only; not in allowedTCPPorts.
        networking.firewall.extraInputRules = ''
          ip saddr ${nodes} ip daddr ${address} tcp dport ${toString port} accept
        '';
      };

    homeLinux =
      {
        config,
        osConfig,
        environment,
        host,
        pkgs,
        ...
      }:
      let
        kanidm = prod.getDomainFor "kanidm";
        address = environment.addressOn "default" host;
        oc = config.programs.xmsg.observeCollector;
        tlsDir = "/run/xmsg-mission-control";
        base = pkgs.writeText "xmsg-mission-control-collector.json" (
          builtins.toJSON (
            # Mission Control's own OIDC replaces the collector's bearer `auth`, which the
            # collector ignores beside `mission_control` and refuses from xmsg-ufv4 on.
            removeAttrs oc.config [ "auth" ]
            // {
              # History kept for inactive sessions: 90 days (default 7, max 365).
              retention_after_inactive_secs = 90 * 86400;
              web_tls = {
                cert = "${tlsDir}/fullchain.pem";
                key = "${tlsDir}/key.pem";
              };
              mission_control = {
                public_origin = "https://${domain}";
                issuer = "https://${kanidm}/oauth2/openid/mission-control";
                client_id = "mission-control";
                client_secret_file = osConfig.age.secrets.mission-control-oidc-client-secret.path;
                redirect_uri = "https://${domain}/login/callback";
                # Filled in at start from the agenix secret.
                allowlist = [ ];
                native_client_id = "xmsg-tui";
                # Artemis's review accounts, one per preset, fleet scope, until the review moves
                # to staging (owner, 2026-12-07: "trust and grant artemis direct access while we
                # develop"). The owner preset is full parity, launch_unsafe included (owner's
                # explicit choice). Revoke in one step: revert this change (accounts, group,
                # client mapping and these grants), deploy axon-01 and cortex, then run
                # `xmsg observe-collector admin --state-dir <state> apply-grant-policy`; a
                # changed or removed grant revokes the matching sessions and native credentials.
                grants =
                  map
                    (
                      preset:
                      {
                        name = "artemis-mc-${preset}";
                        # Redeemed through an owner-minted invite link (Mission Control's reviewer
                        # invites), not a Kanidm sign-in: Kanidm here is passkey-only.
                        match.reviewer = "artemis-mc-${preset}";
                        inherit preset;
                        expires_at = 1797811200;
                      }
                      // lib.optionalAttrs (preset != "owner") { scope = [ { kind = "fleet"; } ]; }
                    )
                    [
                      "owner"
                      "operator"
                      "approver"
                      "viewer"
                    ];
                # Offline access and the daily upstream re-validation.
                request_offline_access = true;
                upstream_token_key_file = osConfig.age.secrets.mission-control-upstream-token-key.path;
                # This node's executor sessions, with lifecycle control from the web UI
                # (owner, 2026-12-05: controls on fleet-wide). The socket path is filled in
                # at start.
                executor = {
                  node = "sini.cortex";
                  observe = true;
                  # decide: Approve/Deny on executor-parked approvals, through the
                  # executor's approval channel (socket filled in at start).
                  commands = [
                    "dispatch"
                    "stop"
                    "decide"
                  ];
                  approval_credential_file = "${config.xdg.stateHome}/xmsg-executor/approval-proof";
                  poll_ms = 5000;
                };
                # The owner-only live view of an executor session (owner's Mission Control
                # grant). The socket path is filled in at start, as for `executor`.
                live_view = {
                  node = "sini.cortex";
                  poll_ms = 1000;
                };
                # Browser send to an observed Claude session goes through this host's
                # daemon (`serve --activity`); the socket path is filled in at start.
                send = { };
              };
            }
          )
        );
        prepare = pkgs.writeShellScript "xmsg-mission-control-prepare" ''
          set -eu
          umask 077
          PATH=${
            lib.makeBinPath [
              pkgs.coreutils
              pkgs.jq
            ]
          }
          rt="$XDG_RUNTIME_DIR/xmsg-mission-control"
          mkdir -p "$rt"
          chmod 700 "$rt"
          if [ ! -r ${tlsDir}/key.pem ]; then
            echo "mission-control: ${domain}'s certificate is not issued yet" >&2
            exit 1
          fi
          jq --rawfile allow ${osConfig.age.secrets.mission-control-allowlist.path} \
            --arg exec "$XDG_RUNTIME_DIR/xmsg-executor/lifecycle.sock" \
            --arg approval "$XDG_RUNTIME_DIR/xmsg-executor/approval.sock" \
            --arg http "$XDG_RUNTIME_DIR/xmsg/http.sock" \
            '.mission_control.allowlist = [$allow | split("\n")[] | select(length > 0)]
             | .mission_control.executor.lifecycle_socket = $exec
             | .mission_control.executor.approval_socket = $approval
             | .mission_control.live_view.lifecycle_socket = $exec
             | .mission_control.send.http_socket = $http' ${base} > "$rt/collector.json.new"
          mv -f "$rt/collector.json.new" "$rt/collector.json"
        '';
      in
      lib.mkIf (!inCluster) {
        systemd.user.services.xmsg-observe-collector = {
          Unit.X-Restart-Triggers = [ "${base}" ];
          Service = {
            ExecStartPre = "${prepare}";
            ExecStart = lib.mkForce (
              lib.escapeShellArgs [
                "${config.programs.xmsg.package}/bin/xmsg"
                "observe-collector"
                "--config"
                "%t/xmsg-mission-control/collector.json"
                "--state-dir"
                oc.stateDir
                "--listen"
                "${address}:${toString port}"
              ]
            );
            # Until the certificate is first issued.
            RestartSec = 30;
          };
        };
        # A renewed pair takes effect on restart only.
        systemd.user.paths.xmsg-mission-control-tls = {
          Unit.Description = "Restart the fleet observer when Mission Control's certificate changes";
          Path.PathChanged = "${tlsDir}/key.pem";
          Install.WantedBy = [ "paths.target" ];
        };
        systemd.user.services.xmsg-mission-control-tls = {
          Unit.Description = "Restart the fleet observer for a renewed certificate";
          Service = {
            Type = "oneshot";
            ExecStart = "${pkgs.systemd}/bin/systemctl --user try-restart xmsg-observe-collector.service";
          };
        };
      };
  };
}
