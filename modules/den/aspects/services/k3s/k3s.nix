# K3s server aspect — full server-mode k3s with HA (keepalived VRRP),
# Cilium CNI (flannel disabled), OIDC via Kanidm, etcd snapshots,
# and bootstrap services (Cilium -> CoreDNS -> SOPS -> ArgoCD).
#
# Emits k3s-nodes quirk; consumes collected nodes for peer discovery,
# bootstrap ordering, keepalived, and TLS SANs.
#
# Static node plumbing (kernel modules, firewall, tooling) lives in the
# `node` sub-aspect; the bootstrap systemd units live in the `bootstrap`
# sub-aspect (./bootstrap.nix).
{
  den,
  lib,
  config,
  ...
}:
let
  inherit (lib)
    concatStringsSep
    flatten
    head
    mkForce
    mkOption
    types
    ;

  clusters = config.den.clusters or { };
  environments = config.den.environments;
in
{
  den.aspects.services.k3s = {
    includes = [
      den.aspects.services.k3s.containerd
      den.aspects.services.k3s.node
      den.aspects.services.k3s.bootstrap
      den.aspects.services.k3s.node-lifecycle
    ];

    settings = {
      clusterName = mkOption {
        type = types.str;
        default = "axon";
        description = "Name of the den.clusters entry this host belongs to";
      };

      gvisor = lib.mkEnableOption ''
        the gVisor (runsc) containerd runtime handler on this node. Labels the
        node node.kubernetes.io/gvisor=true, which the `gvisor` RuntimeClass
        (kubernetes.hardware.gvisor) schedules onto'';
    };

    # The embedded etcd's metrics, scraped by the ingester. (k3s itself has no
    # unauthenticated metrics port: 10249 is kube-proxy's, which cilium replaces.)
    prometheus-targets =
      { environment, host, ... }:
      {
        hostname = host.name;
        ip = builtins.head host.ipv4;
        inherit environment;
        exporters = [
          {
            job = "etcd";
            port = 2381;
          }
        ];
      };

    # Emit node info for peer discovery
    k3s-nodes =
      { environment, host, ... }:
      {
        hostname = host.name;
        ip = builtins.head host.ipv4;
        ipv6 = builtins.head host.ipv6;
        inherit environment;
        clusterName = host.settings.services.k3s.clusterName;
        # BGP and cilium-bgp settings needed by cilium-bgp-resources
        bgpLocalAsn = host.settings.services.bgp.localAsn or null;
        ciliumBgpLocalAsn = (host.settings.services.bgp.cilium-bgp or { }).localAsn or null;
        # OpenFabric loopback (if on the thunderbolt mesh). Inter-node etcd/k3s
        # traffic to peer mgmt IPs is routed over the fabric and sourced from
        # this loopback, so it must be a TLS SAN or peer-cert checks reject it.
        fabricLoopback =
          let
            lo = (host.settings.services.networking.thunderbolt-mesh-of or { }).loopback or null;
          in
          if lo != null then builtins.head (lib.splitString "/" lo.ipv4) else null;
      };

    nixos =
      {
        k3s-nodes,
        container-registries,
        config,
        pkgs,
        host,
        ...
      }:
      let
        clusterName = host.settings.services.k3s.clusterName;
        cluster = clusters.${clusterName};

        environment = environments.${cluster.environment};

        podNetwork = cluster.networks.kubernetes-pods;
        serviceNetwork = cluster.networks.kubernetes-services;
        vip = cluster.getAssignment "kube-apiserver-vip";

        # Filter collected nodes to same cluster (same-environment scoping
        # guaranteed by collect-k3s-nodes policy)
        clusterNodes = lib.filter (n: n.clusterName == clusterName) k3s-nodes;

        sortedNodes = builtins.sort (a: b: a.hostname < b.hostname) clusterNodes;

        nodeId =
          let
            result = lib.lists.findFirstIndex (node: node.hostname == host.name) null sortedNodes;
          in
          assert lib.assertMsg (result != null) ''
            den: k3s aspect failed to find host "${host.name}" in cluster peers.
            Available: ${concatStringsSep ", " (map (n: n.hostname) sortedNodes)}
          '';
          result;

        # Bootstrap when only one node is declared (initial cluster formation)
        shouldInit = (builtins.length sortedNodes) == 1;

        masterIP =
          if shouldInit then
            vip
          else
            let
              otherNodes = lib.filter (node: node.hostname != host.name) sortedNodes;
            in
            (head otherNodes).ip;

        # TLS SANs: VIP + all peer node IPs + hostnames + tailscale names +
        # fabric loopbacks (etcd peer traffic is sourced from these over the mesh)
        peerTlsSans = flatten (
          map (
            node:
            [
              "--tls-san=${node.ip}"
              "--tls-san=${node.hostname}"
              "--tls-san=${node.hostname}.ts.${environment.domain}"
            ]
            ++ lib.optional (node.fabricLoopback or null != null) "--tls-san=${node.fabricLoopback}"
          ) sortedNodes
        );

        generalFlagList = [
          "--snapshotter=overlayfs"
          # Bare path, NOT unix://…: k3s forwards this value to the kubelet's
          # legacy cadvisor --containerd flag, which dials it verbatim — with
          # a scheme the dial fails ("dial unix unix:///…"), cadvisor falls
          # back to its systemd factory, and per-container + pod-network
          # metrics silently vanish (only pod-level cgroup series remain,
          # so every kps resource dashboard reads empty). The kubelet
          # normalizes the bare path for CRI itself.
          "--container-runtime-endpoint=/run/containerd/containerd.sock"

          "--node-ip=${head host.ipv4},${head host.ipv6}"
          "--node-external-ip=${head host.ipv4},${head host.ipv6}"
          "--node-name=${config.networking.hostName}"
          "--node-label=node.longhorn.io/create-default-disk=true"
          "--node-label=node.kubernetes.io/amd-gpu=true"
        ]
        ++ lib.optional host.settings.services.k3s.gvisor "--node-label=node.kubernetes.io/gvisor=true"
        ++ [
          "--node-label \"k3s-upgrade=false\""
          "--kubelet-arg=register-with-taints=node.cilium.io/agent-not-ready:NoExecute"
        ];

        serverFlagList = [
          "--bind-address=0.0.0.0"
          "--advertise-address=${head host.ipv4}"
          "--cluster-cidr=${podNetwork.cidr},${podNetwork.ipv6_cidr}"
          "--service-cidr=${serviceNetwork.cidr},${serviceNetwork.ipv6_cidr}"
          # Cilium's cluster-pool IPAM allocates pod ranges; Node.spec.podCIDRs is unused.
          # Node IPAM off, so a Node range outside a changed --cluster-cidr cannot crash
          # the controller-manager (range_allocator.go; docs/address-plan.md §8).
          "--kube-controller-manager-arg=--allocate-node-cidrs=false"
          "--kubelet-arg=fail-swap-on=false"
          # CPU and memory kept back from pods for the host and for k3s itself, so a pod at
          # its limit cannot take the cores etcd needs (xmsg-19bb, 2026-12-24).
          "--kubelet-arg=system-reserved=cpu=1,memory=2Gi"
          "--kubelet-arg=kube-reserved=cpu=1,memory=1Gi"

          "--write-kubeconfig-mode \"0644\""
          "--kubelet-arg=--cluster-dns=${cluster.getAssignment "coredns"}"

          # etcd: 12h snapshots, 8GB quota, periodic compaction
          "--etcd-expose-metrics"
          "--etcd-snapshot-schedule-cron='0 */12 * * *'"
          "--etcd-arg=quota-backend-bytes=8589934592"
          "--etcd-arg=max-wals=5"
          "--etcd-arg=auto-compaction-mode=periodic"
          "--etcd-arg=auto-compaction-retention=30m"

          # Disable built-ins replaced by our stack
          "--disable metrics-server"
          "--disable local-storage"
          "--disable traefik"
          "--disable coredns"
          "--disable servicelb"
          "--flannel-backend=none"
          "--disable-network-policy"
          "--disable-kube-proxy"
          "--disable-cloud-controller"
          "--disable-helm-controller"

          # TLS SANs: API domain + FQDN + hostname + node IP + VIP
          "--tls-san=k8s.${environment.domain}"
          "--tls-san=${config.networking.fqdn}"
          "--tls-san=${config.networking.hostName}"
          "--tls-san=${config.networking.hostName}.ts.${environment.domain}"
          "--tls-san=${head host.ipv4}"
          "--tls-san=${vip}"

          # OIDC via Kanidm
          "--kube-apiserver-arg=oidc-issuer-url=https://${environment.getDomainFor "kanidm"}/oauth2/openid/kubernetes"
          "--kube-apiserver-arg=oidc-client-id=kubernetes"
          "--kube-apiserver-arg=oidc-signing-algs=ES256"
          "--kube-apiserver-arg=oidc-username-claim=email"
          "--kube-apiserver-arg=oidc-groups-claim=groups"
        ]
        ++ peerTlsSans;

        serverFlags = concatStringsSep " " (generalFlagList ++ serverFlagList);

        # Container registries discovered via the container-registries quirk.
        # Each contributes a configs.<domain>.auth entry to registries.yaml so
        # k3s/containerd authenticates pulls. The cleartext password cannot live
        # in the nix store, so it is substituted at activation from the shared
        # registry-password age secret (rekeyed identically on the registry
        # host) by the k3s-registries-config oneshot below.
        registries = container-registries;
        haveRegistries = registries != [ ];
      in
      {
        services = {
          # Keepalived VRRP — floats the kube-apiserver VIP across server nodes
          keepalived = {
            enable = true;
            vrrpScripts.check_k3s = {
              script = "${lib.getExe pkgs.netcat} -z 127.0.0.1 6443";
              interval = 2;
              weight = -20;
              fall = 2;
              rise = 2;
            };
            vrrpInstances.k3s = {
              state = if (nodeId == 0) then "MASTER" else "BACKUP";
              interface = "enp2s0";
              virtualRouterId = 51;
              priority = 100 - nodeId;
              virtualIps = [
                # /32: a /<subnet> VIP adds a connected route with src = VIP, so
                # whichever node holds it sources its LAN traffic (10.10.10.0/24)
                # from the VIP instead of its own address.
                { addr = "${vip}/32"; }
              ];
              trackScripts = [ "check_k3s" ];
            };
          };

          k3s = {
            clusterInit = shouldInit;
            enable = true;
            role = "server";
            tokenFile = config.age.secrets.kubernetes-cluster-token.path;
            gracefulNodeShutdown.enable = true;
            extraFlags = mkForce serverFlags;
          }
          // lib.optionalAttrs (!shouldInit) {
            serverAddr = "https://${masterIP}:6443";
          };

          # Required for Longhorn
          openiscsi = {
            enable = true;
            name = "iqn.2016-04.com.open-iscsi:${config.networking.fqdn}";
          };
        };

        # Transparent hugepages only where an app asks (madvise), not always: with
        # `always`, axon-01's memory fragmented until kswapd reclaimed constantly to
        # build 2 MB blocks, evicting k3s's binary and etcd's mmapped db (up to 27k
        # major faults/s; one free order-9 block against axon-03's 29; 2026-12-24).
        boot.kernelParams = [ "transparent_hugepage=madvise" ];

        # Kernel 7.4's CONFIG_DEBUG_INFO_BTF_INLINE publishes a split BTF blob per module
        # as /sys/kernel/btf/<module>.extra. Cilium's vendored cilium/ebpf (v0.22.0) reads
        # each entry as a module and rejects the dotted name ("invalid module name"), so
        # the agent never loads its datapath and no pod on the node gets a network
        # (axon-01, 2026-12-24). Fixed upstream by cilium/ebpf f09cbc104, in no release yet.
        # shortcut: drop this and its assertion once the Cilium we run vendors that fix;
        # the assertion below fails the build when it does.
        boot.kernelPatches = [
          {
            name = "no-btf-inline-for-cilium";
            patch = null;
            structuredExtraConfig.DEBUG_INFO_BTF_INLINE = lib.kernel.no;
          }
        ];
        assertions = [
          {
            assertion =
              !(lib.hasInfix ''".extra"'' (
                builtins.readFile "${pkgs.local.cni-plugin-cilium.src}/vendor/github.com/cilium/ebpf/btf/kernel.go"
              ));
            message = "Cilium now vendors cilium/ebpf's .extra BTF fix: remove the no-btf-inline-for-cilium kernel patch and this assertion from services/k3s/k3s.nix.";
          }
        ];

        systemd = {
          # Under contention the kubelet's kubepods cgroup (cpu.weight 625 on 16 cores) took
          # ~6x system.slice's default 100, so k3s and its etcd got ~12% of the CPU and k3s
          # exited when a pod ran at its limit (axon-01, 2026-12-24 02:41Z and 04:21Z;
          # xmsg-19bb). system.slice now weighs about as much as the pods, and k3s outweighs
          # the other host services inside it.
          slices.system = {
            overrideStrategy = "asDropin";
            sliceConfig.CPUWeight = 600;
          };
          services.k3s.serviceConfig.CPUWeight = 1000;

          tmpfiles.rules = [
            "d /var/lib/longhorn 0750 root root -"
            "L+ /usr/local/bin/iscsiadm - - - - ${pkgs.openiscsi}/bin/iscsiadm"
            # Longhorn's filesystem trim nsenters the host and runs fstrim by name.
            "L+ /usr/local/bin/fstrim - - - - ${pkgs.util-linux}/bin/fstrim"
          ];

          services.multipathd.enable = mkForce false;

          # Render /etc/rancher/k3s/registries.yaml from the shared
          # registry-password age secret before k3s starts. Kept out of the
          # nix store because it embeds a cleartext credential.
          services.k3s-registries-config = lib.mkIf haveRegistries {
            description = "Render k3s registries.yaml with registry credentials";
            before = [ "k3s.service" ];
            requiredBy = [ "k3s.service" ];
            after = [ "run-agenix.d.mount" ];
            unitConfig.ConditionPathExists = config.age.secrets.registry-password.path;
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            script =
              let
                # Build each registry block with explicit indentation so it nests
                # under `configs:`. A Nix indented string (''…'') strips the common
                # leading whitespace, which would drop the `"<domain>":` key to
                # column 0 — a sibling of `configs:` rather than a child — so
                # containerd reads an empty `configs` and pulls fail with
                # "no basic auth credentials". Regular strings preserve the indent.
                configsBlock = concatStringsSep "\n" (
                  map (
                    reg:
                    concatStringsSep "\n" [
                      "  \"${reg.domain}\":"
                      "    auth:"
                      "      username: \"${reg.username}\""
                      "      password: \"$registry_password\""
                    ]
                  ) registries
                );
              in
              ''
                set -euo pipefail
                registry_password="$(cat ${config.age.secrets.registry-password.path})"
                install -d -m 0755 /etc/rancher/k3s
                umask 077
                cat > /etc/rancher/k3s/registries.yaml <<EOF
                configs:
                ${configsBlock}
                EOF
              '';
          };
        };
      };

    # Secrets: cluster token (all nodes) + SOPS age key (always provisioned,
    # but only used by bootstrap services which are guarded by shouldInit)
    age-secrets =
      { host, ... }:
      let
        clusterName = host.settings.services.k3s.clusterName;
        cluster = clusters.${clusterName};
        environment = environments.${cluster.environment};
      in
      {
        age.secrets.kubernetes-cluster-token = {
          rekeyFile = cluster.secretPath + "/cluster-token.age";
          generator.script = "passphrase";
        };

        age.secrets.kubernetes-sops-age-key = {
          rekeyFile = cluster.secretPath + "/cluster-sops-age-key.age";
          path = "/var/lib/sops/age/key.txt";
        };

        # Shared-rekeyFile registry credential: identical rekeyFile + generator
        # to the registry host's registry-password, so agenix-rekey produces the
        # same cleartext on every node. Consumed by k3s-registries-config to
        # build registries.yaml.
        age.secrets.registry-password = {
          rekeyFile = environment.secretPath + "/registry/registry-password.age";
          generator.script = "rfc3986-secret";
        };
      };

    # Persist k3s and kubeconfig state across reboots
    persist = {
      directories = [
        "/var/lib/rancher"
        "/var/lib/kubelet"
        "/etc/rancher"
      ];
    };
  };
}
