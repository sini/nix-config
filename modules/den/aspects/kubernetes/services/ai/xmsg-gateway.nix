# xmsg-mcp-gateway as a pod (github:sini/xmsg-mcp-gateway, xmsg-design's gateway
# edge-alignment amendment §2.1–2.4): an OAuth-protected MCP endpoint whose messaging
# node is an xmsg leaf in the same pod, the genie-guard.nix pattern. The leaf's hubs are
# the system owner's xmsg on the `hub` host and on each `extraHubs` host; senders there
# address the gateway as `xmsg-gateway@xmsg-gateway.xmsg-gateway`, each hub queues those
# sends in the leaf's mailbox, and the gateway commits them to custody and wakes the
# owner's ChatGPT subscription (MCP Events). The gateway sends and replies through the
# leaf's agent.sock. A leaf reaches only the nodes in its peers file, and a node delivers
# only to its own sessions, so every node whose sessions the gateway addresses is a hub.
#
# Two inbound paths. MCP: the tunnel-client sidecar (settings.tunnel) on loopback.
# OAuth discovery and the gateway's authorization server: public HTTPS through
# envoy-gateway, on an HTTPRoute that carries only those paths (everything else,
# /mcp included, 404s at the edge). The listener binds the pod network for envoy
# (allow_non_loopback_bind, serving.md "Exposure and request protection"), and a
# CiliumNetworkPolicy admits only the gateways namespace to it.
#
# One uid on every container: the leaf admits register.sock and agent.sock callers by
# SO_PEERCRED uid, and the gateway's messaging.xmsg.daemon_uid must equal the leaf's.
# 10001 is the gateway image's own user.
#
# The gateway refuses group- or world-accessible credential files and a state
# directory others can write, and its Events key must be exactly 0600 and owned by
# the owner of its directory. Kubernetes Secret files are root-owned, so the chart's
# `prepare` initContainer (busybox, as this uid) copies the secrets into a memory
# emptyDir directory it owns (lookup secret 0400, Events key 0600), and makes the PVC's
# state directories 0700. The PVC keeps fsGroupChangePolicy OnRootMismatch, so kubelet
# never re-adds group write to them on a later mount. The gateway itself refuses an
# Events key that is not 32 bytes (event_store.rs), at the first migrate-events.
#
# Grant store (events.md "Configure and migrate", serving.md). The chart's bootstrap
# runs on the real store: `init --if-needed` creates it only when absent (an existing
# one prints `already initialized` after a read-only open), then `store-backup`, every
# migrate-* with --if-needed, `enroll --if-needed` per grant and `apply`. enroll after
# the migrations makes a new grant's never-enabled history explicit; an existing grant
# whose exact binding differs fails the pod (EnrollmentConflict), never rewritten. A
# new grant is disabled at revision 1: `enable` is never run here. It is a deliberate
# one-time cutover step
# (`xmsg-mcp-gateway --state /var/lib/xmsg-mcp-gateway/state/grants.db enable chatgpt 1`).
#
# Migrations: --if-needed migrates a store that needs it and otherwise prints `already
# migrated` and exits 0 without writing; unknown markers, unsupported schemas and
# partial migrations still fail (serving.md). Retirement and custody summaries are
# one-way (older images refuse their application_id), so `store-backup`, in the
# chart's store.preMigrate slot, is the gateway's `backup-if-pending` (serving.md
# "Snapshot before a pending migration"): only with a migration pending does it publish
# an online backup (the SQLite backup API) to backups/gateway-backup-v1-*/ and keep the
# newest keepPreMigrate. A hot rollback journal left by a killed writer is recovered by
# the first read-only open (store-init's), after byte copies of the database and journal
# as found go to grants.db.recovery/ (serving.md "Crash recovery during inspection").
# Any failure fails the pod before a migration. Rolling back to an older image means
# restoring that backup.
#
# Outbound policy (outbound.md, `apply`): `store-apply`, the last step, then applies
# policy.json, the grant's send and reply targets (every hub's sessions), to the real
# store. apply compares policies as typed values and an unchanged one prints `unchanged
# at revision N`, writes nothing and exits 0, so a restart is a no-op. A change advances
# the revision by one (and, like set-outbound-policy, pauses the Events subscription).
# No --enabled or --disabled: apply keeps the grant's enablement. The grant always
# exists here (the bootstrap enrolls it), and a missing one fails the pod.
#
# Backup: the Events key encrypts the store's callback URLs, delivery secrets and
# retained tokens, so the store is useless without it. The key lives in agenix (git)
# and the PVC joins Longhorn's nightly off-cluster backup group (media-config). Restore
# both together.
#
# The pod is the gateway's own chart (charts/xmsg-mcp-gateway, the
# `xmsg-mcp-gateway-chart` input): it owns the hardening, the shared uid, the in-pod
# paths and serving.json's pod-owned fields, `prepare`, the real store's migrations and
# applies, the leaf, the tunnel sidecar, the Service, the routes, the PVC and the custody
# alerts. This aspect sets only the instance. fullnameOverride and serviceAccount.name
# keep every object named xmsg-gateway (the SA the SPIFFE id names).
#
# Gating check: xmsg-gateway-check.nix, over axon's rendered manifests.
{
  config,
  den,
  lib,
  inputs,
  rootPath,
  ...
}:
let
  topConfig = config;
  namespace = "xmsg-gateway";
  name = "xmsg-gateway";
  # The xmsg service the gateway registers, which is also its grant service.
  service = name;
  # The leaf's node name, from its URI SAN (`<sa>.<ns>`).
  node = "${name}.${namespace}";
  grantId = "chatgpt";
  # The gateway authorization server's grant and its pre-registered hosted client
  # (xmsg-design gateway-authorization-server.md §2.8, §2.10; owner 2026-11-18).
  localGrantId = "chatgpt-as";
  asClient = "xmsg-chatgpt";
  # Kanidm's public PKCE client for the AS's upstream login (services/security/kanidm.nix).
  loginClient = "xmsg-gateway-login";
  # The dedicated hosted client (services/security/kanidm.nix), and its lookup twin.
  hostedClient = "xmsg-gateway";
  lookupClient = "xmsg-gateway-lookup";
  uid = 10001;
  issuer = "xmsg-cluster-ca";
  port = 8787;

  # The in-pod paths are the chart's (_helpers.tpl); these name the ones the instance
  # values and the backup step refer to.
  tlsDir = "/etc/xmsg/tls";
  configDir = "/etc/xmsg-mcp-gateway";
  dataDir = "/var/lib/xmsg-mcp-gateway";
  stateDir = "${dataDir}/state";
  # The chart's `prepare` copies each secrets item to <keysDir>/<item key>.
  keysDir = "/run/xmsg-mcp-gateway/keys";
  grantStore = "${stateDir}/grants.db";
  backupsDir = "${dataDir}/backups";
  # store-backup keeps this many pre-migrate backups (xmsg-design, 2026-11-13).
  keepPreMigrate = 3;
  eventsKey = "${keysDir}/events-key";
  lookupSecret = "${keysDir}/lookup-secret";
  asClientSecret = "${keysDir}/as-client-secret";
  livenessToken = "${keysDir}/liveness-token";

  # Budgets (serving.md, events.md). The store's busy wait is the gateway's own 30 s
  # (grants.rs Store::open).
  timeouts = {
    verifier = 5000;
    storeWait = 30000;
    submission = 20000;
    dispatch = 16000;
    request = 60000;
    # The gateway's default, explicit so the chart's attachment budget rule checks it
    # (serving.md: attachment tools refuse <= 11000, the daemon's 10 s pending wait).
    operation = 15000;
  };

  # Enabled, and refused by name until a tunnel image is pinned.
  enabledFor =
    cluster: images:
    let
      cfg = cluster.settings.kubernetes.services.ai.xmsg-gateway;
    in
    if cfg.enable && cfg.tunnel.enable && !(images ? "openai/tunnel-client") then
      throw ''
        xmsg-gateway: tunnel.enable needs images/openai/tunnel-client/default.nix. Run
        `nix run .#oci-image-updater -- init --image-name ghcr.io/openai/tunnel-client --image-tag v0.0.20 --arch amd64 --os linux`
        and move the file to images/openai/tunnel-client/.
      ''
    else if cfg.enable && cfg.tunnel.enable && cfg.tunnel.id == null then
      throw "xmsg-gateway: tunnel.enable needs tunnel.id, the Platform tunnel's id (tunnel_...)."
    else
      cfg.enable;

  # spiffe trust domains: a host's and the cluster's own are their environments' domains.
  domainOf = entity: den.environments.${entity.environment}.domain;

  # A required host-name setting, refused by name while unset.
  hostSetting =
    cfg: key:
    if cfg.${key} == null then
      throw "xmsg-gateway: enable needs settings.kubernetes.services.ai.xmsg-gateway.${key}."
    else
      cfg.${key};

  ref = image: "${image.repository}@${image.digest}";

  hardened = {
    runAsUser = uid;
    runAsGroup = uid;
    runAsNonRoot = true;
    readOnlyRootFilesystem = true;
    allowPrivilegeEscalation = false;
    capabilities.drop = [ "ALL" ];
  };
in
{
  # Source-only pin of the chart, apart from the image pin the pod runs.
  flake-file.inputs.xmsg-mcp-gateway-chart = {
    url = "github:sini/xmsg-mcp-gateway/0171797b2e31db809ec247e39df53a269f31c24f";
    flake = false;
  };

  den.aspects.kubernetes.services.ai.xmsg-gateway = {
    # The public name the HTTPRoute serves (kanidm.nix's xmsgGateway.origin default).
    served-domains =
      { cluster, ... }:
      cluster.servedDomains (
        lib.optional cluster.settings.kubernetes.services.ai.xmsg-gateway.enable "xmsg-gateway"
      );

    settings = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Run xmsg-mcp-gateway with its xmsg leaf as a pod in the xmsg-gateway namespace. Needs images/sini/xmsg-mcp-gateway and the xmsg-cluster-ca issuer.";
      };

      hub = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "cortex";
        description = "The host whose owner's xmsg is the leaf's hub. That node takes the leaf from `lib.fleet.xmsg.leaves`. Required with enable.";
      };

      extraHubs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "bitstream" ];
        description = "More hosts whose owner's xmsg is also the leaf's hub, so the gateway reaches and lists their sessions too. Each takes the leaf from `lib.fleet.xmsg.leaves`.";
      };

      relayed = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "sini.patch" ];
        description = "Nodes (`<user>.<host>`) the gateway reaches through its `hub` by single-hop forwarding (xmsg hubs-and-leaves, forwarding through a hub), never as its own peers: the hub grants the leaf `forward`, the leaf routes unknown destinations to the hub (`default_route`), and the grant's outbound policy admits them. Each must grant the hub `relayed` (that host's federation.relayedBy).";
      };

      kanidmHost = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "uplink";
        description = "The host running kanidm: its xmsgGateway.origin gives the gateway's resource, and its address is the pinned introspection connection. Required with enable.";
      };

      subject = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.strMatching "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
        );
        default = null;
        description = ''
          The owner's `sub` as kanidm introspection reports it: the person's UUID (kanidm
          idm/oauth2.rs sets `sub` to the account UUID). Measure it from one real token;
          never guess it. While null the Deployment is withheld (a warning says so), so
          no grant is ever enrolled under a wrong subject; everything else renders.
        '';
      };

      authorizationServer.redirectUris = lib.mkOption {
        type = lib.types.nullOr (lib.types.nonEmptyListOf lib.types.str);
        default = null;
        example = [ "https://chatgpt.com/connector/oauth/<id>" ];
        description = ''
          The exact per-connector redirect URIs of the hosted client the gateway's own
          authorization server serves (`authorization_server.client.redirect_uris`),
          copied from the new connector as ChatGPT shows them. null keeps the gateway
          on the single Kanidm verifier. Set, it serves both profiles: Kanidm hidden
          (advertised false) and the local AS as opaque_default, with Events still on
          the old grant (cutover §2.10 step 3). The local grant must already be
          enrolled and enabled in the store: that is the maintenance window's step.
        '';
      };

      authorizationServer.eventsOnLocalGrant = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Move Events to the local grant (`events.grant_id` = the AS's grant), cutover
          §2.10 step 6. Set only after `cutover-events --from <old> --to <local>` has
          committed its marker: startup refuses an `events.grant_id` other than the
          latest marker's `to_grant`. Requires the authorization server.
        '';
      };

      tunnel = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Run the OpenAI tunnel-client as a sidecar on the gateway's loopback listener. Off until cutover: the sidecar is then omitted entirely.";
        };
        id = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "tunnel_0123456789abcdef0123456789abcdef";
          description = "The Platform tunnel id the sidecar serves. Required with tunnel.enable.";
        };
      };

      peers = lib.mkOption {
        default = { };
        description = ''
          Additional hosted OAuth peers served by this gateway deployment. Every peer signs in as
          the single account `subject` (`ClientConfig` has no per-peer subject; a per-peer subject
          would be a gateway feature). Both the gateway image and the xmsg leaf must be upgraded with
          one peer running before a second peer is added (a two-principal leaf refuses any
          `agent.sock` connection whose first frame is not `bind_service`, and a second principal on
          an older leaf stops the whole gateway from starting). Back up the grant store before
          enrolling the first peer. New peer grants are enrolled disabled; enabling stays a manual
          owner step. To retire a peer, disable its grant and keep its `peers.<name>` declaration
          (removing the declaration leaves an unmatched grant row, which stops the gateway).
        '';
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              service = lib.mkOption {
                type = lib.types.str;
                description = "Bare xmsg service name for this peer (must be distinct from existing services).";
              };
              client = {
                id = lib.mkOption {
                  type = lib.types.str;
                  description = "Static OAuth client_id served by the gateway's authorization server.";
                };
                redirectUris = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                  description = "Exact HTTPS redirect URIs for this peer's static client (no wildcards, fragments, or reserved OAuth query keys; the gateway's `secure()` checks full URL/host rules at startup).";
                };
                secret = lib.mkOption {
                  type = lib.types.nullOr lib.types.path;
                  default = null;
                  description = "Path to the agenix .age file for this peer's client secret.";
                };
                scopes = lib.mkOption {
                  type = lib.types.listOf (
                    lib.types.enum [
                      "identity:read"
                      "events:subscribe"
                      "xmsg:send"
                      "xmsg:reply"
                    ]
                  );
                  default = [
                    "identity:read"
                    "events:subscribe"
                    "xmsg:send"
                    "xmsg:reply"
                  ];
                  description = "OAuth scopes permitted for this peer's static client.";
                };
                refreshPolicy = lib.mkOption {
                  type = lib.types.enum [
                    "rotate"
                    "non_rotating"
                  ];
                  default = "rotate";
                  description = "Refresh token rotation policy for this peer's static client.";
                };
              };
              policy = {
                send = {
                  targets = lib.mkOption {
                    type = lib.types.nullOr (lib.types.listOf lib.types.str);
                    default = null;
                    description = "Required non-empty outbound send targets for this peer's grant (must be listed explicitly; the gateway's policy parser refuses empty lists).";
                  };
                  requiredScope = lib.mkOption {
                    type = lib.types.str;
                    default = "xmsg:send";
                    description = "Scope required for outbound xmsg_send and xmsg_list.";
                  };
                };
                reply = {
                  targets = lib.mkOption {
                    type = lib.types.nullOr (lib.types.listOf lib.types.str);
                    default = null;
                    description = "Required non-empty outbound reply targets for this peer's grant (must be listed explicitly; the gateway's policy parser refuses empty lists).";
                  };
                  requiredScope = lib.mkOption {
                    type = lib.types.str;
                    default = "xmsg:reply";
                    description = "Scope required for outbound xmsg_reply.";
                  };
                };
              };
            };
          }
        );
      };
    };

    # Declared with the flag off too, so the sops store holds every value before the
    # pod needs it.
    age-secrets =
      { environment, ... }:
      {
        age.secrets = {
          # 32 random bytes, base64 (the `base64` generator's default length). It must
          # be backed up with the store on the PVC: see the header.
          xmsg-gateway-events-key = {
            rekeyFile = environment.secretPath + "/xmsg-gateway/events-key.age";
            generator.script = "base64";
            sopsOutput = {
              file = "xmsg-gateway";
              key = "events-key";
            };
          };
          # Shared with the kanidm client (services/security/kanidm.nix): same
          # rekeyFile and generator, so one value backs both sides.
          xmsg-gateway-lookup-oidc-client-secret = {
            rekeyFile = environment.secretPath + "/oidc/${lookupClient}-oidc-client-secret.age";
            generator = {
              tags = [ "oidc" ];
              script = "rfc3986-secret";
            };
            sopsOutput = {
              file = "oidc";
              key = lookupClient;
            };
          };
          # The downstream client's secret (`authorization_server.client.secret_file`).
          # The owner enters the same value in the new ChatGPT connector.
          xmsg-gateway-as-client-secret = {
            rekeyFile = environment.secretPath + "/xmsg-gateway/as-client-secret.age";
            generator.script = "oauth-client-secret";
            sopsOutput = {
              file = "xmsg-gateway";
              key = "as-client-secret";
            };
          };
          # The liveness reader's Kanidm API token: a placed secret, minted by the
          # writer's kanidm-xmsg-gateway-liveness (services/security/kanidm.nix) and copied
          # here once, so the gateway's copy doesn't depend on that host's state directory.
          xmsg-gateway-liveness-token = {
            rekeyFile = environment.secretPath + "/xmsg-gateway/liveness-token.age";
            sopsOutput = {
              file = "xmsg-gateway";
              key = "liveness-token";
            };
          };
          # The runtime key cortex's tunnel-client uses (services/ai/openai-tunnel.nix):
          # a placed secret, one value, so no generator here.
          xmsg-gateway-tunnel-runtime-key = {
            rekeyFile = rootPath + "/.secrets/env/dev/openai/tunnel-runtime-key.age";
            sopsOutput = {
              file = "xmsg-gateway";
              key = "tunnel-runtime-key";
            };
          };
        }
        // (
          let
            peerClusters = lib.filter (
              c:
              (c.environment or null) == environment.name
              && (c.settings.kubernetes.services.ai.xmsg-gateway.enable or false)
              && (c.settings.kubernetes.services.ai.xmsg-gateway.peers or { }) != { }
            ) (lib.attrValues den.clusters);
            declaredPeers = lib.foldl' (
              acc: c:
              let
                cPeers = c.settings.kubernetes.services.ai.xmsg-gateway.peers or { };
                overlap = lib.filter (n: acc ? ${n}) (builtins.attrNames cPeers);
              in
              if overlap != [ ] then
                throw "xmsg-gateway: duplicate peer name '${builtins.head overlap}' across clusters in environment '${environment.name}'."
              else
                acc // cPeers
            ) { } peerClusters;
          in
          lib.mapAttrs' (
            peerName: peer:
            lib.nameValuePair "xmsg-gateway-peer-${peerName}-client-secret" {
              rekeyFile =
                if peer.client.secret != null then
                  peer.client.secret
                else
                  throw "xmsg-gateway: peer '${peerName}' is missing client.secret.";
              generator.script = "oauth-client-secret";
              sopsOutput = {
                file = "xmsg-gateway";
                key = "peer-${peerName}-client-secret";
              };
            }
          ) declaredPeers
        );
      };

    k8s-manifests =
      {
        config,
        cluster,
        images,
        ...
      }:
      let
        cfg = cluster.settings.kubernetes.services.ai.xmsg-gateway;
        # The leaf pulls from every peer in its file, each mailbox on its own.
        hubs = map (h: rec {
          host = den.hosts.x86_64-linux.${h};
          name = "${host.system-owner}.${h}";
          identity = "spiffe://${domainOf host}/host/${h}/user/${host.system-owner}";
          ip = lib.head host.ipv4;
          port = host.settings.applications.dev.ai.mcp.xmsg.federation.nodes.${host.system-owner}.port;
        }) ([ (hostSetting cfg "hub") ] ++ cfg.extraHubs);
        kanidmHost = den.hosts.x86_64-linux.${hostSetting cfg "kanidmHost"};
        # kanidm is reached through the cluster gateway, which fails over between its
        # replicas (services/security/kanidm-ingress.nix); the pin is the gateway VIP,
        # the same address in-cluster DNS answers for kanidm's name.
        kanidmIp = cluster.networks.kubernetes-loadbalancers.assignments.default-gateway;
        kanidmDomain = cluster.domainFor "kanidm";
        # kanidm.nix's own fallback: the kanidm host's environment domain for the gateway.
        origin =
          let
            own = kanidmHost.settings.services.security.kanidm.xmsgGateway.origin;
          in
          if own != null then
            own
          else
            "https://${den.environments.${kanidmHost.environment}.getDomainFor "xmsg-gateway"}";
        resource = "${origin}/mcp";
        verifierIssuer = "https://${kanidmDomain}/oauth2/openid/${hostedClient}";

        primary = lib.head hubs;
        gatewaySelf = "${name}.${namespace}";
        fleetPeers = inputs.xmsg.lib.fleet.peersRenderedFor {
          fleet = topConfig.xmsg.fleet;
          self = gatewaySelf;
        };
        fleetRev = inputs.xmsg.lib.fleet.reverseObserveFor {
          fleet = topConfig.xmsg.fleet;
          self = gatewaySelf;
        };
        # The whole derived peers file: the flat map, wrapped with reverse_observe once the
        # fleet derives one for this leaf.
        fleetFile =
          if fleetRev == null then
            fleetPeers
          else
            {
              peers = fleetPeers;
              reverse_observe = fleetRev;
            };
        fleetFinal = inputs.xmsg.lib.fleet.checkFinal {
          value = topConfig.xmsg.fleet;
          self = gatewaySelf;
          file = fleetFile;
          hostOwned = [ ];
        };
        fleetReach = inputs.xmsg.lib.fleet.reachableFor {
          fleet = topConfig.xmsg.fleet;
          self = gatewaySelf;
        };
        expectedRelayed = lib.optionals ((cfg.relayed or [ ]) != [ ]) [
          {
            via = primary.name;
            to = lib.sort builtins.lessThan (cfg.relayed or [ ]);
          }
        ];
        peers =
          assert lib.assertMsg (
            fleetFinal == [ ]
          ) "xmsg-gateway: checkFinal failed: ${builtins.toJSON fleetFinal}";
          fleetPeers;

        # The grant's outbound policy: each hub's sessions, for send and for reply. The
        # chart writes it as JSON (keys sorted); apply compares typed values.
        permission =
          scope:
          assert lib.assertMsg (
            fleetReach.direct == lib.sort builtins.lessThan (map (h: h.name) hubs)
            && fleetReach.relayed == expectedRelayed
          ) "xmsg-gateway: policy targets do not match lib.fleet.reachableFor.";
          {
            targets = map (h: "*@${h.name}") hubs ++ map (n: "*@${n}") (cfg.relayed or [ ]);
            required_scope = scope;
          };
        defaultTargets = map (h: "*@${h.name}") hubs ++ map (n: "*@${n}") (cfg.relayed or [ ]);
        policy = {
          send = permission "xmsg:send";
          reply = permission "xmsg:reply";
        };

        peerMap = cfg.peers or { };
        peerNames = builtins.attrNames peerMap;
        chartSchema = builtins.fromJSON (
          builtins.readFile "${inputs.xmsg-mcp-gateway-chart}/charts/xmsg-mcp-gateway/values.schema.json"
        );
        chartHasExtraPrincipals = (chartSchema.properties.xmsg.properties or { }) ? extraPrincipals;
        isExactHttpsUri =
          uri:
          let
            reservedKeys = [
              "code"
              "state"
              "iss"
              "error"
              "error_description"
              "error_uri"
            ];
            query = if lib.hasInfix "?" uri then builtins.elemAt (lib.splitString "?" uri) 1 else "";
            queryKeys = map (pair: builtins.head (lib.splitString "=" pair)) (
              lib.filter (s: s != "") (lib.splitString "&" query)
            );
          in
          lib.hasPrefix "https://" uri
          && !(lib.hasInfix "*" uri)
          && !(lib.hasInfix "#" uri)
          && uri != "https://"
          && !(builtins.any (k: lib.elem k reservedKeys) queryKeys);
        firstDup =
          xs:
          lib.foldl'
            (
              acc: x:
              if acc.dup != null then
                acc
              else if lib.elem x acc.seen then
                {
                  inherit (acc) seen;
                  dup = x;
                }
              else
                {
                  seen = acc.seen ++ [ x ];
                  dup = null;
                }
            )
            {
              seen = [ ];
              dup = null;
            }
            xs;
        peerServices = map (n: peerMap.${n}.service) peerNames;
        peerClientIds = map (n: peerMap.${n}.client.id) peerNames;
        dupService = (firstDup peerServices).dup;
        dupClientId = (firstDup peerClientIds).dup;
        validatePeer =
          peerName: p:
          if builtins.match "[a-z0-9][a-z0-9_-]{0,31}" peerName == null || peerName == "xmsg" then
            throw "xmsg-gateway: peer name '${peerName}' must match ^[a-z0-9][a-z0-9_-]{0,31}$ and not be 'xmsg'."
          else if peerName == grantId || peerName == localGrantId then
            throw "xmsg-gateway: peer '${peerName}' conflicts with reserved grant id."
          else if p.service == service || p.service == "xmsg" then
            throw "xmsg-gateway: peer '${peerName}' service '${p.service}' conflicts with the existing service '${service}'."
          else if builtins.match "[A-Za-z0-9][A-Za-z0-9_-]{0,31}" p.service == null then
            throw "xmsg-gateway: peer '${peerName}' service '${p.service}' must match ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$."
          else if p.client.id == "" then
            throw "xmsg-gateway: peer '${peerName}' client.id must be non-empty."
          else if
            lib.elem p.client.id [
              asClient
              hostedClient
              loginClient
              lookupClient
            ]
          then
            throw "xmsg-gateway: peer '${peerName}' client.id '${p.client.id}' conflicts with an existing client id."
          else if p.client.secret == null then
            throw "xmsg-gateway: peer '${peerName}' is missing client.secret."
          else if p.client.redirectUris == [ ] then
            throw "xmsg-gateway: peer '${peerName}' client.redirectUris must be non-empty."
          else if !(builtins.all isExactHttpsUri p.client.redirectUris) then
            throw "xmsg-gateway: peer '${peerName}' client.redirectUris must contain only exact https:// URIs without wildcards, fragments, or reserved query keys."
          else if p.policy.send.targets == null || p.policy.send.targets == [ ] then
            throw "xmsg-gateway: peer '${peerName}' policy.send.targets is required and must be non-empty."
          else if p.policy.reply.targets == null || p.policy.reply.targets == [ ] then
            throw "xmsg-gateway: peer '${peerName}' policy.reply.targets is required and must be non-empty."
          else
            true;
        peersValid =
          if peerNames == [ ] then
            true
          else if !chartHasExtraPrincipals then
            throw "xmsg-gateway: peers requires a chart with xmsg.extraPrincipals (upgrade xmsg-mcp-gateway-chart and the gateway/leaf images with one peer running before adding a second)."
          else if !asEnabled then
            throw "xmsg-gateway: peers requires authorizationServer.redirectUris to be set."
          else if dupService != null then
            throw "xmsg-gateway: duplicate peer service '${dupService}'."
          else if dupClientId != null then
            throw "xmsg-gateway: duplicate client id '${dupClientId}'."
          else
            builtins.all (n: validatePeer n peerMap.${n}) peerNames;
        peerSecretKey = peerName: "peer-${peerName}-client-secret";
        peerGrantId = peerName: "peer-${peerName}";
        peerPolicy = p: {
          send = {
            inherit (p.policy.send) targets;
            required_scope = p.policy.send.requiredScope;
          };
          reply = {
            inherit (p.policy.reply) targets;
            required_scope = p.policy.reply.requiredScope;
          };
        };

        # The exact enrollment document; the verifier's values below are the same.
        binding = {
          inherit service resource;
          issuer = verifierIssuer;
          subject = cfg.subject;
          hosted_client = hostedClient;
        };

        # The gateway's own authorization server (cutover §2.10 step 3), on when the new
        # connector's redirect URIs are set: both profiles, Kanidm hidden.
        asRedirectUris = (cfg.authorizationServer or { }).redirectUris or null;
        asEnabled = asRedirectUris != null;
        eventsGrant =
          if (cfg.authorizationServer or { }).eventsOnLocalGrant or false then
            assert lib.assertMsg asEnabled
              "xmsg-gateway: authorizationServer.eventsOnLocalGrant needs authorizationServer.redirectUris";
            localGrantId
          else
            grantId;
        # The local grant's enrollment document. The AS issuer is the gateway's public
        # origin, distinct from the resource <origin>/mcp (§2.8 `issuer != R`).
        localBinding = {
          inherit service resource;
          issuer = origin;
          subject = cfg.subject;
          hosted_client = asClient;
        };
        requiredScopes = [
          "identity:read"
          "events:subscribe"
          "xmsg:send"
          "xmsg:reply"
        ];
        kanidmVerifier = {
          inherit service resource;
          inherit (binding) issuer subject hosted_client;
          # Kanidm sets aud to the client name (provider-setup.md "Direct Kanidm").
          audience = hostedClient;
          introspection_url = "https://${kanidmDomain}/oauth2/token/introspect";
          introspection_client = lookupClient;
          client_secret_file = lookupSecret;
          # The gateway VIP, which in-cluster DNS also answers for kanidm's name; the
          # pin needs no DNS.
          provider_addresses = [ kanidmIp ];
          required_scopes = requiredScopes;
          timeout_ms = timeouts.verifier;
        };
        authorizationServer = {
          issuer = origin;
          client = {
            id = asClient;
            secret_file = asClientSecret;
            redirect_uris = asRedirectUris;
          };
          upstream = {
            authorization_endpoint = "https://${kanidmDomain}/ui/oauth2";
            token_endpoint = "https://${kanidmDomain}/oauth2/token";
            client_id = loginClient;
            redirect_uri = "${origin}/oauth/callback";
            # The upstream login token, introspected like the hosted one: the lookup
            # client, the same pin, the owner's subject, scope openid only.
            verify = kanidmVerifier // {
              issuer = "https://${kanidmDomain}/oauth2/openid/${loginClient}";
              audience = loginClient;
              hosted_client = loginClient;
              required_scopes = [ "openid" ];
            };
          };
          liveness = {
            api_url = "https://${kanidmDomain}";
            person = cfg.subject;
            # memberof's SPN shape (kanidm idm/oauth2.rs, the `groups` claim).
            group = "${loginClient}.access@${den.environments.${kanidmHost.environment}.domain}";
            canary_person = "xmsg-gateway-liveness-test";
            token_file = livenessToken;
          };
        }
        // lib.optionalAttrs (peerNames != [ ]) {
          clients = map (
            peerName:
            let
              p = peerMap.${peerName};
            in
            {
              id = p.client.id;
              inherit (p) service;
              secret_file = "${keysDir}/${peerSecretKey peerName}";
              redirect_uris = p.client.redirectUris;
              inherit (p.client) scopes;
              refresh_policy = p.client.refreshPolicy;
            }
          ) peerNames;
        };

        # serving.json without the chart's pod-owned fields (bind, allow_non_loopback_bind,
        # grant_store, messaging.xmsg's service/uid/sockets, messaging.manifest), which it
        # writes over these; the chart also refuses the gateway's budget rules at render.
        serving = {
          request_timeout_ms = timeouts.request;
          allowed_hosts = [
            "127.0.0.1"
            "localhost"
            (lib.removePrefix "https://" origin)
          ];
          allowed_origins = [ ];
          messaging = {
            xmsg = {
              expected_node = node;
              operation_timeout_ms = timeouts.operation;
            };
            submission_timeout_ms = timeouts.submission;
            max_reservations = 1000;
            max_retained_bytes = 67108864;
          }
          // lib.optionalAttrs (peerNames != [ ]) {
            peers = map (
              peerName:
              let
                p = peerMap.${peerName};
              in
              {
                inherit (p) service;
                expected_node = node;
                daemon_uid = uid;
                register_socket = "/run/user/xmsg/register.sock";
                agent_socket = "/run/user/xmsg/agent.sock";
                operation_timeout_ms = timeouts.operation;
              }
            ) peerNames;
          };
          # Events moves to the local grant only after cutover-events (§2.10 steps
          # 5-6); until then it stays on the OLD grant.
          events = {
            key_file = eventsKey;
            grant_id = eventsGrant;
            dispatch_timeout_ms = timeouts.dispatch;
            # Custody admission counts every row, expired tombstones and other grants'
            # rows included, and a row holds its slot for content + metadata retention
            # (7 + 7 days). At the default 1000 rows that filled on 2026-11-22: every new
            # message was deferred silently, the leaf never acked, and Artemis's inbound
            # wedged (xmsg-lxd2). Sized for ~20x the measured volume (1000 rows, 1.87 MB
            # over 14 days), within the 1Gi data volume. All seven fields are required.
            custody_limits = {
              max_items = 20000;
              max_bytes = 128 * 1024 * 1024;
              max_item_bytes = 256 * 1024;
              content_retention_secs = 604800;
              max_metadata = 1000;
              metadata_retention_secs = 604800;
              max_gap_intervals = 1000;
            };
          }
          // lib.optionalAttrs (peerNames != [ ]) {
            grants = map peerGrantId peerNames;
          };
        }
        // (
          if asEnabled then
            {
              verifier_profiles = [
                (
                  kanidmVerifier
                  // {
                    advertised = false;
                    opaque_default = false;
                  }
                )
                (
                  localBinding
                  // {
                    local = true;
                    opaque_default = true;
                    advertised = true;
                    required_scopes = requiredScopes;
                  }
                )
              ];
              authorization_server = authorizationServer;
            }
          else
            { verifier = kanidmVerifier; }
        );

        dataMount = {
          name = "data";
          mountPath = dataDir;
        };

        gatewayImage = ref images."sini/xmsg-mcp-gateway";
        image = i: { inherit (images.${i}) repository digest; };
        # The chart's selector labels (_helpers.tpl gw.selectorLabels), for the policies.
        selectorLabels = {
          "app.kubernetes.io/name" = "xmsg-mcp-gateway";
          "app.kubernetes.io/instance" = name;
        };

        # The grants the chart applies policy.json to (and whose binding-<id>.json it
        # writes), the first and, with the AS, the local one.
        grants = [
          {
            id = grantId;
            inherit binding policy;
          }
        ]
        ++ lib.optional asEnabled {
          id = localGrantId;
          binding = localBinding;
          inherit policy;
        }
        ++ map (
          peerName:
          let
            p = peerMap.${peerName};
          in
          {
            id = peerGrantId peerName;
            binding = {
              inherit (p) service;
              inherit resource;
              issuer = origin;
              subject = cfg.subject;
              hosted_client = p.client.id;
            };
            policy = peerPolicy p;
          }
        ) peerNames;

        # store.preMigrate: the gateway's own pre-migration backup, on the real store
        # after the chart's `init --if-needed` and before its migrations; see the header.
        backupStep = {
          name = "store-backup";
          image = gatewayImage;
          args = [
            "--state"
            grantStore
            "backup-if-pending"
            "--backup-dir"
            backupsDir
            "--keep"
            (toString keepPreMigrate)
          ];
          securityContext = hardened;
          volumeMounts = [ dataMount ];
        };

        egressRule =
          to: port:
          to
          // {
            toPorts = [
              {
                ports = [
                  {
                    port = toString port;
                    protocol = "TCP";
                  }
                ];
              }
            ];
          };
      in
      assert peersValid;
      lib.optionalAttrs (enabledFor cluster images) {
        applications.${name} = {
          inherit namespace;

          # Opted in to the Longhorn stale-engine watchdog (longhorn/stale-engine-heal.py): it may
          # scale this workload to 0 and back to clear a stale engine binding, so Argo must not
          # treat a changed replica count as drift (self-heal would undo the scale-down).
          ignoreDifferences.stale-engine-heal-replicas = {
            group = "apps";
            kind = "Deployment";
            inherit name namespace;
            jsonPointers = [ "/spec/replicas" ];
          };

          # The chart always renders the Deployment, so the release is withheld whole.
          helm.releases =
            lib.optionalAttrs
              (lib.warnIf (cfg.subject == null)
                "xmsg-gateway: settings.subject is unset, so the gateway release is withheld. Set it to the owner's kanidm `sub` (person UUID) measured from one real token's introspection."
                (cfg.subject != null)
              )
              {
                ${name} = {
                  chart = "${inputs.xmsg-mcp-gateway-chart}/charts/xmsg-mcp-gateway";
                  values = {
                    fullnameOverride = name;
                    serviceAccount.name = name;
                    image = image "sini/xmsg-mcp-gateway";
                    helperImage = image "library/busybox";
                    # Bound on the pod network for envoy (allow_non_loopback_bind); the
                    # ingress policy below admits only the gateways namespace.
                    gateway.podNetwork = true;
                    inherit serving;
                    # Read only by `prepare`, which copies them owner-private into keys/.
                    secrets = {
                      existingSecret = name;
                      items = [
                        {
                          key = "lookup-secret";
                          mode = "0400";
                        }
                        {
                          key = "events-key";
                          mode = "0600";
                          base64Decode = true;
                        }
                      ]
                      ++ lib.optionals asEnabled [
                        {
                          key = "as-client-secret";
                          mode = "0400";
                        }
                        {
                          key = "liveness-token";
                          mode = "0400";
                        }
                      ]
                      ++ map (peerName: {
                        key = peerSecretKey peerName;
                        mode = "0400";
                      }) peerNames;
                    };
                    store = {
                      eventsKey = "events-key";
                      # Hash-only OAuth state; with the AS on only, so the owner's
                      # maintenance window (not a routine restart) first ran it (§2.10 step 3).
                      authorizationServer = asEnabled;
                      inherit grants;
                      bootstrap.enabled = true;
                      preMigrate = [ backupStep ];
                    };
                    xmsg = {
                      image = image "sini/xmsg";
                      principal = service;
                      tls.existingSecret = "${name}-xmsg-tls";
                      inherit peers;
                    }
                    // lib.optionalAttrs (peerNames != [ ]) {
                      extraPrincipals = peerServices;
                    };
                    tunnel = {
                      enabled = cfg.tunnel.enable;
                    }
                    // lib.optionalAttrs cfg.tunnel.enable {
                      image = image "openai/tunnel-client";
                      inherit (cfg.tunnel) id;
                      apiKeySecret.name = name;
                      # tunnel-client fetches the authorization server's metadata only from
                      # trusted origins (measured 2026-11-10: "destination origin is not
                      # trusted" for kanidm), and harpoon, the channel OpenAI sends tool calls
                      # on, forwards OAuth only to an approved origin: kanidm's, where the
                      # advertised issuer lives, and the gateway's public origin, which serves
                      # the protected-resource metadata (measured 2026-11-16).
                      oauthOrigins = [
                        "https://${kanidmDomain}"
                        origin
                      ];
                    };
                    # SQLite grant store, custody and the leaf's db. The media-config label
                    # enrolls it in Longhorn's nightly off-cluster backup (storage/longhorn).
                    persistence = {
                      storageClassName = "longhorn";
                      labels."recurring-job-group.longhorn.io/media-config" = "enabled";
                    };
                    # Only OAuth discovery and the authorization server's endpoints are
                    # public; an unmatched path on this host 404s at envoy. Route B
                    # (ingress-route amendment, ng1.32), /mcp over direct HTTPS for the
                    # connector the gateway's AS serves, with the AS only.
                    httpRoute = {
                      enabled = true;
                      hostnames = [ (lib.removePrefix "https://" origin) ];
                      parentRefs = [
                        {
                          name = "default-gateway";
                          namespace = "gateways";
                          sectionName = "${cluster.resourceForDomain (lib.removePrefix "https://" origin)}-https";
                        }
                      ];
                      mcp = asEnabled;
                    };
                    # The Loki ruler's rule ConfigMaps (monitoring/loki.nix). The store
                    # filling silently wedged Artemis's inbound on 2026-11-22 (xmsg-lxd2).
                    custodyAlerts = {
                      enabled = true;
                      namespace = "monitoring";
                      labels.loki_rule = "true";
                    };
                  };
                };
              };

          resources = {
            deployments.${name}.metadata.labels."longhorn.json64.dev/stale-engine-heal" = "true";

            # The chart writes `xmsg.peers` inside {"peers": ...} and has no reverse_observe,
            # so when the fleet derives one the rendered file is replaced by the whole bundle.
            configMaps = lib.mkIf (fleetRev != null && cfg.subject != null) {
              "${name}-peers".data."peers.json" = lib.mkForce (builtins.toJSON fleetFile);
            };

            certificates.${name}.spec = {
              secretName = "${name}-xmsg-tls";
              issuerRef = {
                name = issuer;
                kind = "ClusterIssuer";
                group = "cert-manager.io";
              };
              uris = [ "spiffe://${domainOf cluster}/ns/${namespace}/sa/${name}" ];
              usages = [
                "digital signature"
                "key encipherment"
                "server auth"
                "client auth"
              ];
              # Short-lived: expiry stands in for revocation (plan §6.7).
              duration = "24h";
              renewBefore = "8h";
              privateKey = {
                algorithm = "ECDSA";
                size = 256;
                encoding = "PKCS8";
                rotationPolicy = "Always";
              };
            };

            secrets.${name}.stringData = {
              events-key = config.age.secrets.xmsg-gateway-events-key.sopsRef;
              lookup-secret = config.age.secrets.xmsg-gateway-lookup-oidc-client-secret.sopsRef;
              tunnel-runtime-key = config.age.secrets.xmsg-gateway-tunnel-runtime-key.sopsRef;
            }
            // lib.optionalAttrs asEnabled {
              as-client-secret = config.age.secrets.xmsg-gateway-as-client-secret.sopsRef;
              liveness-token = config.age.secrets.xmsg-gateway-liveness-token.sopsRef;
            }
            // builtins.listToAttrs (
              map (
                peerName:
                lib.nameValuePair (peerSecretKey peerName)
                  config.age.secrets."xmsg-gateway-peer-${peerName}-client-secret".sopsRef
              ) peerNames
            );

            # Per client address, as envoy-gateway detects it: Cloudflare's forwarded
            # client when the peer is a Cloudflare edge, else the peer itself
            # (envoy-gateway.nix clientIPDetection). A forged header changes nothing.
            backendTrafficPolicies."${name}-authorize-rate-limit".spec = {
              targetRefs = [
                {
                  group = "gateway.networking.k8s.io";
                  kind = "HTTPRoute";
                  name = "${name}-authorize";
                }
              ];
              rateLimit.local.rules =
                map
                  (value: {
                    clientSelectors = [
                      {
                        sourceCIDR = {
                          type = "Distinct";
                          inherit value;
                        };
                      }
                    ];
                    limit = {
                      requests = 30;
                      unit = "Minute";
                    };
                  })
                  [
                    "0.0.0.0/0"
                    "::/0"
                  ];
            };

            # Route B's unauthenticated-traffic bound per client address (§2.5): ten times
            # the authorize bound, for a client's normal tool-call bursts; 429 beyond it.
            backendTrafficPolicies."${name}-mcp-rate-limit" = lib.mkIf asEnabled {
              spec = {
                targetRefs = [
                  {
                    group = "gateway.networking.k8s.io";
                    kind = "HTTPRoute";
                    name = "${name}-mcp";
                  }
                ];
                rateLimit.local.rules =
                  map
                    (value: {
                      clientSelectors = [
                        {
                          sourceCIDR = {
                            type = "Distinct";
                            inherit value;
                          };
                        }
                      ];
                      limit = {
                        requests = 300;
                        unit = "Minute";
                      };
                    })
                    [
                      "0.0.0.0/0"
                      "::/0"
                    ];
              };
            };

            # Declaring an ingress rule puts the pod in ingress default-deny: only envoy
            # reaches the plaintext listener. The tunnel sidecar connects over loopback.
            ciliumNetworkPolicies."${name}-ingress".spec = {
              description = "xmsg-gateway: envoy-gateway only, on ${toString port}.";
              endpointSelector.matchLabels = selectorLabels;
              ingress = [
                {
                  fromEndpoints = [ { matchLabels."k8s:io.kubernetes.pod.namespace" = "gateways"; } ];
                  toPorts = [
                    {
                      ports = [
                        {
                          port = toString port;
                          protocol = "TCP";
                        }
                      ];
                    }
                  ];
                }
              ];
            };

            ciliumClusterwideNetworkPolicies."allow-xmsg-egress-${namespace}-${name}".spec = {
              description = "Allow ${namespace}/${name} to its xmsg hubs' federation ports, kanidm's introspection, and public HTTPS for Events callbacks.";
              endpointSelector.matchExpressions = [
                {
                  key = "k8s:io.kubernetes.pod.namespace";
                  operator = "In";
                  values = [ namespace ];
                }
                {
                  key = "k8s:io.cilium.k8s.policy.serviceaccount";
                  operator = "In";
                  values = [ name ];
                }
              ];
              egress = map (h: egressRule { toCIDR = [ "${h.ip}/32" ]; } h.port) hubs ++ [
                # Events callbacks go to the subscriber's public HTTPS URL, unknown in
                # advance (amendment §2.1: "the public callback destination on 443").
                # This also carries the tunnel sidecar's control plane, api.openai.com.
                (egressRule { toEntities = [ "world" ]; } 443)
              ];
            };
          };
        };
      };
  };
}
