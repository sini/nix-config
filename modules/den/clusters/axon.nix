# Axon k3s cluster — 3-node production cluster with dual-stack networking.
#
# Network topology:
#   control-plane   — management VLAN, carries kube-apiserver VIP
#   kubernetes-pods — CNI pod overlay (Cilium, dual-stack)
#   kubernetes-services — ClusterIP range (dual-stack), CoreDNS lives here
#   kubernetes-loadbalancers — external LB pool advertised via BGP
#   kubernetes-lan-loadbalancers — LB addresses on the prod LAN, announced by Cilium L2
{ den, lib, ... }:
let
  plan = import ../schema/_address-plan.nix { inherit lib; };
  # The cluster's IPv6: prod's cluster slice (P = 2) of the site ULA,
  # fd3d:f136:2e4e:2::/64 (docs/address-plan.md §2.1).
  ula = plan.clusterUla den.environments.prod.ipv6Nibble;
in
{
  den.clusters.axon = {
    environment = "prod";
    role = "k3s";
    kubeVersion = "1.36.1";
    secretPath = ./. + "/../../../.secrets/clusters/axon";

    # Coder bootstrap complete: the first admin was created via the wizard and
    # promoted to owner, so lock the login page to kanidm OIDC only
    # (bootstrap=false → CODER_DISABLE_PASSWORD_AUTH=true; owners keep a password
    # backdoor per Coder's anti-lockout). Set back to true to re-run first-user
    # setup. See modules/den/aspects/kubernetes/services/dev/coder/settings.nix.
    settings.kubernetes.services.dev.coder.coder.bootstrap = false;

    # xmsg cluster CA issuer for pod certificates (federation plan §6.7).
    settings.kubernetes.services.security.cert-manager.xmsg-ca.enable = true;

    # genie-guard as an xmsg leaf pod of sini's xmsg on bitstream, beside the
    # bitstream guard; see services/ai/genie-guard.nix.
    settings.kubernetes.services.ai.genie-guard = {
      enable = true;
      hub = "bitstream";
      # Also a leaf of sini's xmsg on cortex, for development and testing.
      devHubs = [ "cortex" ];
    };

    # xmsg-mcp-gateway with its xmsg leaf (hub: sini's xmsg on cortex); see
    # services/ai/xmsg-gateway.nix. The tunnel sidecar stays off until cutover.
    # Mission Control as this cluster's pod, replacing cortex's collector
    # (kubernetes/services/ai/mission-control.nix). Started fresh (owner, 2026-12-10): no
    # state import from cortex.
    settings.kubernetes.services.ai.mission-control.collector = {
      enable = true;
      remoteExecutors = [ "cortex" ];
      # Browser send from the pod (xmsg-design specs/xmsg/xmsg-mc-send-from-pod.md): the
      # embedded leaf mission-control.collector on cortex, relayed to the gateway's nodes.
      sendLeaf = {
        enable = true;
        hub = "cortex";
        # Every enrolled owner node (owner, 2026-12-13 "Enable send globally"): direct where the
        # pod reaches the node, through cortex's relays where it does not.
        extraHubs = [
          "bitstream"
          "uplink-dev"
        ];
        relayed = [
          "sini.patch"
          "sini.blade"
          "sini.eevee"
        ];
      };
      # json's kanidm person UUID, as for xmsg-gateway's subject below.
      ownerSubject = "b01ebf55-9b81-4d78-a308-8c2b9e5b46c0";
    };

    settings.kubernetes.services.ai.xmsg-gateway = {
      enable = true;
      hub = "cortex";
      # Also a leaf of sini's xmsg on bitstream, so the gateway reaches genie@sini.bitstream.
      extraHubs = [
        "bitstream"
        "uplink-dev"
      ];
      # Artemis reaches patch's and blade's sessions through cortex (owner-approved
      # 2026-11-21 and 2026-11-24); neither is a gateway peer, and each grants cortex
      # `relayed` (hosts/patch.nix, hosts/blade.nix).
      relayed = [
        "sini.patch"
        "sini.blade"
        # eevee joined the federation 2026-12-27 (owner "Federate eevee", mirroring blade);
        # its relayedBy cortex admits every relay via cortex, this one included.
        "sini.eevee"
      ];
      # kanidm's host: the gateway's resource origin and its introspection address.
      kanidmHost = "axon-01";
      # The OpenAI Secure MCP Tunnel the ChatGPT connector reaches the gateway through (owner
      # approved 2026-11-10). One tunnel id serves one client: the cortex spike is stopped.
      tunnel = {
        enable = true;
        id = "tunnel_6af201ecbe0c8191b130364319b328a2";
      };
      # json's kanidm person UUID, the owner's SSO login (`kanidm person get json`, read
      # anonymously 2026-11-10), which kanidm issues as the OIDC `sub`. Acceptance step 1
      # checks it against the first real token's introspection before the grant is enabled.
      subject = "b01ebf55-9b81-4d78-a308-8c2b9e5b46c0";
      # The new connector for the gateway's own authorization server, created by the
      # owner 2026-11-18 (cutover §2.10 step 2); its exact per-connector redirect.
      authorizationServer.redirectUris = [ "https://chatgpt.com/connector/oauth/44LD9UTXVNyp" ];
      # Events on the local grant (cutover §2.10 step 6), after cutover-events committed
      # its chatgpt -> chatgpt-as marker.
      authorizationServer.eventsOnLocalGrant = true;
    };

    # Pin Cilium's datapath devices to the physical NICs: enp2s0 (WAN
    # ingress/egress + masquerade) and the thunderbolt-fabric NICs
    # enp199s0f5/f6 (inter-node geneve, routed by OpenFabric). The `enp+`
    # wildcard excludes tailscale0, which Cilium's auto-detection otherwise
    # pulls into its masquerade/device-watch set — the admin tailnet does not
    # carry cluster data-plane traffic. See
    # modules/den/aspects/kubernetes/services/network/cilium/settings.nix.
    settings.kubernetes.services.network.cilium.devices = "enp+";
    # headscale serves from the cluster (network/headscale.nix); its volume holds
    # uplink's state, copied at the cutover (2026-11-18).
    settings.kubernetes.services.network.headscale.live = true;
    # attic serves from the cluster (dev/attic.nix); uplink's atticd is gone.
    settings.kubernetes.services.dev.attic.live = true;
    # The registry serves from the cluster (dev/registry.nix); uplink's is gone.
    settings.kubernetes.services.dev.registry.live = true;
    # Jellyfin from the cluster, with uplink's data (docs/jellyfin-to-k8s.md §4, 2026-11-21).
    settings.kubernetes.services.media.jellyfin = {
      serving = true;
      live = true;
    };
    # The Syncthing hub runs here (network/syncthing-hub.nix); uplink's is retired.
    settings.kubernetes.services.network.syncthing-hub.live = true;
    # uplink's static sites from Garage buckets (web/static-sites.nix), and its
    # retired homepage's name redirected to the cluster's dash.
    settings.kubernetes.services.web.static-sites = {
      den.live = true;
      gen-status.live = true;
      homepageRedirect = true;
    };

    # RomM initial full-library scan: the ~100k-ROM first pass far exceeds RomM's
    # 4h default scan window, so give the scan job a 14-day timeout and raise the
    # per-ROM scan concurrency (SCAN_WORKERS — an asyncio semaphore over
    # metadata-provider I/O) well above the serial default. Replicas stay at 1:
    # they do not speed a single scan. See
    # modules/den/aspects/kubernetes/services/media/romm-settings.nix.
    settings.kubernetes.services.media.romm.scanTimeout = 14 * 24 * 60 * 60; # 14 days
    settings.kubernetes.services.media.romm.scanWorkers = 10;

    # Postfix relay to Proton: all mail leaves as infra@json64.dev, the address
    # the SMTP submission token belongs to. smtp.json64.dev resolves to the
    # smtp-relay-internal LB address below (domains/domains.nix). See
    # modules/den/aspects/kubernetes/services/communication/smtp-relay.nix.
    settings.kubernetes.services.communication.smtp-relay = {
      domain = "json64.dev";
      hostname = "smtp.json64.dev";
      issuer = "json64-dev";
      upstream = {
        host = "smtp.protonmail.ch";
        username = "infra@json64.dev";
        passwordSecret = "smtp-infra-at-json64-dev.age";
      };
    };

    networks = {
      control-plane = {
        cidr = "10.10.10.0/24";
        description = "Cluster control plane (VIP on management network)";
        assignments = {
          kube-apiserver-vip = "10.10.10.100";
        };
      };

      kubernetes-pods = {
        cidr = "172.20.0.0/16";
        ipv6_cidr = "${ula}:1::/96";
        description = "Kubernetes pod network";
      };

      kubernetes-services = {
        cidr = "172.21.0.0/16";
        ipv6_cidr = "${ula}:8001::/112";
        description = "Kubernetes service network";
        assignments = {
          coredns = "172.21.0.10";
        };
      };

      kubernetes-loadbalancers = {
        cidr = "10.11.0.0/16";
        description = "LoadBalancer service IP range";
        assignments = {
          cilium-ingress-controller = "10.11.0.2";
          default-gateway = "10.11.0.1";
          # Internal-only LB for Shoko's API, reached by Jellyfin/Shokofin on the
          # uplink host (off-cluster) so it bypasses the OIDC-gated public route.
          # BGP-advertised to uplink, NOT internet-routable. See media/shoko.nix.
          shoko-internal = "10.11.0.10";

          # ai stack, .20-.29 — private-network reach for the memory bank and the
          # inference endpoints, so LAN hosts and workstations can use them
          # without a public HTTPRoute. BGP-advertised, NOT internet-routable.
          # The llama-cpp names are derived from the instance keys in
          # kubernetes.services.ai.llama-cpp.instances: adding an instance
          # without adding its address here fails at eval, by design.
          hindsight-internal = "10.11.0.20";
          # .21 held llama-cpp-qwen-internal until the qwen instance was
          # dropped (see llama-cpp-settings.nix for why, and for the entry to
          # restore). Left reserved rather than reused so bringing it back is
          # additive.
          llama-cpp-gpt-oss-internal = "10.11.0.22";
          # The fleet's SearXNG API (ai/searxng.nix), for hosts and agents.
          searxng-internal = "10.11.0.24";
          # .23 held hindsight-cp-internal until the control plane moved behind the
          # gateway's admin-only OIDC (it holds the admin token, so no LAN path).
          # Left reserved rather than reused.

          # Postfix relay to Proton (communication/smtp-relay.nix), published
          # as smtp.json64.dev. BGP-advertised, NOT internet-routable.
          smtp-relay-internal = "10.11.0.30";

          # Host metrics/log push into Prometheus + Loki
          # (monitoring/ingest.nix), published as ingest.json64.dev.
          monitoring-ingest = "10.11.0.31";

          # headscale's embedded DERP STUN (network/headscale.nix), UDP 3478,
          # port-forwarded from the WAN. BGP-advertised.
          headscale-stun = "10.11.0.32";

          # The Syncthing hub (network/syncthing-hub.nix), TCP 22000. BGP-advertised,
          # NOT internet-routable: the hub is LAN-only.
          syncthing-hub = "10.11.0.33";

          # CoreDNS for the resolver instances off-cluster
          # (network/coredns/coredns.nix, docs/dns-resolver.md).
          # BGP-advertised, NOT internet-routable.
          coredns-internal = "10.11.0.53";

          # The environment's filtering resolver, Blocky's replicas
          # (network/blocky.nix, docs/dns-resolver.md §2.7). BGP-advertised,
          # NOT internet-routable.
          blocky = "10.11.0.54";
        };
      };

      # LoadBalancer addresses on the prod LAN itself, announced by Cilium L2
      # (ARP) from a node's enp2s0, so prod-LAN clients reach them on-link
      # without uplink's BGP route (docs/dns-resolver.md §2.7). Inside prod's
      # static block (networks.default.staticCidr, 10.10.0.0/24), so outside
      # Default's DHCP range, and clear of every host static and the gateway;
      # kubernetes-lan-check.nix holds both. NOT BGP-advertised.
      kubernetes-lan-loadbalancers = {
        cidr = "10.10.0.48/28";
        description = "LoadBalancer addresses on the prod LAN, announced by Cilium L2";
        assignments = {
          # Blocky's DNS ports for LAN clients (network/blocky.nix); its API stays on `blocky`.
          blocky-lan = "10.10.0.53";
        };
      };
    };

    # Reserved (NOT networks entries — nothing should iterate these as cluster
    # networks): thunderbolt fabric loopbacks, assigned per-host in
    # hosts/axon-0N.nix (services.networking.thunderbolt-mesh-of.loopback):
    #   172.16.255.0/24      ipv4 fabric loopbacks (axon-0N = .N/32)
    #   <ula>:ff::/80        ipv6 fabric loopbacks (axon-0N = <ula>:ff::N/128)

    # The NAS exports below must allow non-privileged ports (Synology: "Allow
    # connections from non-privileged ports"; security sys, squash root to
    # admin). Cilium masquerade rewrites the client's <1024 source port, so a
    # default "secure" export refuses pod-netns mounts with EPERM.
    nfsVolumes.vault-nfs = {
      server = "10.10.10.10";
      share = "/volume2/data";
    };

    # Off-cluster backup target for the Longhorn backupstore (NOT a
    # StorageClass — csi-driver-nfs filters type="backup" out). Consumed by
    # the longhorn aspect's BackupTarget.
    nfsVolumes.longhorn-backups = {
      server = "10.10.10.10";
      share = "/volume2/longhorn-backups";
      type = "backup";
    };
  };

  # Cluster aspect — k8s services included at cluster scope
  den.aspects.axon = {
    includes = with den.aspects.kubernetes; [
      hardware.amd-gpu-device-plugin
      hardware.gvisor
      bootstrap
      services.network.cilium
      services.network.cilium.cilium-bgp-resources
      services.network.coredns
      services.security.cert-manager
      # xmsg cluster CA issuer; renders nothing until its settings.enable.
      services.security.cert-manager.xmsg-ca
      services.security.sops-secrets-operator
      services.argocd
      services.network.gateway.envoy-gateway
      services.network.gateway.host-upstreams
      # gateway-api aspect NOT included: envoy-gateway's gateway-crds-helm is
      # the sole Gateway API CRD owner (experimental channel, matches live
      # cluster); a second standard-channel copy duplicated every shared kind
      # and blocked the bootstrap sync. Its cilium GatewayClass was unused
      # (default-gateway is class envoy).
      services.storage.longhorn
      services.storage.csi-driver-nfs
      services.storage.volume-snapshots
      services.storage.cloudnative-pg
      services.monitoring.prometheus
      services.monitoring.metrics-server
      services.monitoring.loki
      services.monitoring.alloy
      services.monitoring.monitoring-pg
      services.monitoring.grafana
      services.monitoring.ingest
      services.network.cilium.hubble-ui
      # The resolver's admin panel at dns.<domain> (docs/dns-resolver.md §2.6).
      services.network.blocky-ui
      # The resolver's replicas behind the blocky LB (docs/dns-resolver.md §2.7).
      services.network.blocky
      # The tailnet control plane (network/headscale.nix).
      services.network.headscale
      services.media.base
      services.media.media-pg
      services.media.api-keys
      services.media.prowlarr
      services.media.flaresolverr
      services.media.sonarr
      services.media.radarr
      services.media.lidarr
      services.media.whisparr
      services.media.bazarr
      services.media.seerr
      services.media.sabnzbd
      # TODO: allocate against LLM GPU resources (see hardware.amd-gpu-device-plugin) and enable
      #services.media.tdarr
      services.media.qbittorrent
      services.media.unpackerr
      services.media.profilarr
      services.media.cleanuparr
      services.media.shoko
      # Jellyfin (media/jellyfin.nix), staged at jellyfin-next until the migration.
      services.media.jellyfin
      services.media.arr-jellyfin
      services.media.network-policy
      services.media.glance
      services.media.dash
      services.media.romm
      services.media.komga
      # immich on immich.json64.dev (own namespace and VectorChord postgres).
      services.media.immich-pg
      services.media.immich

      # communication — Matrix homeserver (server_name json64.dev, served at
      # matrix.json64.dev; kanidm native OIDC). See communication/matrix/synapse.nix.
      services.communication.matrix.matrix-pg
      services.communication.matrix.synapse
      services.communication.matrix.mas
      services.communication.matrix.matrix-admin
      services.communication.matrix.element-web
      services.communication.matrix.tuwunel

      # communication — Postfix relay to Proton for LAN and in-cluster senders.
      services.communication.smtp-relay

      # ai — Hindsight agent memory bank. Cluster-internal in this wave: no
      # route, no service domain (see hindsight.nix on why exposure is separate).
      services.ai.hindsight-pg
      services.ai.hindsight

      # ai — genie-eval: the namespace genie-agent's untrusted eval Jobs run in
      # (launcher RBAC, per-container bounds, fetch-only egress).
      services.ai.genie-eval

      # ai — model-egress: only allow-listed service accounts reach the model
      # ports on cortex-cuda (ninfer, hyperqwen).
      services.ai.model-egress

      # ai — genie-guard as an xmsg leaf pod of sini's xmsg on bitstream.
      services.ai.genie-guard

      # ai — xmsg-mcp-gateway: the owner's ChatGPT MCP endpoint, an xmsg leaf of cortex.
      services.ai.xmsg-gateway
      # mc.json64.dev, routed to the cortex fleet observer (internal DNS only).
      services.ai.mission-control

      # ai — genie-experts: the experts' Claude token pool (sops store only, for now).
      services.ai.genie-experts

      # ai — searxng: the metasearch backend for genie tier 1's web_search.
      services.ai.searxng

      # ai — llama.cpp on the node APUs (Radeon 780M, Vulkan). Cluster-internal;
      # requires hardware.amd-gpu-device-plugin above for the amd.com/gpu resource.
      services.ai.llama-cpp

      # documents — paperless-ngx on paperless.json64.dev (kanidm native OIDC).
      services.documents.paperless-pg
      services.documents.paperless

      # dev — Coder workspace platform (SP1 control plane)
      # The fleet's binary cache (dev/attic.nix); uplink serves it until `live`.
      services.dev.attic
      # The container registry (dev/registry.nix).
      services.dev.registry
      services.dev.coder.coder-pg
      services.dev.coder.coder

      # storage — Garage S3 (operator-managed, 3-node; public S3 + OIDC UI)
      services.security.reflector
      services.storage.garage.secrets
      services.storage.garage.garage-operator
      services.storage.garage.garage-cluster
      services.storage.garage.network-policy
      services.storage.garage.routes
      services.storage.garage.garage-ui
      services.storage.garage.sites
      # The Syncthing hub (network/syncthing-hub.nix).
      services.network.syncthing-hub
      # uplink's static sites in Garage buckets (web/static-sites.nix).
      services.web.static-sites
    ];
  };
}
