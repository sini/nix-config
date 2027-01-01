# Static sites served from Garage website buckets.
#
# Each site-domains record gets a GarageBucket named after its domain
# (globalAlias = domain) with website mode on; Garage's web endpoint (:3902)
# picks the bucket from the Host header. A record is { domain; apex ? true;
# live ? true; publisher ? null; headers ? [ ]; aliases ? [ ]; }.
#
# - Apex sites (a domain's web.landing, modules/den/domains) route on the
#   domain's apex listener, and www.<domain> 301s to the apex. Their content
#   lives in nix-config/sites/<domain>/ and is published with the
#   `publish-sites` devshell command, using the shared `sites-publisher` key
#   (write on the apex buckets only; its Secret stays in the garage namespace).
#   Each also has a key of its own, write on its bucket only, that nix-config
#   generates (`site-<domain>-publisher` age secrets, below) for an off-cluster
#   publisher (services/web/site-publishers.nix).
# - Subdomain sites (apex = false, emitted by cluster aspects such as
#   web/static-sites.nix) route on their parent's wildcard listener and each
#   get a key of their own, write on that bucket only: minted by the operator,
#   or imported from the Secret `publisher.secretName` (keys nix-config
#   generates and shares with an off-cluster publisher).
# - `live = false` keeps the bucket and key but no route, for filling a bucket
#   before its name moves here. `headers` sets response headers by path
#   prefix ([ { prefix; set = { <name> = <value>; }; } ]).
# - `aliases` are further names (subdomains of any domain with a listener) that
#   serve the same bucket: each gets a route that hands Garage the site's own
#   domain as the Host. The caller emits them through served-domains for DNS.
#
# Responses are compressed at the gateway (gzip and brotli).
{ lib, ... }:
let
  namespace = "garage";

  # k8s object names cannot contain dots.
  slug = lib.replaceStrings [ "." ] [ "-" ];

  clusterRef.name = "garage";

  garageBackend = {
    name = "garage";
    port = 3902;
  };

  # An apex site's own publisher key: the Secret its GarageKey imports, and the age
  # secrets nix-config generates for it under <env>/site-<domain>-publisher/ (the
  # cluster's sops store, and any host that publishes the site).
  apexKey = domain: "site-${slug domain}";
  apexImportSecret = domain: "${apexKey domain}-publisher-import";
in
{
  den.aspects.kubernetes.services.storage.garage.sites = {
    age-secrets =
      { environment, site-domains, ... }:
      let
        apexDomains = map (s: s.domain) (lib.filter (s: s.apex or true) site-domains);
        secretsFor =
          domain:
          let
            name = apexKey domain;
            secret = key: script: sopsKey: {
              rekeyFile = environment.secretPath + "/${name}-publisher/${key}.age";
              generator.script = script;
              sopsOutput = {
                file = "${name}-publisher";
                key = sopsKey;
              };
            };
          in
          {
            "${name}-publisher-key-id" = secret "key-id" "garage-key-id" "access-key-id";
            "${name}-publisher-secret-key" = secret "secret-key" "garage-secret-key" "secret-access-key";
          };
      in
      {
        age.secrets = lib.mergeAttrsList (map secretsFor apexDomains);
      };

    k8s-manifests =
      {
        config,
        cluster,
        site-domains,
        ...
      }:
      let
        sites = map (
          s:
          let
            r = {
              apex = true;
              live = true;
              publisher = null;
              headers = [ ];
              aliases = [ ];
            }
            // s;
          in
          r
          // lib.optionalAttrs (r.apex && r.publisher == null) {
            publisher.secretName = apexImportSecret r.domain;
          }
        ) site-domains;
        apexSites = lib.filter (s: s.apex) sites;
        liveSites = lib.filter (s: s.live) sites;
        bucketName = s: "site-${slug s.domain}";
        namesOf = s: [ s.domain ] ++ s.aliases;

        bucket = s: {
          apiVersion = "garage.rajsingh.info/v1beta1";
          kind = "GarageBucket";
          metadata = {
            name = bucketName s;
            inherit namespace;
          };
          spec = {
            inherit clusterRef;
            globalAlias = s.domain;
            website = {
              enabled = true;
              indexDocument = "index.html";
              errorDocument = "404.html";
            };
          };
        };

        writeOn = s: {
          bucketRef.name = bucketName s;
          read = true;
          write = true;
        };

        subPublisher = s: {
          apiVersion = "garage.rajsingh.info/v1beta1";
          kind = "GarageKey";
          metadata = {
            name = "${bucketName s}-publisher";
            inherit namespace;
          };
          spec = {
            inherit clusterRef;
            neverExpires = true;
            bucketPermissions = [ (writeOn s) ];
          }
          // (
            if s.publisher != null then
              { importKey.secretRef.name = s.publisher.secretName; }
            else
              { secretTemplate.name = "${bucketName s}-publisher-credentials"; }
          );
        };

        # What hands Garage the site's bucket when the request names an alias.
        aliasFilters =
          s: name:
          lib.optional (name != s.domain) {
            type = "URLRewrite";
            urlRewrite.hostname = s.domain;
          };

        headerRules =
          s: name:
          lib.imap1 (i: h: {
            # A rule name must start and end alphanumeric, so number them.
            name = "headers-${toString i}";
            matches = [
              {
                path = {
                  type = "PathPrefix";
                  value = h.prefix;
                };
              }
            ];
            filters = [
              {
                type = "ResponseHeaderModifier";
                responseHeaderModifier.set = lib.mapAttrsToList (name: value: { inherit name value; }) h.set;
              }
            ]
            ++ aliasFilters s name;
            backendRefs = [ garageBackend ];
          }) s.headers;

        # The site's route under one of its names: its domain, or an alias.
        siteRoute =
          s: name:
          let
            section = cluster.resourceForDomain name;
            rewrite = aliasFilters s name;
          in
          lib.nameValuePair "site-${slug name}" {
            spec = {
              hostnames = [ name ];
              parentRefs = [
                {
                  name = "default-gateway";
                  namespace = "gateways";
                  sectionName = if s.apex && name == s.domain then "${section}-apex-https" else "${section}-https";
                }
              ];
              rules = headerRules s name ++ [
                (
                  {
                    name = "site";
                    backendRefs = [ garageBackend ];
                  }
                  // lib.optionalAttrs (rewrite != [ ]) { filters = rewrite; }
                )
              ];
            };
          };

        wwwRoute =
          s:
          lib.nameValuePair "${bucketName s}-www" {
            spec = {
              hostnames = [ "www.${s.domain}" ];
              parentRefs = [
                {
                  name = "default-gateway";
                  namespace = "gateways";
                  sectionName = "${cluster.resourceForDomain s.domain}-https";
                }
              ];
              rules = [
                {
                  name = "to-apex";
                  filters = [
                    {
                      type = "RequestRedirect";
                      requestRedirect = {
                        hostname = s.domain;
                        scheme = "https";
                        statusCode = 301;
                      };
                    }
                  ];
                }
              ];
            };
          };
      in
      {
        applications.sites = {
          inherit namespace;

          objects =
            map bucket sites
            ++ lib.optional (apexSites != [ ]) {
              apiVersion = "garage.rajsingh.info/v1beta1";
              kind = "GarageKey";
              metadata = {
                name = "sites-publisher";
                inherit namespace;
              };
              spec = {
                inherit clusterRef;
                neverExpires = true;
                bucketPermissions = map writeOn apexSites;
                secretTemplate.name = "sites-publisher-credentials";
              };
            }
            # Every site's own key, write on its bucket only.
            ++ map subPublisher sites;

          resources = {
            # The apex sites' own publisher keys, as their GarageKeys import them.
            secrets = lib.listToAttrs (
              map (
                s:
                lib.nameValuePair (apexImportSecret s.domain) {
                  stringData = {
                    access-key-id = config.age.secrets."${apexKey s.domain}-publisher-key-id".sopsRef;
                    secret-access-key = config.age.secrets."${apexKey s.domain}-publisher-secret-key".sopsRef;
                  };
                }
              ) apexSites
            );

            httpRoutes = lib.listToAttrs (
              lib.concatMap (s: map (siteRoute s) (namesOf s)) liveSites
              ++ map wwwRoute (lib.filter (s: s.apex) liveSites)
            );

            backendTrafficPolicies = lib.optionalAttrs (liveSites != [ ]) {
              sites-compression.spec = {
                targetRefs = map (name: {
                  group = "gateway.networking.k8s.io";
                  kind = "HTTPRoute";
                  name = "site-${slug name}";
                }) (lib.concatMap namesOf liveSites);
                # `compression`, not its successor `compressor`: the v1.10.0
                # controller ignores `compressor` (accepted, never reaches Envoy).
                compression = [
                  { type = "Brotli"; }
                  { type = "Gzip"; }
                ];
              };
            };
          };
        };
      };
  };
}
