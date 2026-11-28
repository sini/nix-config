# kube-prometheus-stack — Helm chart for in-cluster Prometheus monitoring.
#
# Scopes itself to kubernetes-level signals: apiserver, kubelet/cadvisor,
# coredns, kube-state-metrics, and in-cluster ServiceMonitors/PodMonitors.
# Node-level metrics stay with the host stack (every server already runs
# prometheus-exporter on :9100 — an in-cluster node-exporter would clash
# on the hostPort and duplicate the host stack's ownership).
{ lib, ... }:
let
  uis = [
    "prometheus"
    "alertmanager"
  ];
  backends = {
    prometheus = {
      name = "kube-prometheus-stack-prometheus";
      port = 9090;
    };
    alertmanager = {
      name = "kube-prometheus-stack-alertmanager";
      port = 9093;
    };
  };
in
{
  den.aspects.kubernetes.services.monitoring.prometheus = {
    # Both UIs behind the gateway's kanidm OIDC (admins only: neither has auth
    # of its own, and a silence can mute any alert). They are also the
    # externalUrls, so notification links (silence, source graph) resolve.
    served-domains = { cluster, ... }: cluster.servedDomains uis;

    age-secrets =
      { environment, ... }:
      {
        age.secrets = lib.genAttrs (map (ui: "${ui}-oidc-client-secret") uis) (name: {
          rekeyFile = environment.secretPath + "/oidc/${name}.age";
          generator = {
            tags = [ "oidc" ];
            script = "rfc3986-secret";
          };
          sopsOutput = {
            file = "oidc";
            key = lib.removeSuffix "-oidc-client-secret" name;
          };
        });
      };

    k8s-manifests =
      {
        charts,
        cluster,
        config,
        environment,
        lib,
        prometheus-targets,
        ...
      }:
      let
        # The outside Alertmanager (services.monitoring.alertmanager): it
        # receives only the Watchdog and alerts when that stops arriving.
        outsideAlertmanagers = lib.concatMap (
          t: map (e: "${t.ip}:${toString e.port}") (lib.filter (e: e.job == "alertmanager") t.exporters)
        ) (lib.filter (t: t.environment.name == cluster.environment) prometheus-targets);

        # Hosts that push here (their environment's monitoring.ingest names
        # this cluster) and run a node exporter: the set HostSilent expects.
        expectedHosts = lib.unique (
          map (t: t.hostname) (
            lib.filter (
              t:
              (t.environment.monitoring.ingest or null) == cluster.name
              && lib.any (e: e.job == "node-exporter") t.exporters
            ) prometheus-targets
          )
        );
        nodeUp = instance: ''up{job="node-exporter", instance="${instance}"}'';

        # Hosts that push here and run a Blocky resolver (services/networking/blocky).
        blockyHosts = lib.unique (
          map (t: t.hostname) (
            lib.filter (
              t:
              (t.environment.monitoring.ingest or null) == cluster.name
              && lib.any (e: e.job == "blocky") t.exporters
            ) prometheus-targets
          )
        );
        blockyUp = instance: ''up{job="blocky", instance="${instance}"}'';
        denylistEntries = ''blocky_denylist_cache_entries{group="default"}'';

        # The hosts expectedHosts names, with their roles.
        roleHosts = lib.filter (
          t: builtins.elem t.hostname expectedHosts && lib.any (e: e.job == "node-exporter") t.exporters
        ) prometheus-targets;
        # The roles that build on the host, so page-ins run high by design.
        buildRoles = ''host_role{role=~"dev|nix-builder"}'';
        # The node mixin's busy fraction, in percent.
        cpuBusy = ''sum without (mode) (avg without (cpu) (rate(node_cpu_seconds_total{job="node-exporter", mode!~"idle|iowait"}[2m]))) * 100'';
      in
      {
        applications.kube-prometheus-stack = {
          namespace = "monitoring";

          # The chart annotates ALL of its dashboards into the Kubernetes
          # folder (grafana.sidecar.dashboards.annotations is global); a few
          # belong elsewhere.
          objectTransforms =
            lib.mapAttrs'
              (
                dashboard: folder:
                lib.nameValuePair "dashboard-folder-${dashboard}" {
                  match = {
                    kind = "ConfigMap";
                    metadata.name = "kube-prometheus-stack-${dashboard}";
                  };
                  update.metadata.annotations.grafana_folder = folder;
                }
              )
              {
                k8s-coredns = "Networking";
                alertmanager-overview = "Monitoring";
                prometheus = "Monitoring";
                grafana-overview = "Monitoring";
                nodes = "Hosts";
                node-rsrc-use = "Hosts";
                node-cluster-rsrc-use = "Hosts";
              };

          # The prometheus-operator CRDs blow past the 256KiB annotation
          # limit under client-side apply.
          syncPolicy.syncOptions.serverSideApply = true;

          helm.releases.kube-prometheus-stack = {
            chart = charts.prometheus-community.kube-prometheus-stack;

            values = {
              prometheus = {
                prometheusSpec = {
                  externalUrl = "https://${cluster.domainFor "prometheus"}";
                  additionalAlertManagerConfigs = lib.optional (outsideAlertmanagers != [ ]) {
                    static_configs = [ { targets = outsideAlertmanagers; } ];
                    alert_relabel_configs = [
                      {
                        source_labels = [ "alertname" ];
                        regex = "Watchdog";
                        action = "keep";
                      }
                    ];
                  };

                  retention = "30d";
                  retentionSize = "10GB";
                  enableRemoteWriteReceiver = true;

                  # Expose the admin TSDB API (--web.enable-admin-api):
                  # /api/v1/admin/tsdb/delete_series + clean_tombstones, so
                  # stale/orphaned series can be force-purged (e.g. churned
                  # pod-IP `instance` series) instead of waiting out retention —
                  # the prometheus analogue of loki's delete API. Prometheus has
                  # no external route; the endpoint is reachable only in-cluster
                  # (kubectl port-forward / monitoring ns). These endpoints are
                  # DESTRUCTIVE — always scope match[] selectors tightly. See
                  # docs/runbooks/monitoring-data-cleanup.md.
                  enableAdminAPI = true;

                  # Pick up ServiceMonitors/PodMonitors/Probes/Rules from any
                  # namespace regardless of release label — CNPG, exportarr,
                  # and other app-owned monitors don't carry the chart's
                  # release label.
                  serviceMonitorSelectorNilUsesHelmValues = false;
                  podMonitorSelectorNilUsesHelmValues = false;
                  probeSelectorNilUsesHelmValues = false;
                  ruleSelectorNilUsesHelmValues = false;

                  storageSpec.volumeClaimTemplate.spec = {
                    storageClassName = "longhorn";
                    accessModes = [ "ReadWriteOnce" ];
                    resources.requests.storage = "50Gi";
                  };
                };
              };

              # The bundled grafana stays off (grafana.nix owns the instance),
              # but its standard dashboard ConfigMaps still render for the
              # sidecar there to pick up.
              # Host monitoring (hosts push through monitoring/ingest.nix).
              # The node-exporter mixin's alerts already select job
              # node-exporter; its Linux dashboards go to Hosts.
              nodeExporter = {
                forceDeployDashboards = true;
                operatingSystems = {
                  aix.enabled = false;
                  darwin.enabled = false;
                };
              };

              # Replaced below: the mixin's fixed 500/s fires on every build on
              # a ZFS dev host, where exec'ing store binaries copies their pages
              # out of the ARC and counts each as a major fault with no disk I/O.
              defaultRules.disabled = {
                NodeMemoryMajorPagesFaults = true;
                NodeCPUHighUsage = true;
              };

              # One host_role{instance, role} series per host and role it resolves
              # (prometheus-exporter's prometheus-targets): den's roles as data
              # any alert or dashboard can join on instance.
              additionalPrometheusRulesMap.host-roles.groups = [
                {
                  name = "host-roles";
                  rules = lib.concatMap (
                    t:
                    map (role: {
                      record = "host_role";
                      expr = "vector(1)";
                      labels = {
                        instance = t.hostname;
                        inherit role;
                      };
                    }) (t.roles or [ ])
                  ) roleHosts;
                }
              ];

              # The mixin's KubePodCrashLooping and KubePodNotReady need 15m of
              # unbroken state, so a pod that OOMs, restarts and runs a few minutes
              # each time never fires them (hindsight: 253 OOM kills over 8 days,
              # every alert stuck at pending). These count restarts instead.
              additionalPrometheusRulesMap.workloads.groups = [
                {
                  name = "workloads";
                  rules = [
                    {
                      alert = "ContainerOOMKilled";
                      expr = ''
                        (kube_pod_container_status_last_terminated_reason{reason="OOMKilled"} == 1)
                        and on (namespace, pod, container)
                        (increase(kube_pod_container_status_restarts_total[1h]) > 0)
                      '';
                      labels.severity = "warning";
                      annotations.summary = "{{ $labels.namespace }}/{{ $labels.pod }} container {{ $labels.container }} was OOMKilled in the last hour; raise its memory limit or bound its work";
                    }
                    {
                      alert = "ContainerRestartingRepeatedly";
                      expr = "increase(kube_pod_container_status_restarts_total[1h]) >= 3";
                      labels.severity = "warning";
                      annotations.summary = "{{ $labels.namespace }}/{{ $labels.pod }} container {{ $labels.container }} restarted {{ printf \"%.0f\" $value }} times in the last hour";
                    }
                    # The mixin's CPUThrottlingHigh (25%) stays info; this is the
                    # level where work stops finishing (hindsight recalls at 90%).
                    {
                      alert = "CPUThrottlingSevere";
                      expr = ''
                        sum by (namespace, pod, container) (increase(container_cpu_cfs_throttled_periods_total{container!=""}[5m]))
                          / sum by (namespace, pod, container) (increase(container_cpu_cfs_periods_total{container!=""}[5m]))
                          > 0.5
                      '';
                      "for" = "30m";
                      labels.severity = "warning";
                      annotations.summary = "{{ $labels.namespace }}/{{ $labels.pod }} container {{ $labels.container }} has been CPU-throttled {{ $value | humanizePercentage }} of the time for 30m; its limit is below what it runs, or its thread pool ignores the quota";
                    }
                  ];
                }
              ];

              additionalPrometheusRulesMap.hosts.groups = [
                {
                  name = "hosts";
                  rules =
                    map (instance: {
                      alert = "HostSilent";
                      expr = "absent_over_time(${nodeUp instance}[5m]) or max_over_time(${nodeUp instance}[5m]) < 1";
                      "for" = "5m";
                      labels = {
                        severity = "critical";
                        inherit instance;
                      };
                      annotations.summary = "${instance} has sent no node metrics for 10m";
                    }) expectedHosts
                    # Blocky's own series go stale when it dies, so the rules
                    # below can't fire then; Alloy keeps pushing up = 0.
                    ++ map (instance: {
                      alert = "BlockyDown";
                      expr = "absent_over_time(${blockyUp instance}[5m]) or max_over_time(${blockyUp instance}[5m]) < 1";
                      "for" = "5m";
                      labels = {
                        severity = "warning";
                        inherit instance;
                      };
                      annotations.summary = "Blocky on ${instance} has been down or silent for 10m; its clients fall back to the unfiltered gateway";
                    }) blockyHosts
                    ++ [
                      {
                        alert = "BlockyFilteringOff";
                        expr = "blocky_blocking_enabled == 0";
                        "for" = "15m";
                        labels.severity = "warning";
                        annotations.summary = "Blocky on {{ $labels.instance }} has had blocking disabled for 15m (longer than dns-filter's default)";
                      }
                      {
                        alert = "BlockyDenylistShrunk";
                        expr = "${denylistEntries} < 0.5 * max_over_time(${denylistEntries}[1d])";
                        "for" = "15m";
                        labels.severity = "warning";
                        annotations.summary = "Blocky on {{ $labels.instance }} holds under half its day's largest denylist: a list download was cut short";
                      }
                      {
                        alert = "BlockyDenylistEmpty";
                        expr = "${denylistEntries} == 0";
                        "for" = "15m";
                        labels.severity = "warning";
                        annotations.summary = "Blocky on {{ $labels.instance }} has an empty denylist and is not filtering";
                      }
                    ]
                    ++ [
                      {
                        alert = "IngestDown";
                        expr = ''absent_over_time(up{job="node-exporter"}[5m])'';
                        "for" = "5m";
                        labels.severity = "critical";
                        annotations.summary = "No host has pushed node metrics for 10m: the ingest path is down";
                      }
                      # The mixin's alert with the threshold by role: a dev or
                      # nix-builder host builds on ZFS, where exec'ing store
                      # binaries copies their pages out of the ARC and counts each
                      # as a major fault with no disk I/O. 20000/s held for 15m
                      # did not occur in a week of builds; other hosts keep 500/s.
                      {
                        alert = "NodeMemoryMajorPagesFaults";
                        expr = ''
                          (
                            rate(node_vmstat_pgmajfault{job="node-exporter"}[5m]) > 20000
                            and on (instance) ${buildRoles}
                          )
                          or
                          (
                            rate(node_vmstat_pgmajfault{job="node-exporter"}[5m]) > 500
                            unless on (instance) ${buildRoles}
                          )
                        '';
                        "for" = "15m";
                        labels.severity = "warning";
                        annotations = {
                          summary = "Memory major page faults are occurring at very high rate.";
                          description = "{{ $labels.instance }} has had a very high rate of major page faults for 15 minutes, now {{ printf \"%.0f\" $value }}/s (20000/s on dev and nix-builder hosts, 500/s elsewhere). Check NodeMemoryPressure: faults without memory stall are page-ins, not a shortage.";
                          runbook_url = "https://runbooks.prometheus-operator.dev/runbooks/node/nodememorymajorpagesfaults";
                        };
                      }
                      # The mixin's alert, restated by role: a build saturates a
                      # dev or nix-builder host's CPU by design, so there it must
                      # hold 45m before the 15m `for` (an hour in all, which a
                      # week of builds never held); other hosts keep the mixin's
                      # 15 minutes. info: routed to no receiver.
                      {
                        alert = "NodeCPUHighUsage";
                        expr = ''
                          (
                            min_over_time((${cpuBusy})[45m:1m]) > 90
                            and on (instance) ${buildRoles}
                          )
                          or
                          (
                            ${cpuBusy} > 90
                            unless on (instance) ${buildRoles}
                          )
                        '';
                        "for" = "15m";
                        labels.severity = "info";
                        annotations = {
                          summary = "High CPU usage.";
                          description = "{{ $labels.instance }} has used over 90% of its CPU for 15 minutes (an hour on dev and nix-builder hosts, where builds saturate it), now {{ printf \"%.0f\" $value }}%.";
                          runbook_url = "https://runbooks.prometheus-operator.dev/runbooks/node/nodecpuhighusage";
                        };
                      }
                      # The signal major faults stand in for: time every runnable
                      # task spent stalled on memory (PSI "full"), which counts
                      # reclaim and swap-in waits and not page-ins that cost nothing.
                      {
                        alert = "NodeMemoryPressure";
                        expr = ''rate(node_pressure_memory_stalled_seconds_total{job="node-exporter"}[5m]) > 0.05'';
                        "for" = "15m";
                        labels.severity = "warning";
                        annotations = {
                          summary = "Memory pressure is stalling work.";
                          description = "{{ $labels.instance }} has had every runnable task stalled on memory for {{ $value | humanizePercentage }} of the time for 15 minutes. Check its largest processes and swap use.";
                        };
                      }
                    ];
                }
              ];

              grafana = {
                enabled = false;
                forceDeployDashboards = true;
                sidecar.dashboards.annotations.grafana_folder = "Kubernetes";
              };
              alertmanager = {
                enabled = true;
                alertmanagerSpec.externalUrl = "https://${cluster.domainFor "alertmanager"}";
                # Mail goes through the cluster's Postfix relay to Proton
                # (communication/smtp-relay.nix), which accepts in-cluster
                # senders from the environment's domain without auth.
                # Replaces the chart's default config, so its inhibit rules
                # are restated here.
                config = {
                  global = {
                    resolve_timeout = "5m";
                    smtp_smarthost = "smtp.${environment.email.domain}:587";
                    smtp_from = "alertmanager@${environment.email.domain}";
                    smtp_require_tls = true;
                  };
                  route = {
                    receiver = "email";
                    group_by = [
                      "namespace"
                      "alertname"
                    ];
                    group_wait = "30s";
                    group_interval = "5m";
                    repeat_interval = "12h";
                    routes = [
                      # Always firing by design: proves the pipeline is alive,
                      # never a page.
                      {
                        receiver = "null";
                        matchers = [ ''alertname = "Watchdog"'' ];
                      }
                      {
                        receiver = "null";
                        matchers = [ ''alertname = "InfoInhibitor"'' ];
                      }
                      # Informational alerts stay visible in Alertmanager only.
                      {
                        receiver = "null";
                        matchers = [ ''severity = "info"'' ];
                      }
                    ];
                  };
                  inhibit_rules = [
                    {
                      source_matchers = [ "severity = critical" ];
                      target_matchers = [ "severity =~ warning|info" ];
                      equal = [
                        "namespace"
                        "alertname"
                        "instance"
                      ];
                    }
                    {
                      source_matchers = [ "severity = warning" ];
                      target_matchers = [ "severity = info" ];
                      equal = [
                        "namespace"
                        "alertname"
                        "instance"
                      ];
                    }
                    {
                      source_matchers = [ "alertname = InfoInhibitor" ];
                      target_matchers = [ "severity = info" ];
                      equal = [
                        "namespace"
                        "instance"
                      ];
                    }
                    { target_matchers = [ "alertname = InfoInhibitor" ]; }
                    # Nothing reaches the cluster: every host looks silent.
                    {
                      source_matchers = [ "alertname = IngestDown" ];
                      target_matchers = [ "alertname = HostSilent" ];
                    }
                  ];
                  receivers = [
                    { name = "null"; }
                    {
                      name = "email";
                      email_configs = [
                        {
                          to = environment.email.adminEmail;
                          send_resolved = true;
                        }
                      ];
                    }
                  ];
                  templates = [ "/etc/alertmanager/config/*.tmpl" ];
                };
              };

              # Admission webhook certs via cert-manager instead of the
              # certgen hook jobs: PreSync hooks run before any of the app's
              # resources (including its network policies) are applied, so
              # the job can never reach the apiserver under the cluster's
              # default-deny egress.
              prometheusOperator.admissionWebhooks.certManager.enabled = true;

              # Node metrics are host-stack-owned (see header).
              nodeExporter.enabled = false;
              kubeStateMetrics.enabled = true;

              # k3s embeds the control-plane components in the k3s process;
              # there are no separate endpoints for these to scrape.
              kubeControllerManager.enabled = false;
              kubeScheduler.enabled = false;
              kubeProxy.enabled = false;
              kubeEtcd.enabled = false;

              # The chart's coredns Service selects k8s-app=kube-dns; our
              # coredns chart labels its pods k8s-app=coredns, so the default
              # selector matches nothing and the coredns dashboards read empty.
              coreDns.service.selector."k8s-app" = "coredns";
            };
          };

          # PodMonitors for workloads whose charts ship no monitor of their
          # own (gateway-helm has none). They live here in monitoring and
          # select across namespaces; raw objects because there is no typed
          # accessor without a kube-prometheus-stack crds bridge (planned
          # alongside PrometheusRule authoring for alerting).
          objects = [
            {
              apiVersion = "monitoring.coreos.com/v1";
              kind = "PodMonitor";
              metadata = {
                name = "envoy-gateway";
                namespace = "monitoring";
              };
              spec = {
                namespaceSelector.matchNames = [ "envoy-gateway-system" ];
                selector.matchLabels."control-plane" = "envoy-gateway";
                podMetricsEndpoints = [ { port = "metrics"; } ];
              };
            }
            {
              apiVersion = "monitoring.coreos.com/v1";
              kind = "PodMonitor";
              metadata = {
                name = "envoy-proxies";
                namespace = "monitoring";
              };
              spec = {
                namespaceSelector.matchNames = [ "gateways" ];
                selector.matchLabels."app.kubernetes.io/component" = "proxy";
                # Envoy serves prometheus on the admin-style stats path, not
                # /metrics (the controller does use /metrics).
                podMetricsEndpoints = [
                  {
                    port = "metrics";
                    path = "/stats/prometheus";
                  }
                ];
              };
            }
          ];

          # The cluster default-denies egress to anything that isn't a
          # cilium-managed endpoint; the apiserver and kubelets are
          # host-network and need explicit entity rules.
          resources.httpRoutes = lib.genAttrs uis (ui: {
            spec = {
              hostnames = [ (cluster.domainFor ui) ];
              # API-server defaults stated explicitly: this app's diff
              # otherwise keeps the routes OutOfSync after every sync.
              parentRefs = [
                {
                  group = "gateway.networking.k8s.io";
                  kind = "Gateway";
                  name = "default-gateway";
                  namespace = "gateways";
                  sectionName = "${cluster.domainForResource ui}-https";
                }
              ];
              rules = [
                {
                  matches = [
                    {
                      path = {
                        type = "PathPrefix";
                        value = "/";
                      };
                    }
                  ];
                  backendRefs = [
                    (
                      backends.${ui}
                      // {
                        group = "";
                        kind = "Service";
                        weight = 1;
                      }
                    )
                  ];
                }
              ];
            };
          });

          resources.securityPolicies = lib.mapAttrs' (
            ui: _:
            lib.nameValuePair "${ui}-oidc" {
              spec = {
                targetRefs = [
                  {
                    group = "gateway.networking.k8s.io";
                    kind = "HTTPRoute";
                    name = ui;
                  }
                ];
                oidc = {
                  provider = cluster.secrets.oidcProviderFor ui;
                  clientID = ui;
                  clientSecret.name = "${ui}-oidc-client-secret";
                  scopes = [
                    "email"
                    "openid"
                    "profile"
                  ];
                };
              };
            }
          ) backends;

          resources.secrets = lib.genAttrs (map (ui: "${ui}-oidc-client-secret") uis) (name: {
            type = "Opaque";
            stringData.client-secret = config.age.secrets.${name}.sopsRef;
          });

          resources.ciliumNetworkPolicies = {
            allow-operator-kube-apiserver-egress = {
              spec = {
                endpointSelector.matchLabels.app = "kube-prometheus-stack-operator";
                egress = [
                  {
                    toEntities = [ "kube-apiserver" ];
                    toPorts = [
                      {
                        ports = [
                          {
                            port = "6443";
                            protocol = "TCP";
                          }
                        ];
                      }
                    ];
                  }
                ];
              };
            };

            allow-prometheus-scrape-egress = {
              spec = {
                endpointSelector.matchLabels."app.kubernetes.io/name" = "prometheus";
                egress = [
                  {
                    toEntities = [ "kube-apiserver" ];
                    toPorts = [
                      {
                        ports = [
                          {
                            port = "6443";
                            protocol = "TCP";
                          }
                        ];
                      }
                    ];
                  }
                  # Host-network scrape targets on every node: kubelet
                  # (10250), cilium agent (9962), cilium operator (9963),
                  # hubble metrics (9965).
                  {
                    toEntities = [
                      "host"
                      "remote-node"
                    ];
                    toPorts = [
                      {
                        ports = [
                          {
                            port = "10250";
                            protocol = "TCP";
                          }
                          {
                            port = "9962";
                            protocol = "TCP";
                          }
                          {
                            port = "9963";
                            protocol = "TCP";
                          }
                          {
                            port = "9965";
                            protocol = "TCP";
                          }
                        ];
                      }
                    ];
                  }
                ]
                # The Watchdog push to the outside Alertmanager.
                ++ map (target: {
                  toCIDR = [ "${lib.head (lib.splitString ":" target)}/32" ];
                  toPorts = [
                    {
                      ports = [
                        {
                          port = lib.last (lib.splitString ":" target);
                          protocol = "TCP";
                        }
                      ];
                    }
                  ];
                }) outsideAlertmanagers;
              };
            };

            allow-kube-state-metrics-kube-apiserver-egress = {
              spec = {
                endpointSelector.matchLabels."app.kubernetes.io/name" = "kube-state-metrics";
                egress = [
                  {
                    toEntities = [ "kube-apiserver" ];
                    toPorts = [
                      {
                        ports = [
                          {
                            port = "6443";
                            protocol = "TCP";
                          }
                        ];
                      }
                    ];
                  }
                ];
              };
            };
          };
        };
      };
  };
}
