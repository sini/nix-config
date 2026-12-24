# GarageCluster — 3-node, RF=3, auto-layout, ClusterIP. The operator connects the
# peers itself; Garage's own Kubernetes discovery is off (it needs RBAC the
# operator does not grant, and v2.3.0 panicked at start with it on).
# The operator (garage-operator.nix) reconciles this single CR into the storage
# StatefulSet, Services, garage.toml, and PodDisruptionBudget.
#
# Field paths follow the storage version of the GarageCluster CRD (v1beta2 — the
# only `storage: true` version after T4 stripped the conversion webhooks). The
# nixidy typed accessor (`resources.garageClusters`, from the T4 crds bridge)
# derives the apiVersion from the registered CRD, so this file writes only the
# spec.
{
  den.aspects.kubernetes.services.storage.garage.garage-cluster = {
    k8s-manifests =
      { cluster, ... }:
      let
        inherit (cluster.settings.kubernetes.services.storage.garage.garage) storageBackend;
        # spec §5.3: Garage RF=3 owns redundancy, so never the 2-replica default
        # class (would be 6 copies under RF3).
        #   longhorn   -> data+meta longhorn-single
        #   hybrid     -> data longhorn-single, meta local-path
        #   local-path -> data+meta local-path
        dataClass = if storageBackend == "local-path" then "local-path" else "longhorn-single";
        metaClass = if storageBackend == "longhorn" then "longhorn-single" else "local-path";
      in
      {
        # Anchor the shared app namespace here (every garage aspect merges into
        # applications.garage — secrets.nix adds resources.secrets; this file adds
        # the cluster CR + Services. Identical-string namespace is conflict-free).
        applications.garage.namespace = "garage";
        applications.garage.resources = {
          garageClusters.garage.spec = {
            zone = "axon";
            storage = {
              replicas = 3;
              # One storage node per Kubernetes node. RF=3 only survives a node outage when
              # the three copies sit on three machines, and longhorn-single's best-effort
              # data locality moves each volume to wherever its pod runs: without this, all
              # three pods and all six volumes ended up on axon-01, and its reboot took
              # every copy offline (2026-12-24).
              affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
                {
                  labelSelector.matchLabels = {
                    "garage.rajsingh.info/cluster" = "garage";
                    "garage.rajsingh.info/tier" = "storage";
                  };
                  topologyKey = "kubernetes.io/hostname";
                }
              ];
              data = {
                # attic's chunks live here too (dev/attic.nix). A managed volume only
                # grows (the operator's admission webhook refuses a smaller size).
                size = "150Gi";
                storageClassName = dataClass;
              };
              metadata = {
                size = "5Gi";
                storageClassName = metaClass;
              };
            };
            database.engine = "lmdb"; # CRD enum: lmdb (default) | sqlite | fjall.
            replication.factor = 3;
            layoutManagement = {
              autoApply = true;
              # minNodesHealthy was a no-op and garage-operator 0.10.0 removed it.
            };
            layoutPolicy = "Auto";
            network = {
              rpcBindPort = 3901;
              service.type = "ClusterIP";
              # rpc-secret / admin-token from secrets.nix (T3): 32-byte hex.
              rpcSecretRef = {
                name = "garage-rpc-secret";
                key = "rpc-secret";
              };
            };
            admin = {
              bindPort = 3903;
              adminTokenSecretRef = {
                name = "garage-admin-token";
                key = "admin-token";
              };
            };
            s3Api = {
              bindPort = 3900;
              region = "garage";
              # Leading dot enables vhost-style (bucket.<rootDomain>) Host matching.
              rootDomain = ".s3.json64.dev";
            };
            # Website endpoint (:3902) for static-site buckets (sites.nix). Garage
            # picks the bucket from the Host header; full-domain bucket aliases
            # never end in rootDomain, so it only matters for <bucket>.web.json64.dev.
            webApi = {
              enabled = true;
              bindPort = 3902;
              rootDomain = ".web.json64.dev";
            };
          };

          # NB: the operator creates and OWNS the cluster Services from the
          # GarageCluster spec above — `garage` (s3 :3900 / admin :3903 / web :3902)
          # and `garage-headless` (rpc :3901). Do NOT hand-declare them here: a
          # duplicate `garage` Service collides with the operator's (two managers
          # fighting the same object) and leaves the ArgoCD app permanently
          # OutOfSync. Consumers reference the operator's `garage` Service by name
          # (routes -> garage:3900, garage-ui -> garage:3903).
        };
      };
  };
}
