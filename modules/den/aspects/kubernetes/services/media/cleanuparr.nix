# Cleanuparr — queue cleaner for the *arrs and download clients
# (github:Cleanuparr/Cleanuparr). Its Queue Cleaner works through the *arr queues, so it
# covers usenet (SABnzbd) as well as torrents: a download the *arr refuses to import
# ("Not a Custom Format upgrade", sample-only, obfuscated) gets strikes, and at the limit
# is removed from the client, blocklisted, and re-searched. Without it those downloads
# sat in /cache forever: the *arrs remove a completed download only after it imports.
#
# A long-running web app that OWNS its configuration in a SQLite DB on a longhorn /config
# PVC (backed up off-cluster via the media-config recurring-job group), set in its UI:
# the profilarr model. Its *arr and download-client connections use the API keys in
# media-arr-api-keys, entered there.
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
                description = "Allow Envoy Gateway proxies to reach cleanuparr.";
                endpointSelector = podSelector;
                ingress = [
                  {
                    fromEndpoints = [
                      { matchLabels."k8s:io.kubernetes.pod.namespace" = "gateways"; }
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
          };
        };
      };
  };
}
