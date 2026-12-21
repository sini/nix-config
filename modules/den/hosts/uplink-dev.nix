# uplink-dev: a dev microvm on uplink for den-ag-design sessions, which outgrew
# bitstream (32 GB, 12 threads). Delivered as a child of uplink (uplink.nix
# `guests`), modelled on cortex-cuda without the GPU.
#
# Storage:
#   /nix/.ro-store   uplink's store, read-only over virtiofs
#   /nix/.rw-store   the persistent store volume (microvm.persistentStore): the
#                    overlay's upper layer, and /nix/var/nix (database, gcroots,
#                    profiles) bound from it, so devshells survive a restart. The
#                    store is Nix's local-overlay store over uplink's daemon (over
#                    vsock); uplink keeps what this guest depends on as GC roots,
#                    and a reconcile repairs what uplink's GC took anyway. See
#                    docs/microvm-persistent-store.md. Its scratch entry below is
#                    overridden while the feature is on, and comes back with it off.
#   /nix/store       the overlay of the two
#   /tmp             agents' scratchpads and local build dirs, a scratch disk
#   /persist, /cache ext4 on zvols zroot/local/microvms/uplink-dev-{persist,cache}
#                    (microvm.stateBackend); their old uplink directories,
#                    /{persist,cache}/microvms/uplink-dev, are tombstones beside a
#                    .pre-zvol backup since the migration (§2.10)
#
# Memory: 96 GB, ballooned (owner, 2026-12-21). Free-page reporting returns the guest's
# free pages to uplink, and the guest drops its clean page cache every 30 min so idle
# memory becomes free; uplink's own services use little (measured 2026-12-21).
# TODO: nothing snapshots or backs up uplink's /persist (or any zfs-disk-single
#       host's): the property is set but no snapshot service runs. Beads databases
#       and unpushed worktrees here live only on that dataset.
{ den, lib, ... }:
let
  # Its own SSH host key (also its agenix identity): uplink decrypts it into
  # hostKeyShare, mounted read-only here at hostKeyDir; never uplink's identity.
  hostKeyShare = "/var/lib/microvms/uplink-dev/host-key";
  hostKeyDir = "/etc/ssh/host-key";
  mac = "02:00:00:01:02:01";
  lanIp = "10.10.11.1";
  resolvers = import ../aspects/core/network/_resolvers.nix { inherit lib; };
  plan = import ../schema/_address-plan.nix { inherit lib; };
in
{
  den.hosts.x86_64-linux.uplink-dev = {
    channel = "nixos-unstable";
    # Its environment is where it sits on the network (uplink's prod VLAN), not what it is
    # used for.
    environment = "prod";
    system-owner = "sini";
    system-access-groups = [ "server-access" ];
    intoAttr = [ ]; # delivered as a child of uplink, not a standalone nixosConfiguration

    # A raw guest entity: the host-submodule defaults for these never compute.
    secretPath = ./. + "/../../../.secrets/hosts/uplink-dev";
    public_key = ./. + "/../../../.secrets/hosts/uplink-dev/ssh_host_ed25519_key.pub";
    facts = ./. + "/../../../hosts/uplink/facter.json";

    # The guests policy forwards home-manager only for the raw entity's own
    # `users` (fleet access groups never resolve onto a raw guest).
    users.sini = { };

    # On the prod LAN beside the other static servers, through uplink's br0.
    networking.interfaces.vm-dev = {
      ipv4 = [ "${lanIp}/16" ];
      # The tap's guest-side address (microvm.interfaces below): its DHCP reservation's key.
      inherit mac;
    };

    microvm.scratchVolumes = {
      "/nix/.rw-store" = 262144; # 256 GiB ceiling, sparse
      "/tmp" = 131072; # 128 GiB ceiling, sparse
    };
    microvm.vsockCid = 3;
    microvm.persistentStore.enable = true;
    # /persist and /cache on zvols, not virtiofs (docs/microvm-persistent-store.md §2.10).
    microvm.stateBackend = "zvol";

    # sini's xmsg node here, so its sessions reach sini@bitstream and sini@cortex; the
    # links are derived (policies/xmsg.nix), authenticated by the xmsg CA.
    settings.applications.dev.ai.mcp.xmsg.federation.nodes.sini = { };
    # sini's node here grants the fleet observer (and Mission Control's roster) observe.
    settings.applications.dev.ai.mcp.xmsg.federation.observedBy = [ "sini.collector" ];

    # Message bodies for Mission Control's Show message, kept 30 days (owner, 2026-12-06).
    settings.applications.dev.ai.mcp.xmsg.messageBodies = {
      capture = true;
      retentionSecs = 30 * 24 * 3600;
    };
    settings.applications.dev.ai.mcp.hindsight.handoffRepos = [ "Documents/repos/sini/den-ag-design" ];
    settings.applications.dev.security.ssh-agent-mux.siniFork = true;
    # Two xmsg runners: one queued main run sat behind branch runs for over an hour
    # (2026-12-11). Both share the runner slice's caps.
    settings.services.ci.github-runners = {
      # sini/gen-merge (owner, 2026-12-21): 3 runners, idle until gen-merge's workflow
      # targets [self-hosted, nix] behind the same-repo `if:` guard (see the aspect header).
      repos = [
        "sini/xmsg"
        "sini/gen-merge"
      ];
      instances = {
        "sini/xmsg" = 2;
        "sini/gen-merge" = 3;
      };
      # xmsg: two concurrent jobs at the measured 7.4G peak, plus mutant shards; gen-merge's
      # evals are capped at 12G each by its own rules. The guest has 96 GB, ballooned.
      memoryMax = "48G";
      cpuQuota = "1200%";
    };
  };

  den.aspects.uplink-dev = {
    includes = with den.aspects; [
      # Self-hosted GitHub Actions runners (owner, 2026-12-05); inert until the token exists.
      services.ci.github-runners
      roles.default
      roles.dev
      services.monitoring.prometheus-exporter
      services.alloy
      den.policies.microvm-guest-unpersist-pinned
    ];

    nixos =
      {
        config,
        dns-resolvers,
        environment,
        ...
      }:
      {
        networking.hostName = "uplink-dev";

        # Free-page reporting returns only free pages, and the kernel keeps idle memory as
        # page cache. Dropping the clean page cache periodically turns that into free
        # pages, which the balloon then reports back to uplink.
        systemd.services.drop-page-cache = {
          description = "Drop the clean page cache so free-page reporting returns it to uplink";
          serviceConfig.Type = "oneshot";
          script = "echo 1 > /proc/sys/vm/drop_caches";
        };
        systemd.timers.drop-page-cache = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "30min";
            OnUnitActiveSec = "30min";
          };
        };
        # The guest gets an already-instantiated pkgs; its config is set there.
        nixpkgs.config = lib.mkForce { };

        microvm = {
          guest.enable = true;
          optimize.enable = true;
          vcpu = 16;
          mem = 98304;
          # virtio-balloon with free-page reporting (and deflate-on-oom): the guest hands
          # memory it isn't using back to uplink without the balloon ever being inflated.
          balloon = true;
          interfaces = [
            {
              id = "vm-dev";
              type = "tap";
              inherit mac;
            }
          ];
          shares = [
            {
              source = hostKeyShare;
              mountPoint = hostKeyDir;
              tag = "host-key";
              proto = "virtiofs";
            }
          ];
        };

        # The store and its database persist together on their own volume
        # (microvm.persistentStore); persisting /nix through impermanence would
        # split them, or outlive uplink's GC.
        assertions = [
          {
            assertion =
              !(lib.any (p: lib.any (d: lib.hasPrefix "/nix" (d.directory or d)) p.directories) (
                lib.attrValues (config.environment.persistence or { })
              ));
            message = "uplink-dev: /nix must not be persisted (see the host file)";
          }
        ];

        # No virtual console in the VM: vconsole setup can only fail.
        console.enable = false;

        environment.etc."machine-id" = {
          mode = "0644";
          text = (builtins.hashString "md5" "uplink-dev") + "\n";
        };

        networking.firewall.allowedTCPPorts = [ 22 ];

        systemd.network = {
          enable = true;
          networks."20-lan" = {
            matchConfig.MACAddress = mac;
            networkConfig = {
              Address = [
                "${lanIp}/16"
                (plan.addressIn environment.networks.default.ipv6_cidr (plan.tokenOf lanIp))
              ];
              Gateway = "10.10.0.1";
              DNS = resolvers.plainResolversFor environment dns-resolvers;
              IPv6AcceptRA = true;
              DHCP = "no";
            };
            # The list is exactly the environment's: no RDNSS from the router, and
            # none from the DHCPv6 client an RA's managed flag starts (DHCP = "no"
            # does not stop it; uplink-dev listed the router's address from it).
            # The address plan's keys, as the networking aspect writes them for a LAN
            # link (docs/address-plan.md §2.2): the token as the GUA's interface
            # identifier, no DHCPv6 lease beside it, and (above) the token's static ULA.
            ipv6AcceptRAConfig = {
              UseDNS = false;
              Token = "static:${plan.tokenOf lanIp}";
              DHCPv6Client = false;
            };
            dhcpV6Config.UseDNS = false;
            # The cluster's LoadBalancer pool via uplink, the prod BGP hub, which holds a
            # per-address route to the announcing node. Through the gateway this breaks:
            # the guest shares 10.10.0.0/16 with the nodes, so a node's reply comes back
            # on-link, the gateway sees only half the connection, and it drops the rest
            # (measured 2026-11-09: SYN to 10.10.0.1, SYN-ACK from axon-03, data never
            # acknowledged). The reply still returns on-link; uplink forwards statelessly.
            routes = [
              {
                Destination = den.clusters.axon.networks.kubernetes-loadbalancers.cidr;
                Gateway = lib.head (
                  lib.splitString "/" (lib.head den.hosts.x86_64-linux.uplink.networking.interfaces.enp4s0.ipv4)
                );
              }
            ];
          };
        };

        # core.users.shell enables zsh in the `os` class, but the guest delivery
        # route collects only `nixos`, so the users' zsh login shell needs it here.
        programs.zsh.enable = true;

        # The key share must be mounted before agenix runs in activation.
        fileSystems.${hostKeyDir}.neededForBoot = true;
        age.identityPaths = lib.mkForce [ "${hostKeyDir}/ssh_host_ed25519_key" ];

        services.openssh.hostKeys = lib.mkForce [
          {
            path = "${hostKeyDir}/ssh_host_ed25519_key";
            type = "ed25519";
          }
        ];
      };
  };
}
