# Mission Control, mc.json64.dev, served by the cluster gateway.
#
# Until settings.collector.enable, the name routes to the fleet-observer collector on its
# host (services/ai/mission-control.nix, a gateway-upstreams "https" record).
#
# With settings.collector.enable, Mission Control is a fleet service here, replacing that
# host (owner, 2026-12-07; xmsg-design specs/xmsg/xmsg-mc-fleet-service.md): the xmsg
# chart's collector mode (docs operations/mission-control-kubernetes.mdx), one replica on a
# longhorn volume, serving the same name with the same kanidm client, so browser sessions
# carry over with the authority store. It is still `sini.collector` to the fleet
# (xmsg-fleet.nix), but its identity is this pod's cluster-CA SPIFFE ID, issued and renewed
# here, never a host's key. Nodes in settings.collector.remoteExecutors are driven over
# federation (remote list, launch, stop, approve, live view, pane).
#
# Cut-over: stop the host's collector and export its stores, enable this together with
# settings.collector.stateImport, import, then turn stateImport off for the first start
# (docs/proposals/mission-control-k8s-cutover.md).
{
  den,
  lib,
  inputs,
  config,
  ...
}:
let
  topConfig = config;
  # The fleet node <owner>.collector: a cluster-CA identity ns/<ns>/sa/<sa> derives the
  # node name <sa>.<ns> (lib.fleet F2), so the namespace is `collector`, the SA the owner.
  namespace = "collector";
  name = "mission-control";
  port = 9428;
  issuer = "xmsg-cluster-ca";
  keys = "/etc/xmsg-collector";
  # The chart's in-pod copies (charts/xmsg collector.yaml `prepare`): <keys>/<secret>/<key>.
  secretPath = secret: key: "${keys}/${secret}/${key}";
  owner = "sini";
  # charts/xmsg values.yaml securityContext.runAsUser/runAsGroup/fsGroup.
  stateUid = 10001;
  # The chart's volumeClaimTemplate `state`; the StatefulSet names its claim
  # <template>-<statefulset>-<ordinal>.
  stateClaim = "state-${name}-0";
  stateSize = "2Gi";
  stateClass = "longhorn";
in
{
  # Source-only pin of the chart (xmsg #492, collector mode), apart from the xmsg input the
  # hosts run and the image pin the pod runs, so neither moves the release's manifests.
  flake-file.inputs.xmsg-collector-chart = {
    url = "github:sini/xmsg/eac913600f32318b7f02b7b27b935dc9225c84c7";
    flake = false;
  };

  den.aspects.kubernetes.services.ai.mission-control = {
    served-domains = { cluster, ... }: cluster.servedDomains [ "mc" ];

    settings.collector = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Run Mission Control (the sini.collector observe-collector) as this cluster's pod instead of on a host. Needs images/sini/xmsg at a release that serves the chart's collector mode (observe-collector with unauthenticated /healthz), and the host's state copied in first (see the header).";
      };
      remoteExecutors = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "cortex" ];
        description = "Hosts whose executor Mission Control drives over federation. Each host's owner node must be a direct source.";
      };
      ownerSubject = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.strMatching "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
        );
        default = null;
        description = ''
          The owner's kanidm person UUID (`sub`): the only subject the collector admits, and
          the actor its remote executor calls name (`remote:sini.collector/<iss>#<sub>`).
          While null the release is withheld with a warning.
        '';
      };
      networks = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "lan" ];
        description = "The networks (keys of the nodes' `addresses`) the pod reaches, in preference order: lib.fleet's derived observation routing for sini.collector, relaying through a hub where a source shares none. The pod has no tailnet.";
      };
      sendLeaf = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Browser send from the pod through the collector's embedded xmsg leaf (`send.leaf`), the fleet leaf `mission-control.collector`. Needs an image with the embedded leaf (xmsg 1dceb8ce or later).";
        };
        hub = lib.mkOption {
          type = lib.types.str;
          default = "cortex";
          description = "The host whose owner node is the leaf's hub.";
        };
        extraHubs = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Further hosts whose owner node the leaf sends to directly (each grants the leaf send and reply).";
        };
        relayed = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Nodes (`<user>.<host>`) the leaf reaches through its hub; the same set as the hub's other relays (the xmsg gateway's).";
        };
      };
      observePollMs = lib.mkOption {
        type = lib.types.ints.positive;
        default = 2000;
        description = "observe_poll_ms: how often each source is read.";
      };
      restartImage = lib.mkOption {
        type = lib.types.strMatching ".*@sha256:[a-f0-9]{64}";
        default = "registry.k8s.io/kubectl:v1.36.7@sha256:3f2cf571aa96e47b5df0c4770aef92322e9c6542ca8c3c412a5cb6c108a24ecc";
        description = "The weekly restart CronJob's kubectl image, pinned by digest (the collector reads certificates only at start).";
      };
      stateImport = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Hold the StatefulSet at 0 replicas and run the one-shot state import Job, which
          waits for an operator to `kubectl cp` the host collector's stopped stores
          (authority.sqlite, collector.sqlite, SHA256SUMS, then READY) into its staging
          volume, checks them, and copies them into the state volume. Turn it off again to
          start the pod on the imported state. Runbook:
          docs/proposals/mission-control-k8s-cutover.md.
        '';
      };
    };

    # The same values the host collector uses (services/ai/mission-control.nix), so one
    # secret backs both sides through the cut-over.
    age-secrets =
      { environment, ... }:
      {
        age.secrets = {
          mission-control-k8s-oidc-client-secret = {
            rekeyFile = environment.secretPath + "/oidc/mission-control-oidc-client-secret.age";
            generator = {
              tags = [ "oidc" ];
              script = "rfc3986-secret";
            };
            sopsOutput = {
              file = "mission-control";
              key = "oidc-client-secret";
            };
          };
          mission-control-k8s-allowlist = {
            rekeyFile = environment.secretPath + "/mission-control/allowlist.age";
            sopsOutput = {
              file = "mission-control";
              key = "allowlist";
            };
          };
          # The pod's own key, not the host's: the host key is 32 raw bytes, which a
          # SopsSecret's stringData cannot carry. 32 characters of [A-Za-z0-9_-], no newline,
          # are 32 bytes that survive it (192 bits). The pod started fresh, so no stored
          # refresh token depends on the host key.
          mission-control-k8s-upstream-token-key = {
            rekeyFile = environment.secretPath + "/mission-control/k8s-upstream-token-key.age";
            generator.script =
              { pkgs, ... }:
              ''
                ${pkgs.openssl}/bin/openssl rand -base64 48 | tr -d '\n=' | tr '+/' '-_' | head -c 32
              '';
            sopsOutput = {
              file = "mission-control";
              key = "upstream-token-key";
            };
          };
        };
      };

    k8s-manifests =
      {
        config,
        cluster,
        images,
        ...
      }:
      let
        cfg = cluster.settings.kubernetes.services.ai.mission-control.collector;
        env = den.environments.${cluster.environment};
        domain = cluster.domainFor "mc";
        kanidm = env.getDomainFor "kanidm";
        inherit (topConfig.xmsg) fleet;
        image = images."sini/xmsg-collector";
        ownerIss = "https://${kanidm}/oauth2/openid/mission-control";

        # Every source is read through this pod's copies; sources' own CA is the fleet root.
        # Every source also asks for session labels (the collector grant has observeLabels;
        # collectorSourcesFor leaves the flag unset).
        rootCa = secretPath "${name}-ca" "root.crt";
        leafSelf = "mission-control.collector";
        leafPeers = inputs.xmsg.lib.fleet.peersRenderedFor {
          inherit fleet;
          self = leafSelf;
        };
        leafRev = inputs.xmsg.lib.fleet.reverseObserveFor {
          inherit fleet;
          self = leafSelf;
        };
        leafPeersFile =
          let
            file =
              if leafRev == null then
                leafPeers
              else
                {
                  peers = leafPeers;
                  reverse_observe = leafRev;
                };
            final = inputs.xmsg.lib.fleet.checkFinal {
              value = fleet;
              self = leafSelf;
              inherit file;
              hostOwned = [ ];
            };
          in
          assert lib.assertMsg (
            final == [ ]
          ) "mission-control: send leaf checkFinal failed: ${builtins.toJSON final}";
          file;
        sources =
          map
            (
              s:
              (
                if s ? relay then
                  s
                  // {
                    relay = s.relay // {
                      ca = rootCa;
                    };
                  }
                else
                  s // { ca = rootCa; }
              )
              // {
                labels = true;
              }
            )
            (
              inputs.xmsg.lib.fleet.collectorSourcesFor {
                inherit fleet;
                self = "${owner}.collector";
              }
            );
        directSources = lib.filter (s: s ? address) sources;
        hostPort =
          address:
          let
            m = builtins.match "(.*):([0-9]+)" address;
          in
          {
            ip = builtins.elemAt m 0;
            port = lib.toInt (builtins.elemAt m 1);
          };

        remoteExecutors = map (
          h:
          let
            node = "${den.hosts.x86_64-linux.${h}.system-owner}.${h}";
          in
          assert lib.assertMsg (lib.any (s: s.node == node)
            directSources
          ) "mission-control: remote executor ${node} is not a direct source of ${owner}.collector";
          {
            inherit node;
            observe = true;
            poll_ms = 5000;
            actor = {
              iss = ownerIss;
              sub = cfg.ownerSubject;
            };
            commands = [
              "dispatch"
              "stop"
              "decide"
            ];
            live_view = true;
            pane = true;
          }
        ) cfg.remoteExecutors;

        collectorJson = builtins.toJSON {
          client_cert = secretPath "tls" "tls.crt";
          client_key = secretPath "tls" "tls.key";
          # No `auth`: with mission_control set the collector builds no introspection
          # verifier, so the block would parse and go unused.
          inherit sources;
          observe_poll_ms = cfg.observePollMs;
          retention_after_inactive_secs = 90 * 24 * 3600;
          web_tls = {
            cert = secretPath "${name}-web-tls" "tls.crt";
            key = secretPath "${name}-web-tls" "tls.key";
          };
          mission_control = {
            public_origin = "https://${domain}";
            issuer = ownerIss;
            client_id = "mission-control";
            client_secret_file = secretPath "${name}-secrets" "oidc-client-secret";
            redirect_uri = "https://${domain}/login/callback";
            allowlist_file = secretPath "${name}-secrets" "allowlist";
            native_client_id = "xmsg-tui";
            request_offline_access = true;
            upstream_token_key_file = secretPath "${name}-secrets" "upstream-token-key";
            remote_executors = remoteExecutors;
            # Artemis's review accounts, one per preset, as on the host collector before the
            # cut-over (owner, 2026-12-07: "trust and grant artemis direct access while we
            # develop"); each is redeemed through an owner-minted invite (match.reviewer). The
            # owner preset is full parity; the others are fleet-scoped. Removing a grant
            # revokes the matching sessions at the next start.
            grants =
              map
                (
                  preset:
                  {
                    name = "artemis-mc-${preset}";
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
            # The /next/ preview UI (owner, 2026-12-11: on, and kept on across deploys).
            preview_next = true;
          }
          # Browser send through the embedded leaf: its identity and peers ride
          # collector.secrets; its mailbox stays on the volume, its locks under /run.
          // lib.optionalAttrs cfg.sendLeaf.enable {
            send.leaf = {
              cert = secretPath "${name}-leaf" "tls.crt";
              key = secretPath "${name}-leaf" "tls.key";
              peers_file = secretPath "${name}-peers" "peers.json";
              state_dir = "/var/lib/xmsg/collector/leaf";
              runtime_dir = "/run/xmsg-leaf";
            };
          };
        };

        tcp = p: {
          ports = [
            {
              port = toString p;
              protocol = "TCP";
            }
          ];
        };
      in
      lib.optionalAttrs
        (
          cfg.enable
          &&
            lib.warnIf (cfg.ownerSubject == null)
              "mission-control: settings.collector.ownerSubject is unset, so the collector release is withheld."
              (cfg.ownerSubject != null)
        )
        {
          applications.${name} = {
            inherit namespace;

            # Opted in to the Longhorn stale-engine watchdog (longhorn/stale-engine-heal.py): it may
            # scale this workload to 0 and back to clear a stale engine binding, so Argo must not
            # treat a changed replica count as drift (self-heal would undo the scale-down).
            ignoreDifferences.stale-engine-heal-replicas = {
              group = "apps";
              kind = "StatefulSet";
              inherit name namespace;
              jsonPointers = [ "/spec/replicas" ];
            };

            helm.releases.${name} = {
              chart = "${inputs.xmsg-collector-chart}/charts/xmsg";
              values = {
                mode = "collector";
                fullnameOverride = name;
                image = {
                  inherit (image) repository digest;
                  tag = image.tag or "pinned";
                  pullPolicy = "IfNotPresent";
                };
                tls.existingSecret = "${name}-federation";
                collector = {
                  configSecret = "${name}-config";
                  # Rolls the pod when the plaintext config changes: the SopsSecret reaches the
                  # cluster encrypted, so the chart's own checksum never sees its content.
                  configChecksum = builtins.hashString "sha256" (
                    builtins.toJSON {
                      config = collectorJson;
                      peers = if cfg.sendLeaf.enable then leafPeersFile else null;
                      ca = builtins.readFile fleet.ca;
                    }
                  );
                  secrets = [
                    "${name}-ca"
                    "${name}-web-tls"
                    "${name}-secrets"
                  ]
                  ++ lib.optionals cfg.sendLeaf.enable [
                    "${name}-leaf"
                    "${name}-peers"
                  ];
                  prepareImage = "${images."library/busybox".repository}@${images."library/busybox".digest}";
                  restartSchedule = "17 4 * * 1";
                  inherit (cfg) restartImage;
                };
                # The volume enrols in Longhorn's nightly off-cluster backup (storage/longhorn).
                persistence = {
                  size = stateSize;
                  storageClassName = stateClass;
                };
                networkPolicy = {
                  enabled = true;
                  allowedPeers = [
                    { namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "gateways"; }
                  ];
                };
              };
            };

            resources = {
              statefulSets.${name}.metadata.labels."longhorn.json64.dev/stale-engine-heal" = "true";

              # The fleet identity sini.collector: this pod's SPIFFE ID from the cluster CA
              # (xmsg-ca.nix admits only ns/<ns>/sa/<sa>). It outlives the weekly restart,
              # which picks renewals up.
              certificates."${name}-federation".spec = {
                secretName = "${name}-federation";
                issuerRef = {
                  name = issuer;
                  kind = "ClusterIssuer";
                  group = "cert-manager.io";
                };
                uris = [ "spiffe://${env.domain}/ns/${namespace}/sa/${owner}" ];
                usages = [
                  "digital signature"
                  "key encipherment"
                  "server auth"
                  "client auth"
                ];
                duration = "720h";
                renewBefore = "240h";
                privateKey = {
                  algorithm = "ECDSA";
                  size = 256;
                  encoding = "PKCS8";
                  rotationPolicy = "Always";
                };
              };

              # The send leaf's identity, mission-control.collector, separate from the
              # collector's observe identity. It outlives the weekly restart, as above.
              certificates."${name}-leaf" = lib.mkIf cfg.sendLeaf.enable {
                spec = {
                  secretName = "${name}-leaf";
                  issuerRef = {
                    name = issuer;
                    kind = "ClusterIssuer";
                    group = "cert-manager.io";
                  };
                  uris = [ "spiffe://${env.domain}/ns/${namespace}/sa/mission-control" ];
                  usages = [
                    "digital signature"
                    "key encipherment"
                    "server auth"
                    "client auth"
                  ];
                  duration = "720h";
                  renewBefore = "240h";
                  privateKey = {
                    algorithm = "ECDSA";
                    size = 256;
                    encoding = "PKCS8";
                    rotationPolicy = "Always";
                  };
                };
              };

              # The listener's certificate, publicly trusted: envoy re-encrypts to the pod
              # and verifies it by the name it serves, as for a host upstream.
              certificates."${name}-web-tls".spec = {
                secretName = "${name}-web-tls";
                issuerRef = {
                  name = "${cluster.resourceForDomain domain}-issuer";
                  kind = "ClusterIssuer";
                };
                dnsNames = [ domain ];
                # The collector's web_tls loader reads PKCS#8 only; cert-manager's default is
                # an RSA key in PKCS#1, which it refuses ("invalid cert or key file").
                privateKey = {
                  algorithm = "ECDSA";
                  size = 256;
                  encoding = "PKCS8";
                  rotationPolicy = "Always";
                };
              };

              # The StatefulSet's claim, declared here so it exists before the first start
              # (the state import fills it while the StatefulSet is at 0) and the
              # StatefulSet adopts it by name. Never pruned or deleted with the app.
              persistentVolumeClaims.${stateClaim} = {
                metadata.annotations = {
                  "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
                  "argocd.argoproj.io/sync-wave" = "-1";
                };
                spec = {
                  accessModes = [ "ReadWriteOnce" ];
                  storageClassName = stateClass;
                  resources.requests.storage = stateSize;
                };
              };

              secrets = {
                "${name}-config".stringData."collector.json" = collectorJson;
                # Public: the fleet root every source's certificate chains to.
                "${name}-ca".stringData."root.crt" = builtins.readFile fleet.ca;
                # The send leaf's peers file, rendered by lib.fleet for mission-control.collector.
                "${name}-peers" = lib.mkIf cfg.sendLeaf.enable {
                  stringData."peers.json" = builtins.toJSON leafPeersFile;
                };
                "${name}-secrets".stringData = {
                  oidc-client-secret = config.age.secrets.mission-control-k8s-oidc-client-secret.sopsRef;
                  allowlist = config.age.secrets.mission-control-k8s-allowlist.sopsRef;
                  upstream-token-key = config.age.secrets.mission-control-k8s-upstream-token-key.sopsRef;
                };
              };

              backends.${name}.spec = {
                endpoints = [
                  {
                    fqdn = {
                      hostname = "${name}.${namespace}.svc.cluster.local";
                      inherit port;
                    };
                  }
                ];
                tls = {
                  sni = domain;
                  wellKnownCACertificates = "System";
                };
              };

              httpRoutes.${name}.spec = {
                hostnames = [ domain ];
                parentRefs = [
                  {
                    name = "default-gateway";
                    namespace = "gateways";
                    sectionName = "${cluster.domainForResource "mc"}-https";
                  }
                ];
                rules = [
                  {
                    # As host-upstreams.nix: the backend sees the client envoy detected,
                    # never a client-supplied X-Forwarded-For.
                    filters = [
                      {
                        type = "RequestHeaderModifier";
                        requestHeaderModifier.set = [
                          {
                            name = "X-Forwarded-For";
                            value = "%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%";
                          }
                        ];
                      }
                    ];
                    backendRefs = [
                      {
                        group = "gateway.envoyproxy.io";
                        kind = "Backend";
                        inherit name port;
                        weight = 1;
                      }
                    ];
                  }
                ];
              };

              # The weekly restart CronJob (`kubectl rollout restart`, from the xmsg chart) must
              # reach the apiserver; the namespace's egress is otherwise default-deny, so its first
              # run (2026-12-14) timed out on 172.21.0.1:443. Its pods carry no labels of their
              # own, so the policy selects them by their ServiceAccount.
              ciliumNetworkPolicies.allow-mission-control-restart-apiserver.spec = {
                description = "Allow the Mission Control restart job to reach the kube-apiserver.";
                endpointSelector.matchLabels."io.cilium.k8s.policy.serviceaccount" = "mission-control-restart";
                egress = [
                  {
                    toEntities = [ "kube-apiserver" ];
                    toPorts = [
                      (tcp 443)
                      (tcp 6443)
                    ];
                  }
                ];
              };

              ciliumClusterwideNetworkPolicies."allow-mission-control-egress".spec = {
                description = "Allow Mission Control to its sources' federation ports and kanidm.";
                endpointSelector.matchExpressions = [
                  {
                    key = "k8s:io.kubernetes.pod.namespace";
                    operator = "In";
                    values = [ namespace ];
                  }
                ];
                egress =
                  map
                    (
                      address:
                      let
                        a = hostPort address;
                      in
                      {
                        toCIDR = [ "${a.ip}/32" ];
                        toPorts = [ (tcp a.port) ];
                      }
                    )
                    (
                      # Direct sources and the hubs relayed sources go through; with `networks`
                      # set, lib.fleet hands out only addresses on those networks.
                      lib.filter (a: builtins.match "[0-9.]+:[0-9]+" a != null) (
                        lib.unique (map (s: s.address or s.relay.address) sources)
                      )
                    )
                  ++ [
                    # kanidm (introspection, OIDC) through the cluster gateway.
                    {
                      toEntities = [ "world" ];
                      toPorts = [ (tcp 443) ];
                    }
                  ];
              };
            }
            // lib.optionalAttrs cfg.stateImport {
              # The one writer stands down while the import Job holds the volume.
              statefulSets.${name}.spec.replicas = lib.mkForce 0;

              configMaps."${name}-state-import".data."import.py" =
                builtins.readFile ./_mission-control-state-import.py;

              # Data arrives by `kubectl cp` into the staging emptyDir, never through git or
              # the Nix store. It binds the declared claim, so it can run before the first start.
              jobs."${name}-state-import".spec = {
                backoffLimit = 0;
                activeDeadlineSeconds = 3600 + 600;
                template = {
                  metadata.labels."app.kubernetes.io/name" = "${name}-state-import";
                  spec = {
                    restartPolicy = "Never";
                    automountServiceAccountToken = false;
                    enableServiceLinks = false;
                    # The chart's collector uid/gid (values securityContext), so the copies
                    # are owned as the collector requires.
                    securityContext = {
                      runAsNonRoot = true;
                      runAsUser = stateUid;
                      runAsGroup = stateUid;
                      fsGroup = stateUid;
                      fsGroupChangePolicy = "OnRootMismatch";
                      seccompProfile.type = "RuntimeDefault";
                    };
                    containers = [
                      {
                        name = "import";
                        image = "${images."library/python".repository}@${images."library/python".digest}";
                        command = [
                          "python3"
                          "-I"
                          "-B"
                          "/import/import.py"
                        ];
                        securityContext = {
                          allowPrivilegeEscalation = false;
                          readOnlyRootFilesystem = true;
                          capabilities.drop = [ "ALL" ];
                        };
                        volumeMounts = [
                          {
                            name = "state";
                            mountPath = "/var/lib/xmsg";
                          }
                          {
                            name = "staging";
                            mountPath = "/staging";
                          }
                          {
                            name = "script";
                            mountPath = "/import";
                            readOnly = true;
                          }
                        ];
                      }
                    ];
                    volumes = [
                      {
                        name = "state";
                        persistentVolumeClaim.claimName = stateClaim;
                      }
                      {
                        name = "staging";
                        emptyDir.sizeLimit = "1Gi";
                      }
                      {
                        name = "script";
                        configMap.name = "${name}-state-import";
                      }
                    ];
                  };
                };
              };
            };
          };
        };
  };
}
