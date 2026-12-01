# Cleanuparr — queue cleaner for the *arrs and download clients
# (github:Cleanuparr/Cleanuparr). Its Queue Cleaner works through the *arr queues, so it
# covers usenet (SABnzbd) as well as torrents: a download the *arr refuses to import
# ("Not a Custom Format upgrade", sample-only, obfuscated) gets strikes, and at the limit
# is removed from the client, blocklisted, and re-searched. Without it those downloads
# sat in /cache forever: the *arrs remove a completed download only after it imports.
#
# Its configuration lives in a SQLite DB on a longhorn /config PVC (backed up off-cluster
# via the media-config recurring-job group) and is converged from `declared` below by the
# cleanuparr-bootstrap PostSync Job, so a fresh volume needs no hand steps. Read from
# Cleanuparr 2.11's source:
#   - on a fresh DB the Job creates the admin account (setup endpoints are anonymous until
#     an account exists) with the generated password media-arr-api-keys `cleanuparr`, then
#     signs in with it on every run;
#   - "disable auth for local addresses" trusts private source IPs. Only the gateway
#     (Kanidm media.admins) and this Job can reach the pod, so Kanidm is the only login;
#     forwarded headers stay untrusted, so the gateway hop is what is judged;
#   - failed-import strikes: patternMode Include with no patterns (the default) strikes
#     nothing, so the declared mode is Exclude with no patterns: every failed import.
#     qBittorrent is not connected (its WebUI password is not a managed secret), so
#     skipIfNotFoundInClient is off: a torrent failed import is still removed via its *arr.
#
# Modeled on profilarr.nix: gateway OIDC is the gate; no media-library mounts (it only
# talks to the *arr and download-client APIs); in-namespace API edges are declared in
# network-policy.nix (cleanuparr -> sonarr/radarr/sabnzbd/qbittorrent) and, for
# qBittorrent's ingress side, in qbittorrent.nix.
#
# Image is digest-pinned via the oci-images logic (images/cleanuparr/cleanuparr).
let
  serviceDomains = [ "cleanuparr" ];
  port = 11011;

  declared = {
    username = "admin";
    general.auth = {
      disableAuthForLocalAddresses = true;
      trustForwardedHeaders = false;
    };
    queueCleaner = {
      enabled = true;
      failedImport = {
        maxStrikes = 3;
        patternMode = "Exclude";
        patterns = [ ];
        skipIfNotFoundInClient = false;
      };
    };
    # Versions as Cleanuparr's UI offers them.
    arrs = {
      sonarr = {
        name = "Sonarr";
        url = "http://sonarr.media.svc:8989";
        version = 4;
      };
      radarr = {
        name = "Radarr";
        url = "http://radarr.media.svc:7878";
        version = 6;
      };
    };
    downloadClients.sabnzbd = {
      name = "SABnzbd";
      typeName = "Sabnzbd";
      host = "http://sabnzbd.media.svc:8080";
    };
  };

  bootstrapScript = ''
    import json, sys, time, urllib.error, urllib.request

    BASE = "http://cleanuparr.media.svc:${toString port}/api"
    D = json.load(open("/config/declared.json"))
    token = None


    def secret(name):
        return open("/secrets/" + name).read().strip()


    def call(method, path, body=None):
        headers = {"Content-Type": "application/json"}
        if token:
            headers["Authorization"] = "Bearer " + token
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(BASE + path, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                raw = r.read()
                return r.status, json.loads(raw) if raw else None
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode(errors="replace")[:300]
        except urllib.error.URLError as e:
            return 0, str(e.reason)


    def ok(method, path, body=None):
        code, out = call(method, path, body)
        if not 200 <= code < 300:
            sys.exit(f"{method} {path}: HTTP {code} {out}")
        return out


    def merge(a, b):
        return {
            **a,
            **{k: merge(a[k], v) if isinstance(v, dict) and isinstance(a.get(k), dict) else v
               for k, v in b.items()},
        }


    for _ in range(60):
        code, status = call("GET", "/auth/status")
        if code == 200:
            break
        time.sleep(5)
    else:
        sys.exit(f"cleanuparr not ready: {code} {status}")

    password = secret("password")
    if not status["setupCompleted"]:
        code, out = call("POST", "/auth/setup/account",
                         {"username": D["username"], "password": password})
        if code not in (201, 409):
            sys.exit(f"setup/account: HTTP {code} {out}")
        ok("POST", "/auth/setup/complete")
        print("admin account created")

    token = ok("POST", "/auth/login",
               {"username": D["username"], "password": password})["tokens"]["accessToken"]

    ok("PUT", "/configuration/general",
       merge(ok("GET", "/configuration/general"), D["general"]))
    ok("PUT", "/configuration/queue_cleaner",
       merge(ok("GET", "/configuration/queue_cleaner"), D["queueCleaner"]))

    # Instances and clients by name: update in place, else create.
    for kind, inst in D["arrs"].items():
        body = {**inst, "enabled": True, "apiKey": secret(kind)}
        found = [i for i in ok("GET", f"/configuration/{kind}")["instances"]
                 if i["name"] == inst["name"]]
        if found:
            ok("PUT", f"/configuration/{kind}/instances/{found[0]['id']}", body)
        else:
            ok("POST", f"/configuration/{kind}/instances", body)

    for key, client in D["downloadClients"].items():
        body = {**client, "enabled": True, "apiKey": secret(key)}
        found = [c for c in ok("GET", "/configuration/download_client")["clients"]
                 if c["name"] == client["name"]]
        if found:
            ok("PUT", f"/configuration/download_client/{found[0]['id']}", body)
        else:
            ok("POST", "/configuration/download_client", body)

    print("cleanuparr bootstrap complete")
  '';
in
{
  den.aspects.kubernetes.services.media.cleanuparr = {
    served-domains = { cluster, ... }: cluster.servedDomains serviceDomains;

    age-secrets =
      { environment, ... }:
      {
        age.secrets.cleanuparr-oidc-client-secret = {
          rekeyFile = environment.secretPath + "/oidc/cleanuparr-oidc-client-secret.age";
          generator = {
            tags = [ "oidc" ];
            script = "rfc3986-secret";
          };
          sopsOutput = {
            file = "oidc";
            key = "cleanuparr";
          };
        };
      };

    k8s-manifests =
      {
        config,
        cluster,
        charts,
        images,
        ...
      }:
      let
        podSelector.matchLabels."app.kubernetes.io/name" = "cleanuparr";
        tcp = p: [
          {
            ports = [
              {
                port = toString p;
                protocol = "TCP";
              }
            ];
          }
        ];
      in
      {
        applications.cleanuparr = {
          namespace = "media";

          helm.releases.cleanuparr = {
            chart = charts.bjw-s-labs.app-template;
            values = {
              controllers.main = {
                type = "deployment";

                containers.main = {
                  image = {
                    inherit (images."cleanuparr/cleanuparr") repository digest;
                  };
                  env = {
                    TZ = "America/Los_Angeles";
                    PORT = toString port;
                    PUID = "1027";
                    PGID = "65536";
                    UMASK = "022";
                    # Served at the domain root behind the gateway.
                    BASE_PATH = "";
                  };
                  probes = {
                    liveness = {
                      enabled = true;
                      custom = true;
                      spec = {
                        httpGet = {
                          path = "/health";
                          inherit port;
                        };
                        periodSeconds = 30;
                        failureThreshold = 3;
                      };
                    };
                    readiness = {
                      enabled = true;
                      custom = true;
                      spec = {
                        httpGet = {
                          path = "/health";
                          inherit port;
                        };
                        periodSeconds = 10;
                        failureThreshold = 3;
                      };
                    };
                  };
                };
              };

              service.main = {
                controller = "main";
                ports.http.port = port;
              };

              # SQLite DB. longhorn RWO; the media-config label enrolls this PVC in the
              # off-cluster NAS backup group.
              persistence.config = {
                type = "persistentVolumeClaim";
                accessMode = "ReadWriteOnce";
                size = "2Gi";
                storageClass = "longhorn";
                labels."recurring-job-group.longhorn.io/media-config" = "enabled";
                globalMounts = [ { path = "/config"; } ];
              };
            };
          };

          resources = {
            ciliumNetworkPolicies = {
              allow-gateway-ingress-cleanuparr.spec = {
                description = "Allow Envoy Gateway proxies and cleanuparr-bootstrap to reach cleanuparr.";
                endpointSelector = podSelector;
                ingress = [
                  {
                    fromEndpoints = [
                      { matchLabels."k8s:io.kubernetes.pod.namespace" = "gateways"; }
                      # The bootstrap Job, against the API.
                      {
                        matchLabels = {
                          "k8s:io.kubernetes.pod.namespace" = "media";
                          "app.kubernetes.io/name" = "cleanuparr-bootstrap";
                        };
                      }
                    ];
                    toPorts = tcp port;
                  }
                ];
              };

              # The malware-blocker pattern list and the update check, both over HTTPS.
              allow-internet-egress-cleanuparr.spec = {
                description = "Allow cleanuparr to fetch its malware patterns and update check over HTTPS.";
                endpointSelector = podSelector;
                egress = [
                  {
                    toEntities = [ "world" ];
                    toPorts = tcp 443;
                  }
                ];
              };
            };

            httpRoutes.cleanuparr.spec = {
              hostnames = [ (cluster.domainFor "cleanuparr") ];
              parentRefs = [
                {
                  name = "default-gateway";
                  namespace = "gateways";
                  sectionName = "${cluster.domainForResource "cleanuparr"}-https";
                }
              ];
              rules = [
                {
                  backendRefs = [
                    {
                      name = "cleanuparr";
                      inherit port;
                    }
                  ];
                }
              ];
            };

            securityPolicies."cleanuparr-oidc".spec = {
              targetRefs = [
                {
                  group = "gateway.networking.k8s.io";
                  kind = "HTTPRoute";
                  name = "cleanuparr";
                }
              ];
              oidc = {
                provider = cluster.secrets.oidcProviderFor "cleanuparr";
                clientID = "cleanuparr";
                clientSecret.name = "cleanuparr-oidc-client-secret";
                scopes = [
                  "email"
                  "openid"
                  "profile"
                ];
                forwardAccessToken = true;
              };
            };

            secrets.cleanuparr-oidc-client-secret = {
              type = "Opaque";
              stringData.client-secret = config.age.secrets.cleanuparr-oidc-client-secret.sopsRef;
            };

            configMaps.cleanuparr-bootstrap.data = {
              "bootstrap.py" = bootstrapScript;
              "declared.json" = builtins.toJSON declared;
            };

            # Converges Cleanuparr's settings after every sync (and so after its first start).
            jobs.cleanuparr-bootstrap = {
              metadata.annotations = {
                "argocd.argoproj.io/hook" = "PostSync";
                "argocd.argoproj.io/hook-delete-policy" = "BeforeHookCreation";
              };
              spec = {
                backoffLimit = 6;
                template = {
                  metadata.labels."app.kubernetes.io/name" = "cleanuparr-bootstrap";
                  spec = {
                    restartPolicy = "OnFailure";
                    automountServiceAccountToken = false;
                    enableServiceLinks = false;
                    # The Secret's files are root-owned; fsGroup makes them readable (0440).
                    securityContext = {
                      runAsNonRoot = true;
                      runAsUser = 65534;
                      runAsGroup = 65534;
                      fsGroup = 65534;
                      seccompProfile.type = "RuntimeDefault";
                    };
                    containers = [
                      {
                        name = "bootstrap";
                        image = "${images."library/python".repository}@${images."library/python".digest}";
                        command = [
                          "python3"
                          "/config/bootstrap.py"
                        ];
                        securityContext = {
                          allowPrivilegeEscalation = false;
                          readOnlyRootFilesystem = true;
                          capabilities.drop = [ "ALL" ];
                        };
                        volumeMounts = [
                          {
                            name = "config";
                            mountPath = "/config";
                            readOnly = true;
                          }
                          {
                            name = "secrets";
                            mountPath = "/secrets";
                            readOnly = true;
                          }
                        ];
                      }
                    ];
                    volumes = [
                      {
                        name = "config";
                        configMap.name = "cleanuparr-bootstrap";
                      }
                      {
                        name = "secrets";
                        projected = {
                          defaultMode = 288;
                          sources = [
                            {
                              secret = {
                                name = "media-arr-api-keys";
                                items =
                                  map
                                    (key: {
                                      inherit key;
                                      path = if key == "cleanuparr" then "password" else key;
                                    })
                                    [
                                      "cleanuparr"
                                      "sonarr"
                                      "radarr"
                                      "sabnzbd"
                                    ];
                              };
                            }
                          ];
                        };
                      }
                    ];
                  };
                };
              };
            };
          };
        };
      };
  };
}
