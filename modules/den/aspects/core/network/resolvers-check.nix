# The client side of the filtering resolver (docs/dns-resolver.md §3), each
# property with a control that must fail the same predicate:
#   dns-clients  test 5 (eval part): every static host's and guest's LAN link
#                lists exactly its environment's instances (prod: the cluster's
#                LAN (L2) address, then uplink; dev: uplink) then its gateway, in plain DNS, with no
#                RDNSS, and tailscale takes --accept-dns=false; those hosts route
#                ts.<domain> to a resolved global scope of the same instances without
#                the gateway (an unjoined host's quad-100 SERVFAIL can't demote the
#                LAN link to it); blade (roaming) keeps MagicDNS, its Wi-Fi is
#                NetworkManager's with DHCP only in the initrd. Controls: the same
#                predicates over dns.resolvers = [ ] and over blade fail, and
#                axon-01 on the pre-cutover list (uplink alone) fails.
#                headscale lists prod's dns.roamingResolvers (the cluster's, then
#                uplink's) without the gateway, not the hosts' list (control).
#                The failback timer (§2.4) is on exactly those hosts, not on
#                blade, and probes a peer's pinned tailnet name (control: a
#                name no host has).
#                test 11 (eval part): every host collects dns-resolvers, by design.
#   dns-d10      test 7: the hard-coded resolver grep matches nothing in
#                modules/den. Controls: it matches the five removed sites, and
#                not the environment files' "#name" upstreams or acme resolver.
#   nix build .#checks.x86_64-linux.dns-clients .#checks.x86_64-linux.dns-d10
{ config, lib, ... }:
let
  resolvers = import ./_resolvers.nix { inherit lib; };
  inherit (config.flake) nixosConfigurations;
  inherit (config.den) environments;
  hosts = config.den.hosts.x86_64-linux;
  manager = config.den.aspects.core.network.manager;
  uplink = nixosConfigurations.uplink.config;
  guest = parent: name: nixosConfigurations.${parent}.config.microvm.vms.${name}.config.config;

  # Blocky's own listen address, as uplink renders it, and the cluster's LAN address.
  blocky = lib.head (lib.splitString ":" (lib.head uplink.services.blocky.settings.ports.dns));
  axonDns = config.den.clusters.axon.networks.kubernetes-lan-loadbalancers.assignments.blocky-lan;
  # Both environments name the cluster instance first (docs/dns-resolver.md §2.7;
  # dev since the uplink maintenance plan), then uplink's.
  instances.prod = [
    axonDns
    blocky
  ];
  instances.dev = instances.prod;
  expected = env: instances.${env} ++ [ environments.${env}.networks.default.gatewayIp ];

  # Each family's LAN link (test 5): host, environment, its config, link name.
  families = {
    uplink = {
      env = "prod";
      cfg = uplink;
      link = "br0";
    };
    cortex = {
      env = "dev";
      cfg = nixosConfigurations.cortex.config;
      link = "br0";
    };
    axon-01 = {
      env = "prod";
      cfg = nixosConfigurations.axon-01.config;
      link = "enp2s0";
    };
    bitstream = {
      env = "dev";
      cfg = nixosConfigurations.bitstream.config;
      link = "bond0";
    };
    uplink-dev = {
      env = "prod";
      cfg = guest "uplink" "uplink-dev";
      link = "20-lan";
    };
    cortex-cuda = {
      env = "dev";
      cfg = guest "cortex" "cortex-cuda";
      link = "20-lan";
    };
  };
  net = f: f.cfg.systemd.network.networks.${f.link};
  onResolver =
    f:
    (net f).networkConfig.DNS == expected f.env
    && ((net f).networkConfig.DNSOverTLS or false) == false
    && ((net f).ipv6AcceptRAConfig.UseDNS or true) == false
    && ((net f).dhcpV6Config.UseDNS or true) == false
    && f.cfg.services.resolved.settings.Resolve.FallbackDNS == expected f.env;
  # ts.<domain> goes to the global scope only, served by the instances without the gateway.
  resolve = f: f.cfg.services.resolved.settings.Resolve;
  tsScope =
    f:
    (resolve f).DNS == instances.${f.env}
    && (resolve f).Domains == "~ts.${environments.${f.env}.domain}"
    && !(lib.elem environments.${f.env}.networks.default.gatewayIp (resolve f).DNS);
  leftMagicDns = cfg: lib.elem "--accept-dns=false" cfg.services.tailscale.extraSetFlags;
  hasFailback = cfg: cfg.systemd.timers ? dns-failback;
  # The probe is a fleet tailnet name: the client pins it as a peer's tsName.
  probeOf = cfg: cfg.systemd.services.dns-failback.environment.DNS_FAILBACK_PROBE;
  tsNames = cfg: lib.concatMap (k: k.hostNames) (lib.attrValues cfg.services.openssh.knownHosts);
  probesTsName = name: cfg: lib.elem name (tsNames cfg);

  # headscale serves from the cluster (9db0876f), so its nameservers are read from the
  # rendered config there, not from uplink, which no longer runs it.
  headscaleGlobal =
    (builtins.fromJSON
      (lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "headscale-config")
        (throw "dns-clients: no headscale-config ConfigMap")
        config.flake.nixidyEnvs.x86_64-linux.axon.config.applications.headscale.objects
      ).data."config.yaml"
    ).dns.nameservers.global;

  blade = nixosConfigurations.blade.config;
  noResolvers =
    env:
    env
    // {
      dns = env.dns // {
        resolvers = [ ];
      };
    };

  # test 11: the admitted fleet-wide collection.
  collectsResolvers = host: config.den.policies.collect-dns-resolvers.fn { inherit host; } != [ ];

  clientChecks =
    lib.mapAttrs' (n: f: lib.nameValuePair "${n}OnResolver" (onResolver f)) families
    // lib.mapAttrs' (n: f: lib.nameValuePair "${n}LeftMagicDns" (leftMagicDns f.cfg)) families
    // lib.mapAttrs' (n: f: lib.nameValuePair "${n}HasFailback" (hasFailback f.cfg)) families
    // lib.mapAttrs' (n: f: lib.nameValuePair "${n}TsScope" (tsScope f)) families
    // lib.mapAttrs' (n: f: lib.nameValuePair "${n}ProbesTsName" (probesTsName (probeOf f.cfg) f.cfg)) (
      removeAttrs families [ "uplink" ]
    )
    // {
      # The timer is on exactly the hosts that leave MagicDNS; blade is the control.
      failbackIffLeftMagicDns = lib.all (c: hasFailback c == leftMagicDns c) (
        [ blade ] ++ map (f: f.cfg) (lib.attrValues families)
      );
      bladeNoFailback = !(hasFailback blade);
      probeControlFails =
        !(probesTsName "gone.ts.${environments.dev.domain}" nixosConfigurations.cortex.config);
      # blade's Wi-Fi is NetworkManager's in stage 2; networkd has it only in the initrd.
      bladeWifiIsNetworkManagers =
        !(blade.systemd.network.networks ? wlo1)
        && !(lib.elem "wlo1" blade.networking.networkmanager.unmanaged)
        && blade.boot.initrd.systemd.network.networks ? wlo1;
      # Controls: the scope predicate fails with the gateway in it, and on blade (MagicDNS).
      tsScopeGatewayFails =
        !(tsScope (
          families.cortex
          // {
            cfg = lib.recursiveUpdate families.cortex.cfg {
              services.resolved.settings.Resolve.DNS = expected "dev";
            };
          }
        ));
      bladeHasNoTsScope = (blade.services.resolved.settings.Resolve.Domains or [ ]) == [ ];
      bladeKeepsMagicDns = !(leftMagicDns blade);
      # Controls: the predicate that moves a host fails without resolvers, and for a roaming host.
      unsetKeepsLists = resolvers.resolversFor { } (noResolvers environments.prod) [ ] == null;
      unsetKeepsMagicDns =
        !(resolvers.leavesMagicDns manager (noResolvers environments.dev) hosts.cortex);
      roamingKeepsMagicDns = !(resolvers.leavesMagicDns manager environments.dev hosts.blade);
      staticLeavesMagicDns = resolvers.leavesMagicDns manager environments.dev hosts.cortex;
      # headscale (c): prod's roaming instances (the cluster's, then uplink's;
      # dns.roamingResolvers), no gateway, then the plain upstreams. Control: the hosts'
      # list, which carries the gateway, is not it.
      headscaleRoaming = headscaleGlobal == instances.prod ++ resolvers.plainUpstreams environments.prod;
      headscaleNotHostsList =
        headscaleGlobal != expected "prod" ++ resolvers.plainUpstreams environments.prod;
      # Control: the pre-cutover list (uplink alone) is not what prod's hosts carry.
      cutoverUplinkOnlyFails =
        !(onResolver (
          families.axon-01
          // {
            cfg = lib.recursiveUpdate families.axon-01.cfg {
              systemd.network.networks.enp2s0.networkConfig.DNS = [
                blocky
                environments.prod.networks.default.gatewayIp
              ];
            };
          }
        ));
      axonCollectsResolvers = collectsResolvers hosts.axon-01;
    };
  failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) clientChecks);

  # test 7. The fixture spells the literals with ${q} so this file holds none.
  q = ''"'';
  pattern = ''"(8\.8\.8\.8|1\.1\.1\.1|1\.0\.0\.1)"'';
  # The five sites docs/dns-resolver.md §1 lists, two literals each, space-separated.
  removedSites = {
    "coredns.nix" = "1.1.1.1 8.8.8.8";
    "headscale.nix" = "1.1.1.1 1.0.0.1";
    "docker.nix" = "8.8.8.8 1.1.1.1";
    "cortex-cuda.nix" = "1.1.1.1 8.8.8.8";
    "uplink-dev.nix" = "1.1.1.1 8.8.8.8";
  };
  envFiles = ../../../environments;
in
{
  perSystem =
    { pkgs, system, ... }:
    {
      checks = lib.optionalAttrs (system == "x86_64-linux") {
        dns-clients = pkgs.runCommand "dns-clients" { } ''
          failed=${lib.escapeShellArg (lib.concatStringsSep " " failed)}
          if [ -n "$failed" ]; then
            echo "dns-clients: failed: $failed" >&2
            exit 1
          fi
          echo "dns-clients: ${toString (lib.length (lib.attrNames clientChecks))} properties hold"
          touch $out
        '';
        dns-d10 = pkgs.runCommand "dns-d10" { nativeBuildInputs = [ pkgs.ripgrep ]; } ''
          rg() { command rg -n ${lib.escapeShellArg pattern} "$@"; }
          if rg ${../../..}; then
            echo "dns-d10: a hard-coded resolver list remains in modules/den" >&2
            exit 1
          fi
          mkdir sites
          ${lib.concatStrings (
            lib.mapAttrsToList (f: ls: ''
              printf '%s\n' ${lib.escapeShellArgs (map (l: "${q}${l}${q}") (lib.splitString " " ls))} > sites/${f}
            '') removedSites
          )}
          matched=$(rg --no-filename sites | wc -l)
          if [ "$matched" -ne 10 ] || [ "$(command rg -l ${lib.escapeShellArg pattern} sites | wc -l)" -ne 5 ]; then
            echo "dns-d10: control: the pattern matched $matched of the five removed sites' 10 lines" >&2
            exit 1
          fi
          if rg ${envFiles} || ! command rg -q -F '1.1.1.1' ${envFiles}; then
            echo "dns-d10: control: the pattern does not separate the environments' upstreams and acme resolver" >&2
            exit 1
          fi
          echo "dns-d10: no hard-coded list; the pattern matches the five removed sites and spares the environment files"
          touch $out
        '';
      };
    };
}
