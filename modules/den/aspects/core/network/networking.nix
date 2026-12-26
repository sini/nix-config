{
  den,
  lib,
  ...
}:
let
  resolvers = import ./_resolvers.nix { inherit lib; };
  plan = import ../../../schema/_address-plan.nix { inherit lib; };
in
{
  den.aspects.core.network.networking = {
    nixos =
      {
        config,
        dns-resolvers,
        environment,
        host,
        pkgs,
        ...
      }:
      let
        inherit (lib)
          attrNames
          concatMap
          findFirst
          imap0
          length
          listToAttrs
          map
          mapAttrsToList
          optional
          optionalAttrs
          optionals
          subtractLists
          unique
          ;

        netCfg = host.networking;

        # A non-roaming host's links use the environment's filtering resolvers, then
        # the gateway, in plain DNS (docs/dns-resolver.md §2.4b); null keeps the
        # environment's DoT upstreams.
        lanResolvers =
          if resolvers.leavesMagicDns den.aspects.core.network.manager environment host then
            resolvers.resolversFor { } environment dns-resolvers
          else
            null;

        tailnetResolvers = resolvers.resolversFor { gateway = false; } environment dns-resolvers;

        # The first host instance's tailnet name (hostsfile.nix's tsName), which
        # every instance answers through quad-100: the first server answering it
        # means it answers tailnet names again. A cluster instance has no node name.
        failback =
          import ./_failback.nix
            {
              inherit pkgs;
              systemd = config.systemd.package;
            }
            "${
              lib.findFirst (
                n: !(den.clusters ? ${n})
              ) (throw "dns-failback: dns.resolvers names no host instance to probe") environment.dns.resolvers
            }.ts.${environment.domain}";

        mkNameValue = name: value: { inherit name value; };

        # Common route configuration for TCP optimization
        mkRoute =
          gateway: extra:
          {
            Gateway = gateway;
            InitialCongestionWindow = 50;
            InitialAdvertisedReceiveWindow = 50;
          }
          // extra;

        # ======================================================================
        # Network config generator
        # ======================================================================

        effectiveDhcp =
          ifCfg:
          if ifCfg.dhcp != null then
            ifCfg.dhcp
          else if !(ifCfg.managed or true) then
            "none"
          else if length (ifCfg.ipv4 or [ ]) > 0 then
            "ipv6"
          else
            "yes";

        effectiveLinkLocal =
          ifCfg:
          if ifCfg.linkLocal != null then
            ifCfg.linkLocal
          else if ifCfg.managed or true then
            "ipv6"
          else
            "no";

        effectiveRequiredForOnline =
          ifCfg: if ifCfg.requiredForOnline != null then ifCfg.requiredForOnline else "routable";

        mkManagedNetworkConfig =
          ifCfg:
          let
            ipv4Addrs = ifCfg.ipv4 or [ ];
            ipv6Addrs = ifCfg.ipv6 or [ ];
            dhcp = effectiveDhcp ifCfg;
            defaultNet = environment.networks.default or null;
            # Declared addresses in the LAN's ULA (networks.default.ipv6_cidr), held
            # without DAD (Blocky's ::53, docs/dns-resolver.md §2.4(a)).
            ula = if defaultNet != null then environment.ipv6On "default" ipv6Addrs else [ ];
            # Only an interface declaring advertiseUla sends RAs: the ULA's prefix
            # on-link, which no router advertises, so LAN clients reach it directly.
            advertise =
              if !(ifCfg.advertiseUla or false) then
                false
              else if (defaultNet.ipv6_cidr or null) == null then
                throw "den: host '${host.name}' declares advertiseUla, but its environment's default network has no ipv6_cidr"
              else
                true;
            # The link's IPv4 on the LAN, as its IPv6 interface identifier
            # (docs/address-plan.md §2.2): SLAAC forms the GUA from whatever prefix
            # the router announces, and the ULA is static.
            lanIp =
              if defaultNet == null then
                null
              else
                findFirst (plan.ipv4InCidr defaultNet.cidr) null (
                  map (a: builtins.head (lib.splitString "/" a)) ipv4Addrs
                );
            token = if lanIp == null then null else plan.tokenOf lanIp;
            tokenUla =
              if token == null || (defaultNet.ipv6_cidr or null) == null then
                null
              else
                plan.addressIn defaultNet.ipv6_cidr token;
          in
          {
            networkConfig = {
              Address = ipv4Addrs ++ subtractLists ula ipv6Addrs ++ optional (tokenUla != null) tokenUla;
              DHCP = dhcp;
              # Explicit, so networkd keeps accepting the router's RAs while it sends its own.
              IPv6AcceptRA = true;
              IPv6PrivacyExtensions = if ifCfg.privacyExtensions != null then ifCfg.privacyExtensions else "yes";
              LinkLocalAddressing = effectiveLinkLocal ifCfg;
              DNS =
                if lanResolvers != null then
                  lanResolvers
                else
                  (environment.networks.default or { }).dnsServers or [ ];
              # Blocky and the gateway speak no DoT, and resolved's DoT mode is per link.
              DNSOverTLS = lanResolvers == null;
              # No per-link DNSSEC: it would override services.resolved.dnssec.
              # The upstreams validate; resolved's own validation fails CNAME
              # chains into unsigned zones ("failed-auxiliary", e.g. the
              # registry.k8s.io -> us-west2-docker.pkg.dev image redirect).
            }
            // optionalAttrs advertise { IPv6SendRA = true; };
            # No DAD: a service binds the address at boot, and a tentative address refuses bind().
            addresses = map (a: {
              Address = a;
              DuplicateAddressDetection = "none";
            }) ula;
            # Prefix-only RAs: lifetime 0 (never a default router, RFC 4861 §4.2),
            # on-link and not autonomous (clients add the route, not an address).
            ipv6SendRAConfig = optionalAttrs advertise {
              RouterLifetimeSec = 0;
              # shortcut: mirrors prod Default's RA flags (DHCPv6 assignment: M and O set),
              # so a client never sees the two routers disagree; a SLAAC network wants Managed = false.
              Managed = true;
              OtherInformation = true;
              EmitDNS = false;
              EmitDomains = false;
            };
            ipv6Prefixes = optionals advertise [
              {
                Prefix = environment.networks.default.ipv6_cidr;
                AddressAutoconfiguration = false;
              }
            ];
            # Drop SLAAC address autoconf when an interface opts out (static-only
            # addressing); RA is still used for the on-link prefix + default route.
            # With resolvers, the list is exactly the environment's: no RDNSS or
            # DHCPv6 servers from the router.
            # A LAN link's one stable GUA is its token: no DHCPv6 lease beside it,
            # which the router's managed flag would otherwise start.
            ipv6AcceptRAConfig =
              optionalAttrs (ifCfg.acceptRAAutonomousPrefix or null != null) {
                UseAutonomousPrefix = ifCfg.acceptRAAutonomousPrefix;
              }
              // optionalAttrs (token != null) {
                Token = "static:${token}";
                DHCPv6Client = false;
              }
              // optionalAttrs (lanResolvers != null) { UseDNS = false; };
            dhcpV6Config = {
              UseDelegatedPrefix = true;
              PrefixDelegationHint = "::/64";
            }
            // optionalAttrs (lanResolvers != null) { UseDNS = false; };
            routes = optionals (length ipv4Addrs > 0) [
              (mkRoute (defaultNet.gatewayIp or null) { })
              (mkRoute (defaultNet.gatewayIpV6 or null) {
                Destination = "::/0";
                GatewayOnLink = true;
              })
            ];
            linkConfig = {
              RequiredForOnline = effectiveRequiredForOnline ifCfg;
            }
            // optionalAttrs (ifCfg.mtu != null) {
              MTUBytes = toString ifCfg.mtu;
            };
          };

        mkUnmanagedNetworkConfig =
          ifCfg:
          let
            ipv4Addrs = ifCfg.ipv4 or [ ];
            ipv6Addrs = ifCfg.ipv6 or [ ];
            dhcp = effectiveDhcp ifCfg;
          in
          {
            networkConfig = {
              Address = ipv4Addrs ++ ipv6Addrs;
              LinkLocalAddressing = effectiveLinkLocal ifCfg;
            }
            // optionalAttrs (dhcp != "none") {
              DHCP = dhcp;
            };
            linkConfig = {
              ActivationPolicy = "up";
              RequiredForOnline = effectiveRequiredForOnline ifCfg;
            }
            // optionalAttrs (ifCfg.mtu != null) {
              MTUBytes = toString ifCfg.mtu;
            };
          };

        mkNetworkConfig =
          ifCfg:
          if ifCfg.managed or true then mkManagedNetworkConfig ifCfg else mkUnmanagedNetworkConfig ifCfg;

        # ======================================================================
        # Interface classification
        # ======================================================================

        allInterfaceNames = attrNames netCfg.interfaces;

        # Bridge configuration
        effectiveBridges =
          if netCfg.autobridging && netCfg.bridges == { } then
            listToAttrs (imap0 (idx: ifName: mkNameValue "br${toString idx}" [ ifName ]) allInterfaceNames)
          else
            netCfg.bridges;

        bridgeConfig = map (brName: {
          name = brName;
          interfaces = effectiveBridges.${brName};
          ifCfg =
            if length effectiveBridges.${brName} > 0 then
              (netCfg.interfaces.${builtins.head effectiveBridges.${brName}} or {
                ipv4 = [ ];
                ipv6 = [ ];
                mac = null;
              }
              )
            else
              {
                ipv4 = [ ];
                ipv6 = [ ];
                mac = null;
              };
        }) (attrNames effectiveBridges);

        bridgeNames = map (br: br.name) bridgeConfig;
        bridgedInterfaces = unique (concatMap (br: br.interfaces) bridgeConfig);

        # Bond configuration
        bondConfig = mapAttrsToList (bondName: bondCfg: {
          name = bondName;
          inherit (bondCfg) interfaces mode transmitHashPolicy;
          ifCfg =
            netCfg.interfaces.${bondName} or {
              ipv4 = [ ];
              ipv6 = [ ];
              mac = null;
            };
        }) (netCfg.bonds or { });

        bondNames = map (b: b.name) bondConfig;
        bondedInterfaces = unique (concatMap (b: b.interfaces) bondConfig);

        # Standalone: not bridged, not bonded, not a virtual device name
        standaloneInterfaces = subtractLists (
          bridgedInterfaces ++ bondedInterfaces ++ bridgeNames ++ bondNames
        ) allInterfaceNames;

        allInterfaces = unique (allInterfaceNames ++ bridgedInterfaces ++ bridgeNames ++ bondNames);

        # On a NetworkManager host, a declared Wi-Fi interface stays NetworkManager's in stage 2
        # (it holds the credentials); its networkd network exists only in the initrd, for the
        # Tang unlock (core.boot.wireless-initrd joins Wi-Fi there).
        usesNetworkManager = host.hasAspect den.aspects.core.network.manager;
        initrdOnlyInterfaces = lib.optionals usesNetworkManager (
          builtins.filter (lib.hasPrefix "wl") standaloneInterfaces
        );
        stage2Interfaces = subtractLists initrdOnlyInterfaces standaloneInterfaces;

        # ======================================================================
        # Netdev generation
        # ======================================================================

        bridgeNetdevs = listToAttrs (
          map (
            br:
            mkNameValue br.name {
              # A bridge does NOT inherit a port's MAC -- measured: a bridge
              # keeps the address it was created with across port add/remove.
              # `MACAddress = "none"` therefore means a KERNEL-RANDOM address,
              # fresh on every boot (systemd.netdev(5)), and paired with the
              # MACAddressPolicy=none link below it is the one combination that
              # makes that randomness stick. That flips the host's L2 identity
              # every reboot: the router sees a new device for the same address
              # and every peer holds a stale ARP entry until it ages out.
              # Pin it to the enslaved NIC's MAC so bridging is transparent;
              # with no MAC declared, fall through to networkd's
              # machine-id-derived address, which is at least stable.
              netdevConfig = {
                Name = br.name;
                Kind = "bridge";
              }
              // optionalAttrs (br.ifCfg.mac or null != null) {
                MACAddress = br.ifCfg.mac;
              };
            }
          ) bridgeConfig
        );

        bridgeLinks = listToAttrs (
          map (
            br:
            mkNameValue br.name {
              matchConfig.Name = br.name;
              linkConfig.MACAddressPolicy = "none";
            }
          ) bridgeConfig
        );

        bondNetdevs = listToAttrs (
          map (
            bond:
            mkNameValue bond.name {
              # A declared MAC pins the bond's address; without one networkd derives
              # it from the machine id, which a reinstall regenerates.
              netdevConfig = {
                Name = bond.name;
                Kind = "bond";
              }
              // optionalAttrs (bond.ifCfg.mac or null != null) {
                MACAddress = bond.ifCfg.mac;
              };
              bondConfig = {
                Mode = bond.mode;
              }
              // optionalAttrs (bond.transmitHashPolicy != null) {
                TransmitHashPolicy = bond.transmitHashPolicy;
              };
            }
          ) bondConfig
        );

        # ======================================================================
        # Network generation
        # ======================================================================

        # Physical interfaces enslaved to bridges
        bridgedInterfaceNetworks = listToAttrs (
          concatMap (
            br:
            map (
              ifName:
              mkNameValue ifName {
                enable = true;
                matchConfig.Name =
                  if br.name == "br0" then
                    [
                      ifName
                      "vm-*"
                    ]
                  else
                    ifName;
                networkConfig.Bridge = br.name;
                linkConfig.RequiredForOnline = "enslaved";
              }
            ) br.interfaces
          ) bridgeConfig
        );

        # Physical interfaces enslaved to bonds
        bondSlaveNetworks = listToAttrs (
          concatMap (
            bond:
            map (
              ifName:
              mkNameValue ifName {
                enable = true;
                matchConfig.Name = ifName;
                networkConfig.Bond = bond.name;
                linkConfig.RequiredForOnline = "enslaved";
              }
            ) bond.interfaces
          ) bondConfig
        );

        # Bridge device networks (IP assignment)
        bridgeNetworks = listToAttrs (
          map (
            br:
            mkNameValue br.name (
              {
                enable = true;
                matchConfig.Name = br.name;
              }
              // (mkNetworkConfig br.ifCfg)
            )
          ) bridgeConfig
        );

        # Bond device networks (IP assignment)
        bondDeviceNetworks = listToAttrs (
          map (
            bond:
            mkNameValue bond.name (
              {
                enable = true;
                matchConfig.Name = bond.name;
              }
              // (mkNetworkConfig bond.ifCfg)
            )
          ) bondConfig
        );

        mkStandaloneNetworks =
          names:
          listToAttrs (
            map (
              ifName:
              mkNameValue ifName (
                {
                  enable = true;
                  matchConfig.Name = ifName;
                }
                // (mkNetworkConfig netCfg.interfaces.${ifName})
              )
            ) names
          );

        standaloneInterfaceNetworks = mkStandaloneNetworks stage2Interfaces;
      in
      {
        boot.kernelModules = [
          "tun"
          "bridge"
          "macvtap"
          "bonding"
        ];

        networking = {
          hostName = host.name;
          domain = "${host.environment}.${environment.domain}";
          hostId = builtins.substring 0 8 (builtins.hashString "md5" host.name);

          useNetworkd = true;
          useDHCP = false;

          networkmanager = {
            enable = lib.mkForce (host.hasAspect den.aspects.core.network.manager);
            unmanaged = subtractLists initrdOnlyInterfaces (allInterfaces ++ bridgeNames ++ bondNames);
          };

          dhcpcd.enable = false;

          firewall = {
            enable = true;
            allowPing = true;
            logRefusedConnections = false;
          };
        };

        # resolved's compiled-in fallback (Google among it) applies only when no link
        # has DNS; make it the same list.
        services.resolved.settings.Resolve = lib.mkIf (lanResolvers != null) {
          FallbackDNS = lanResolvers;
          # Tailnet names go to the global scope only, served by the filtering resolvers
          # without the gateway (which knows no tailnet name). Quad-100 answers SERVFAIL for
          # a name it doesn't know (a host not yet joined), and resolved demotes the server
          # that returned it; on the LAN link that demoted the resolvers to the gateway and
          # broke every tailnet name. In the global scope a demotion only rotates resolvers
          # that all serve the zone.
          DNS = tailnetResolvers;
          Domains = "~ts.${environment.domain}";
        };

        systemd.services."systemd-networkd-persistent-storage".enable = false;

        systemd.services.dns-failback = lib.mkIf (lanResolvers != null) failback.service;
        systemd.timers.dns-failback = lib.mkIf (lanResolvers != null) failback.timer;

        boot.initrd.systemd.network.networks = mkStandaloneNetworks initrdOnlyInterfaces;

        systemd.network = {
          enable = true;
          wait-online.enable = false;
          netdevs = bridgeNetdevs // bondNetdevs;
          links = bridgeLinks;
          networks =
            bridgedInterfaceNetworks
            // bondSlaveNetworks
            // standaloneInterfaceNetworks
            // bridgeNetworks
            // bondDeviceNetworks;
        };
      };
  };
}
