# xmsg (github:sini/xmsg): lists running agent sessions and delivers messages into
# them. Anonymous callers (scripts, CI, other hosts over ssh) use HTTP on loopback;
# agents use the `xmsg mcp` tools, whose send/reply go over agent.sock and are
# attested by SO_PEERCRED, so an agent can never claim another session's identity.
#
# The input SOURCE builds our own `xmsg` package (pkgs/by-name/xmsg), threaded to
# callPackage as `xmsg-src` by the overlay in pkgs/overlays.nix. The input's own
# home-manager module (homeManagerModules.xmsg) runs `xmsg serve` and installs each
# harness's pieces; this aspect sets what is the owner's: which harnesses, which
# services, and the federation peers with their allow lists.
#
# Federation: each user listed in a host's `federation.nodes` runs a node named
# `<user>.<host>`. Its peers are derived, never listed: `lib.fleet.xmsg.nodes`
# collects the nodes across `fleet.hosts` and `lib.fleet.xmsg.peersFor` pairs
# them (same user, trusted pairs), so each link exists on both ends by
# construction. Nodes authenticate by CA (xmsg
# X16, federation plan §6.7): each presents a leaf signed by the host intermediate,
# whose URI SAN is its spiffe://<environment domain>/host/<host>/user/<user> identity, and
# each peer entry trusts the root .crt with that one identity. The root and both
# intermediates are fleet-wide `intermediary` secrets under .secrets/xmsg-ca: only
# `agenix generate` decrypts them, never a host. The cluster intermediate is
# cert-manager's issuer (not wired here).
#
# Leaves (xmsg X19, federation plan §2.1): each cluster aspect running a leaf pod
# registers in `lib.fleet.xmsg.leaves` naming the nodes it wants as hubs; each of those
# nodes takes it as a CA peer marked `leaf`, so a send to `<ref>@<leaf>` is queued for
# the pod to collect and never pushed, and admits the cluster's node addresses (pods
# masquerade to them) to its federation port.
#
# genie-guard (github:sini/genie-agent): on a host that runs the @genie bot, the
# owner's user service registers on this bus as the service genie-guard and answers guard-in
# requests with a model's verdict; xmsg admits that name only from its own binary.
{
  config,
  den,
  inputs,
  lib,
  self,
  ...
}:
let
  topConfig = config;
  # The cluster that runs Mission Control as sini.collector (kubernetes/services/ai/
  # mission-control.nix); no host runs the collector then.
  mcCluster = lib.findFirst (
    cl: cl.settings.kubernetes.services.ai.mission-control.collector.enable or false
  ) null (builtins.attrValues (config.den.clusters or { }));
  xl = import ./_xmsg-lib.nix { inherit lib self; };
  # TRANSITION SHIM (xmsg PR-A, 912ca97a; removed with xmsg-mqsh): the scripts that keep
  # the legacy socket path <rt>/xmsg linked to xmsg's managed namespace, given the
  # platform's legacy path and namespace parent as shell (`legacy`, `parent`).
  legacyShim =
    pkgs: legacyEnv:
    let
      # A socket counts as live only if connect() succeeds (never mtime).
      liveSocket = ''
        live() { ${lib.getExe pkgs.socat} -u OPEN:/dev/null "UNIX-CONNECT:$1" 2>/dev/null; }
      '';
      # <rt>/xmsg stays one persistent 0700 directory: a sandbox that bind-mounts it
      # (genie-agent's units) keeps the directory it mounted, so it is never removed and
      # recreated. Clearing it drops dead entries; a live one, or anything that is not a
      # socket or a link, refuses. A directory-level link (the shim's first form) is
      # unlinked, never followed.
      clearLegacy = ''
        ${liveSocket}
        if [ -L "$legacy" ]; then
          for s in http agent register; do
            if live "$legacy/$s.sock"; then echo "xmsg-legacy: $legacy/$s.sock is live; refusing to start" >&2; exit 1; fi
          done
          rm -f -- "$legacy"
        fi
        if [ -d "$legacy" ]; then
          for e in "$legacy"/* "$legacy"/.[!.]*; do
            [ -e "$e" ] || [ -L "$e" ] || continue
            if [ ! -S "$e" ] && [ ! -L "$e" ]; then
              echo "xmsg-legacy: $e is not a socket or link; leaving it, refusing to start" >&2; exit 1
            fi
            if live "$e"; then echo "xmsg-legacy: $e is live; refusing to start" >&2; exit 1; fi
            rm -f -- "$e"
          done
        else
          mkdir -m 0700 -- "$legacy"
        fi
      '';
      # Its own PATH: a launchd agent's is minimal, and a user unit's is the manager's.
      shimPath = ''
        export PATH=${
          lib.makeBinPath [
            pkgs.coreutils
            pkgs.gnugrep
            pkgs.findutils
          ]
        }:/usr/bin:/bin
      '';
      legacyPre = pkgs.writeShellScript "xmsg-legacy-pre" ''
        set -eu
        ${shimPath}
        ${legacyEnv}
        ${clearLegacy}
      '';
      legacyLink = pkgs.writeShellScript "xmsg-legacy-link" ''
        set -eu
        ${shimPath}
        ${legacyEnv}
        ${liveSocket}
        uid=$(id -u)
        # The daemon's namespace is the one whose agent socket accepts. Other xmsg-<uid>-*
        # directories can share the parent (on darwin /tmp, every test run's state root
        # leaves one), and a stale socket file from the previous run exists before the new
        # daemon has bound it.
        for _ in $(seq 1 60); do
          n=0; ns=
          for d in "$parent"/xmsg-"$uid"-*; do
            if [ -d "$d" ] && live "$d/agent.sock"; then n=$((n + 1)); ns=$d; fi
          done
          [ "$n" -ge 1 ] && break
          sleep 1
        done
        if [ "$n" -ne 1 ]; then
          echo "xmsg-legacy: expected exactly one live $parent/xmsg-$uid-* namespace, found $n" >&2; exit 1
        fi
        # Hard links to the namespace's sockets: clients before PR-A refuse a socket
        # directory that is a symlink, and a symlinked socket would point outside a
        # sandbox that binds only this directory. Each name is swapped in by rename.
        linked() {
          [ -d "$legacy" ] && [ ! -L "$legacy" ] || return 1
          for s in http agent register; do
            # -ef follows a symlink, so a symlinked socket must fail here explicitly.
            [ ! -L "$legacy/$s.sock" ] && [ "$legacy/$s.sock" -ef "$ns/$s.sock" ] || return 1
          done
        }
        if linked; then exit 0; fi
        if [ -L "$legacy" ]; then rm -f -- "$legacy"; fi
        if [ ! -d "$legacy" ]; then mkdir -m 0700 -- "$legacy"; fi
        for s in http agent register; do
          ln -f -- "$ns/$s.sock" "$legacy/.$s.sock.new"
          mv -f -- "$legacy/.$s.sock.new" "$legacy/$s.sock"
        done
        echo "xmsg-legacy: $legacy/{http,agent,register}.sock = $ns (hard links)"
      '';
    in
    {
      pre = legacyPre;
      link = legacyLink;
    };
  inherit (xl)
    leafName
    caDir
    spiffeOf
    nodeName
    caCrt
    ;
  leafNode =
    leaf:
    let
      m = builtins.match "spiffe://[^/]+/ns/([^/]+)/sa/([^/]+)" leaf.identity;
    in
    if m == null then
      throw "xmsg federation: leaf identity ${leaf.identity} is not spiffe://<domain>/ns/<ns>/sa/<sa>."
    else
      "${lib.elemAt m 1}.${lib.elemAt m 0}";
  fedOf = host: host.settings.applications.dev.ai.mcp.xmsg.federation;

  # The federation secrets of a host's nodes, the same on NixOS and darwin: the CA
  # chain (intermediary, only `agenix generate` decrypts it) and each node's leaf.
  fedSecrets =
    {
      config,
      environment,
      host,
    }:
    let
      caName =
        if environment.xmsg.caName == null then
          throw "xmsg federation: ${host.name} declares a node, so environment ${environment.name} needs xmsg.caName."
        else
          environment.xmsg.caName;
      ca = name: deps: script: {
        rekeyFile = caDir + "/${name}.age";
        intermediary = true;
        generator = {
          inherit script;
          dependencies = deps;
        };
        settings.cn = "${caName} ${name} CA";
      };
      root = config.age.secrets.xmsg-ca-root;
    in
    {
      xmsg-ca-root = ca "root" [ ] "x509-ca-root";
      xmsg-ca-host-intermediate = ca "host-intermediate" [ root ] "x509-ca-intermediate";
      xmsg-ca-cluster-intermediate = ca "cluster-intermediate" [ root ] "x509-ca-intermediate";
    }
    // lib.mapAttrs' (
      user: _:
      lib.nameValuePair (leafName user) (
        xl.leafSecret {
          inherit config host user;
          inherit (environment) domain;
        }
      )
    ) (fedOf host).nodes
    // lib.optionalAttrs ((fedOf host).collector.enable && mcCluster == null) (
      let
        user = (fedOf host).collector.user;
      in
      {
        ${collectorLeafName user} =
          xl.leafSecret {
            inherit config host user;
            inherit (environment) domain;
          }
          // {
            rekeyFile = host.secretPath + "/${collectorLeafName user}.age";
            settings = {
              cn = "${user}@collector";
              uri = spiffeOf environment.domain "collector" user;
            };
          };
      }
    );
  collectorLeafName = user: "xmsg-${user}-collector-ca";
in
{
  # A hub admits its leaves' cluster nodes, which live in other environments, so it
  # needs every cluster's k3s-nodes, not only its siblings' (collect-k3s-nodes).
  den.policies.xmsg-collect-leaf-nodes =
    { host, ... }:
    lib.optionals ((fedOf host).nodes != { }) [
      (den.lib.policy.pipe.from "k3s-nodes" [
        (den.lib.policy.pipe.collectAll ({ host, ... }: true))
      ])
    ];

  den.schema.host.includes = [ den.policies.xmsg-collect-leaf-nodes ];

  # Pinned to the revision whose lib.fleet carries service-node owners (F5), derived
  # observation routing and reverse observe, which xmsg-fleet.nix relies on.
  flake-file.inputs.xmsg = {
    url = "github:sini/xmsg";
    inputs.nixpkgs.follows = "nixpkgs-unstable";
  };

  # A host held at an earlier xmsg (settings.input = "xmsg-held") while `xmsg` moves on.
  # bitstream: the orchestrator-successor pilot qualified 01ff759e; hold until 2a says.
  # It follows nixpkgs-unstable like `xmsg`, so a held host keeps the exact store paths it
  # ran before the fleet moved (Artemis, 2026-12-05: keep the deployed packages).
  flake-file.inputs.xmsg-held = {
    url = "github:sini/xmsg/01ff759e7d03c24cb470bc754c4e7b19025529e1";
    inputs.nixpkgs.follows = "nixpkgs-unstable";
  };

  # A lane's own xmsg pin for named users on one host (settings.laneUsers), so they move
  # while every other xmsg on the host stays put. bitstream's sini: the successor lane's
  # tested pin (Artemis 01M955R3XE).
  # A temporary exception (Artemis, 2026-12-14). Remove it, and every laneUsers setting, when the
  # successor-lane pilot ends, or once the running successor handoff is re-qualified on the fleet
  # build (lookup, verify_handoff, session MCP and a captured graceful exit), in a normal
  # declarative activation.
  flake-file.inputs.xmsg-lane = {
    url = "github:sini/xmsg/1c5a493753f22a2709425b1108c8ad5a63bd97ae";
    inputs.nixpkgs.follows = "nixpkgs-unstable";
  };

  flake-file.inputs.genie-agent = {
    url = "github:sini/genie-agent";
    inputs.nixpkgs.follows = "nixpkgs-unstable";
  };

  # Who a user federates with beyond their own nodes, read both
  # ways: naming a user in either's list makes the pair.
  den.schema.user.imports = [
    {
      options.xmsg.trusts = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "alice" ];
        description = "Users whose xmsg nodes federate with this user's, on every host; the only other users whose service nodes this user's nodes may peer.";
      };
    }
  ];

  # The federation CA's common names, `<caName> <ca> CA`. The CA is one per fleet
  # (.secrets/xmsg-ca), so every environment with a node names it the same.
  den.schema.environment.imports = [
    {
      options.xmsg.caName = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "example.org xmsg";
        description = "Prefix of the xmsg federation CA common names (`<caName> root CA`, ...). Required by an environment with an xmsg federation node.";
      };
    }
  ];

  den.aspects.applications.dev.ai.mcp.xmsg = {
    settings.genieGuard.ninferUrl = lib.mkOption {
      type = lib.types.strMatching "https?://.+";
      default = "http://10.9.2.2:18020/v1";
      description = "OpenAI-compatible endpoint genie-guard asks for its verdicts (hyperqwen on cortex-cuda).";
    };

    # Message bodies for Mission Control's Show message (owner, 2026-12-06): each node keeps
    # the text of the sends it accepts. retentionSecs unset keeps xmsg's own default.
    settings.messageBodies = {
      capture = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Keep the text of each send this node accepts (programs.xmsg.messageBodies.capture), for the owner's Mission Control.";
      };
      retentionSecs = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        example = 2592000;
        description = "How long captured bodies are kept, in seconds; null keeps xmsg's default (7 days).";
      };
      users = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        example = [ "sini" ];
        description = "The users whose daemons capture; null is every user on the host.";
      };
    };

    settings.agentQuotaService.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Serve agent-quota on this host's xmsg as `agent-quota@<owner>.<host>`
        (`xmsg service exec`): each request runs `agent-quota --json` and replies with
        its rows. For the system owner only. agent-quota reads no credential file and
        hashes account ids itself (pkgs/by-name/agent-quota).
      '';
    };

    settings.input = lib.mkOption {
      type = lib.types.enum [
        "xmsg"
        "xmsg-held"
      ];
      default = "xmsg";
      description = "The flake input this host's xmsg daemon (and executor) is built from: `xmsg`, or `xmsg-held` to keep the host on an earlier revision while the rest of the fleet moves. Both must ship the same Nix modules.";
    };
    settings.laneDaemon = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether laneUsers' xmsg DAEMON also comes from `xmsg-lane`. false keeps only their executor on the lane: the daemon then builds from the same input as its Home Manager module and the fleet-rendered peers file (the module's flags and peer fields follow that input).";
    };
    settings.laneUsers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Users on this host whose xmsg daemon and executor come from the `xmsg-lane` input; everyone else keeps `xmsg`.";
    };

    settings.federation.nodes = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            port = lib.mkOption {
              type = lib.types.port;
              default = 7788;
              description = "This node's federation listener port (federation plan §6.4); each node on a host needs its own.";
            };
          };
        }
      );
      default = { };
      description = "Users on this host that run an xmsg federation node, `<user>.<host>`, each with a CA-signed leaf `xmsg-<user>-fed-ca` in the host's secretPath. Declaring one needs `agenix generate`, `git add` of the .age and .crt files, and `agenix rekey`. Its peers and leaves are derived (policies/xmsg.nix).";
    };

    # The fleet observer, PILOT (xmsg-design, owner-approved; Mission Control replaces its
    # login): `xmsg observe-collector` as the user's service on one host, reading the v2
    # observe export of the nodes that grant it (lib.fleet.collectorSourcesFor). Its
    # identity is `<user>.collector` (spiffe://<domain>/host/collector/user/<user>), a leaf
    # from the host intermediate.
    # The view needs an owner bearer even on loopback: the kanidm public client
    # `xmsg-collector` (services/security/kanidm.nix), introspected per request.
    settings.federation.collector = {
      enable = lib.mkEnableOption "the pilot fleet-observer collector for this host's federation user";
      user = lib.mkOption {
        type = lib.types.str;
        default = "sini";
        description = "The user who runs the collector; it needs a node on this host.";
      };
      networks = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        example = [
          "tailnet"
          "lan"
        ];
        description = "The networks (keys of the nodes' `addresses`) the collector reaches, in preference order. Setting it turns on lib.fleet's derived observation routing (relay through a hub where no network is shared) and the observe grants of service nodes owned by this user. Those grants are metadata only (no transcripts): a service such as matrix-xmsg carries other people's room messages. null keeps direct addressing and grants nothing.";
      };
      subject = lib.mkOption {
        type = lib.types.strMatching "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}";
        description = "The owner's kanidm person UUID, the only `sub` the collector admits.";
      };
      kanidmDomain = lib.mkOption {
        type = lib.types.str;
        example = "idm.example.org";
        description = "kanidm's name, for the issuer and the introspection endpoint.";
      };
    };

    settings.federation.relayedBy = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "sini.cortex" ];
      description = "Hubs (`<user>.<host>`) this host's nodes accept forwarded messages from: their peer entry gets `relayed` (xmsg hubs-and-leaves, forwarding through a hub).";
    };

    settings.federation.observedBy = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[a-z0-9-]+\\.collector");
      default = [ ];
      example = [ "sini.collector" ];
      description = "Collectors (`<user>.collector`) granted `observe` on this host's nodes of the same user (sini.collector observes sini's node, never vic's): node-wide, no labels, never send, reply or list. Service nodes this user owns on the host (matrix-xmsg) are granted too, metadata only, once that collector sets `networks`.";
    };

    # darwin hosts run their user's node under launchd (the xmsg home-manager module's
    # agent). They take the same secrets; no linger (a launchd agent lives with the
    # login), and no leaf firewall rules (leaf pods hub on the Linux nodes).
    darwin =
      {
        config,
        environment,
        host,
        ...
      }:
      let
        nodes = (fedOf host).nodes;
      in
      lib.mkIf (nodes != { }) {
        assertions = lib.mapAttrsToList (user: _: {
          assertion = config.users.users ? ${user};
          message = "xmsg federation: ${host.name} declares a node for ${user}, who has no account here.";
        }) nodes;
        age.secrets = fedSecrets { inherit config environment host; };
      };

    nixos =
      {
        config,
        environment,
        host,
        k3s-nodes,
        ...
      }:
      let
        nodes = (fedOf host).nodes;
        self' = user: nodeName host.name user;
        leavesOf =
          name:
          lib.filter (leafName: (topConfig.xmsg.fleet.grants.${name}.${leafName}.mailbox or false)) (
            builtins.attrNames (topConfig.xmsg.fleet.grants.${name} or { })
          );
        # The cluster's Mission Control reads each node that grants its owner's collector,
        # from the cluster's nodes (Cilium masquerades pod egress to the node IP).
        collectorRules = lib.optionalString (mcCluster != null) (
          lib.concatStrings (
            lib.mapAttrsToList (
              user: node:
              lib.optionalString (lib.elem "${user}.collector" ((fedOf host).observedBy or [ ])) ''
                ip saddr ${mcCluster.networks.control-plane.cidr} tcp dport ${toString node.port} accept comment "xmsg ${user}.collector (Mission Control, ${mcCluster.name})"
              ''
            ) nodes
          )
        );
        leafRules = lib.concatStrings (
          lib.concatLists (
            lib.mapAttrsToList (
              user: node:
              lib.concatMap (
                leafName:
                let
                  cluster = topConfig.xmsg.leafClusters.${leafName};
                  ks = lib.filter (n: n.clusterName == cluster) k3s-nodes;
                in
                assert lib.assertMsg (
                  ks != [ ]
                ) "xmsg federation: leaf ${leafName}'s cluster ${cluster} has no nodes";
                map (n: ''
                  ip saddr ${n.ip} tcp dport ${toString node.port} accept comment "xmsg leaf ${leafName}: ${n.hostname}"
                '') (lib.sort (a: b: a.hostname < b.hostname) ks)
              ) (leavesOf (self' user))
            ) nodes
          )
        );
      in
      {
        # Every xmsg node's federation port on this host, by node name: login users'
        # here, services' (services/matrix-xmsg.nix) and the genie tier buses'
        # (services/ai/genie-xmsg.nix) where they declare theirs.
        options.xmsg.federationPorts = lib.mkOption {
          type = lib.types.attrsOf lib.types.port;
          default = { };
          internal = true;
          description = "Federation port of each xmsg node on this host, by node name.";
        };

        config = lib.mkMerge [
          {
            assertions = [
              {
                assertion = lib.allUnique (lib.attrValues config.xmsg.federationPorts);
                message = "xmsg federation: two nodes on ${host.name} share a port: ${builtins.toJSON config.xmsg.federationPorts}.";
              }
            ];
            xmsg.federationPorts = lib.mapAttrs' (user: n: lib.nameValuePair (self' user) n.port) nodes;
          }
          (lib.mkIf (nodes != { }) {
            # A federated node is the user's xmsg, a user service: it must outlive their logins,
            # or peers lose it whenever the user is logged out. A user's own linger setting wins.
            users.users = lib.mapAttrs (_: _: { linger = lib.mkOverride 900 true; }) nodes;

            assertions = lib.mapAttrsToList (user: _: {
              assertion = config.users.users ? ${user};
              message = "xmsg federation: ${host.name} declares a node for ${user}, who has no account here.";
            }) nodes;

            # No firewall rule for peers: the tailnet interface is trusted
            # (core.network.tailscale), so the ports are reachable over the tailnet and
            # nowhere else, and each CA identity admits only the peers listed.
            age.secrets = fedSecrets { inherit config environment host; };

            # Leaves reach the port over the LAN from their cluster's nodes. The rules are
            # nftables syntax, which the iptables backend ignores, leaving the port closed.
            networking.nftables.enable = lib.mkIf (leafRules != "" || collectorRules != "") true;
            networking.firewall.extraInputRules = lib.mkIf (leafRules != "" || collectorRules != "") (
              leafRules + collectorRules
            );
          })
        ];
      };

    # The bot's matrix skill, folded into every agent aspect that reads agent-extensions;
    # it ships with the bot, so it changes with the bot's protocol. The xmsg skill, MCP
    # entries, tool permissions, agy hook, pi extension and opencode plugin are the
    # xmsg module's (homeManagerModules.xmsg, harness switches below).
    agent-extensions =
      { inputs', ... }:
      {
        type = "skill";
        skills.matrix = inputs'.matrix-xmsg.packages.matrix-skill;
      };

    homeManagerModules = { inputs', ... }: [ inputs'.xmsg.homeManagerModules.xmsg ];

    # xmsg.db: registrations, attestation and revocation state.
    persistHome.directories = [ ".local/state/xmsg" ];

    # TRANSITION SHIM (xmsg PR-A, 912ca97a; removed with xmsg-mqsh). xmsg now serves its
    # sockets from a managed namespace <rt>/xmsg-<uid>-<hex>/ instead of <rt>/xmsg/. New
    # clients compute that namespace themselves, but consumers built against the old
    # layout (genie-agent's guard, tier1 and dispatchers; MCP processes started before the
    # switch) look in <rt>/xmsg. The symlink <rt>/xmsg -> the namespace serves both.
    # Off where the daemon's sockets are pinned (programs.xmsg.server.sockets.dir): there is
    # no managed namespace to link, and the pre-start check would refuse to start xmsg.
    homeLinux =
      { config, pkgs, ... }:
      let
        shim = legacyShim pkgs ''
          legacy="''${XDG_RUNTIME_DIR:?}/xmsg"; parent="$XDG_RUNTIME_DIR"; export parent
        '';
      in
      lib.mkIf (config.programs.xmsg.server.sockets.dir == null) {
        systemd.user.services.xmsg.Service.ExecStartPre = [ shim.pre ];
        systemd.user.services.xmsg-legacy-link = {
          Unit = {
            Description = "xmsg legacy socket path <rt>/xmsg -> its managed namespace (transition shim, xmsg-mqsh)";
            After = [ "xmsg.service" ];
            BindsTo = [ "xmsg.service" ];
          };
          Service = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = shim.link;
          };
          Install.WantedBy = [ "xmsg.service" ];
        };
      };

    homeManager =
      {
        config,
        environment,
        host,
        inputs',
        osConfig,
        pkgs,
        ...
      }:
      let
        # The host guard serves the @genie bot's host as the standby to the pod guard.
        botEnabled = (host.settings.services.matrix-xmsg.rooms or [ ]) != [ ];
        guardEnabled = botEnabled && config.home.username == host.system-owner;
        # genie-agent's Tier 1 (services/ai/genie-tier1.nix) registers as `genie`, from
        # genie-root's own executable.
        tier1Enabled =
          host.hasAspect den.aspects.services.ai.genie-tier1 && config.home.username == host.system-owner;
        tier1Exe = lib.getExe inputs'.genie-agent.packages.genie-root;
        # The expert tiers' dispatchers (services/ai/genie-experts.nix) register one
        # service each, and their Claude sessions live in per-tier config dirs.
        genie = osConfig.services.genie-agent;
        # Off until the tiers' tokens exist (genie-experts.nix).
        expertsEnabled =
          host.hasAspect den.aspects.services.ai.genie-experts
          && genie.experts.enable
          && config.home.username == host.system-owner;
        expertTiers = [
          genie.experts.public
          genie.experts.trusted
        ];
        guardExe = lib.getExe inputs'.genie-agent.packages.genie-guard;
        # agent-quota@<owner>.<host>: registered by the `xmsg service exec` runner, so
        # the trusted executable is xmsg's own.
        agentQuotaEnabled =
          host.settings.applications.dev.ai.mcp.xmsg.agentQuotaService.enable
          && config.home.username == host.system-owner;

        me = config.home.username;
        node = (fedOf host).nodes.${me} or null;
        self' = nodeName host.name me;
        # Owner-attested Mission Control sends: a node the MC send leaf reaches DIRECTLY (its
        # rendered leaf entry, not routed, with `send`) accepts the leaf's mark for the MC owner's
        # verified identity. Relayed deliveries cannot carry the mark.
        mcLeafEntry =
          if node == null then
            null
          else
            (inputs.xmsg.lib.fleet.peersRenderedFor {
              fleet = topConfig.xmsg.fleet;
              self = self';
            })."mission-control.collector" or null;
        mcOwner =
          if mcCluster == null then
            null
          else
            mcCluster.settings.kubernetes.services.ai.mission-control.collector;
        ownerAttestedAccept =
          mcLeafEntry != null
          && !(mcLeafEntry.routed or false)
          && lib.elem "send" (mcLeafEntry.allow or [ ])
          && mcOwner != null
          && (mcOwner.ownerSubject or null) != null;

        collector = (fedOf host).collector;
        collectorOn = collector.enable && me == collector.user && mcCluster == null;
        collectorDir = "${config.xdg.configHome}/xmsg/observe-collector";
      in
      {
        programs.xmsg = {
          enable = true;
          # Hook-derived session activity export (--activity plus the Claude/Codex activity
          # hooks), so Mission Control's roster shows each session's state instead of
          # "unknown" (owner's fleet-wide Mission Control grant, 2026-12-05).
          activity.enable = true;
          # Linux runs our own build (pkgs/by-name/xmsg, also the genie tiers' bus); it is
          # Linux-only, so darwin takes the module's default, the input's own package.
          package = lib.mkIf pkgs.stdenv.hostPlatform.isLinux (
            pkgs.local.xmsg.override {
              xmsg-src =
                if
                  host.settings.applications.dev.ai.mcp.xmsg.laneDaemon
                  && lib.elem config.home.username host.settings.applications.dev.ai.mcp.xmsg.laneUsers
                then
                  inputs.xmsg-lane
                else
                  inputs.${host.settings.applications.dev.ai.mcp.xmsg.input};
            }
          );
          server = {
            enable = true;
            # The bot itself registers on its own node (services/matrix-xmsg.nix).
            svcExe =
              lib.optionalAttrs guardEnabled { genie-guard = guardExe; }
              // lib.optionalAttrs tier1Enabled { genie = tier1Exe; }
              // lib.optionalAttrs expertsEnabled (
                lib.listToAttrs (
                  map (t: lib.nameValuePair t.serviceName (lib.getExe genie.experts.dispatcherPackage)) expertTiers
                )
              );
            extraSessionsDirs = lib.optionals expertsEnabled (
              map (t: "${genie.stateDir}/claude-${t}/sessions") [
                "public"
                "trusted"
              ]
            );
            federation = lib.mkIf (node != null) {
              enable = true;
              inherit (node) port;
              fleet = {
                value = topConfig.xmsg.fleet;
                self = self';
                hostOwned = [ ];
              };
              cert = caCrt (host.secretPath + "/${leafName me}.crt");
              key = osConfig.age.secrets.${leafName me}.path;
              ownerAttestedSend = lib.mkIf ownerAttestedAccept {
                accept = {
                  # Exactly one identity: the send leaf's own, never the first of several.
                  leaf =
                    assert lib.assertMsg (
                      builtins.length mcLeafEntry.identities == 1
                    ) "xmsg: the mission-control.collector peer entry must carry exactly one identity";
                    builtins.head mcLeafEntry.identities;
                  # The MC owner's authorized binding, one exact (issuer, subject) pair per provider.
                  owners = [
                    {
                      issuer = "https://${
                        topConfig.den.environments.${mcCluster.environment}.getDomainFor "kanidm"
                      }/oauth2/openid/mission-control";
                      subject = mcOwner.ownerSubject;
                    }
                  ];
                };
              };
            };
          };
          # The pilot collector (settings.federation.collector), loopback only: no web_tls.
          # Its key and certificate are runtime paths, never store paths (the module asserts
          # it): the key from agenix, the certificate a symlink the user's config owns.
          observeCollector = lib.mkIf collectorOn {
            enable = true;
            config = {
              client_cert = "${collectorDir}/client.crt";
              client_key = osConfig.age.secrets.${collectorLeafName me}.path;
              auth = {
                issuer = "https://${collector.kanidmDomain}/oauth2/openid/xmsg-collector";
                introspection_url = "https://${collector.kanidmDomain}/oauth2/token/introspect";
                subjects = [ collector.subject ];
                audience = "xmsg-collector";
                hosted_client = "xmsg-collector";
              };
              # Every node that grants this collector observe, direct or through its hub.
              # Every source asks for session labels (the collector grant has
              # observeLabels); collectorSourcesFor leaves the flag unset.
              sources = map (s: s // { labels = true; }) (
                inputs.xmsg.lib.fleet.collectorSourcesFor {
                  fleet = topConfig.xmsg.fleet;
                  self = "${me}.collector";
                }
              );
            };
          };
          # The transcript stores Mission Control may read (with the collector grant's
          # observeTranscript): Codex rollouts, Claude projects for sessions under the home and
          # /tmp (repos, executor worktrees, scratch worktrees), and agy conversations.
          messageBodies =
            let
              mb = host.settings.applications.dev.ai.mcp.xmsg.messageBodies;
            in
            lib.mkIf
              (node != null && mb.capture && (mb.users == null || lib.elem config.home.username mb.users))
              (
                { capture = true; } // lib.optionalAttrs (mb.retentionSecs != null) { inherit (mb) retentionSecs; }
              );
          harnessTranscripts = lib.mkIf (node != null) {
            codex = true;
            claudeProjectRoots = {
              ${config.home.homeDirectory} = "${config.home.homeDirectory}/.claude/projects";
              # macOS's /tmp is a symlink; the root must be the cwd's own realpath.
              ${if pkgs.stdenv.hostPlatform.isDarwin then "/private/tmp" else "/tmp"} =
                "${config.home.homeDirectory}/.claude/projects";
            };
            agyConversations = "${config.home.homeDirectory}/.gemini/antigravity-cli/conversations";
          };
          harnesses =
            lib.genAttrs
              [
                "claude"
                "agy"
                "pi"
                "opencode"
                "hermes"
                "codex"
              ]
              (_: {
                enable = true;
              });
        };

        # The collector's certificate at a runtime path (observeCollector refuses store paths).
        home.file = lib.mkIf collectorOn {
          "${lib.removePrefix "${config.home.homeDirectory}/" collectorDir}/client.crt".source = caCrt (
            host.secretPath + "/${collectorLeafName me}.crt"
          );
        };

        # upstream renders the systemd unit (Linux) or launchd agent (darwin) and the
        # matching svcExe entry, so agent-quota@<owner>.<host> registers on both.
        programs.xmsg.server.execServices.agent-quota = lib.mkIf agentQuotaEnabled {
          command = lib.getExe pkgs.local.agent-quota;
          args = [ "--json" ];
        };

        # The api-key file is the hyperqwen home-manager secret, decrypted for the owner.
        systemd.user.services.genie-guard = lib.mkIf guardEnabled {
          Unit = {
            Description = "genie-guard: guard-in verdicts for the @genie bot";
            After = [ "xmsg.service" ];
            Wants = [ "xmsg.service" ];
          };
          Service = {
            # A user unit gets no login-shell variables: pass the pinned sockets explicitly.
            Environment =
              let
                d = config.programs.xmsg.server.sockets.dir;
              in
              lib.optionals (d != null) [
                "XMSG_HTTP_SOCK=${d}/http.sock"
                "XMSG_AGENT_SOCK=${d}/agent.sock"
                "XMSG_REGISTER_SOCK=${d}/register.sock"
              ];
            ExecStart = lib.escapeShellArgs [
              guardExe
              "--ninfer-url"
              host.settings.applications.dev.ai.mcp.xmsg.genieGuard.ninferUrl
              "--api-key-file"
              "%h/.config/hyperqwen/api-key"
            ];
            Restart = "on-failure";
            RestartSec = 10;
            # Only what an unprivileged user manager applies without a user namespace
            # (seccomp, no_new_privs, umask). The guard spawns nothing, and it is a
            # Node SEA, so no MemoryDenyWriteExecute (V8 JIT).
            NoNewPrivileges = true;
            LockPersonality = true;
            RestrictRealtime = true;
            RestrictSUIDSGID = true;
            SystemCallArchitectures = "native";
            # The model over HTTP, xmsg over unix sockets, netlink for getaddrinfo.
            RestrictAddressFamilies = [
              "AF_UNIX"
              "AF_INET"
              "AF_INET6"
              "AF_NETLINK"
            ];
            UMask = "0077";
          };
          Install.WantedBy = [ "default.target" ];
        };
      };
  };
}
