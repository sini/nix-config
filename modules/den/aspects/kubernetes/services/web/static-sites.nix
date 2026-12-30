# uplink's static sites in Garage website buckets (docs/static-sites-to-garage.md):
# den.json64.dev and gen-status.json64.dev, as subdomain site-domains records that
# storage/garage/sites.nix turns into buckets, keys and routes. Also the 301 from
# homepage.json64.dev (uplink's retired homepage) to the cluster's dash.
#
# gen-status is published by den-ag-design from its own hosts, with a key
# nix-config generates: the two age secrets below go into the cluster (the
# GarageKey imports them) and onto the publishing hosts
# (services/web/gen-status-publisher.nix), so both sides hold the same key.
#
# Each site's `live` setting moves its name here from uplink; before that its
# bucket can be filled while uplink still serves.
{ lib, ... }:
let
  # The Secret a site's GarageKey imports, holding the key its publisher also holds.
  publisherSecret = name: "site-${name}-publisher-import";
  # The two age secrets of a site's publisher key, under <env>/<name>-publisher/, as the
  # cluster's sops store (here) and the publishing host (services/web/_site-publisher.nix)
  # both read them.
  publisherAgeSecrets =
    environment: name:
    let
      secret = key: script: {
        rekeyFile = environment.secretPath + "/${name}-publisher/${key}.age";
        generator.script = script;
      };
    in
    {
      "${name}-publisher-key-id" = secret "key-id" "garage-key-id" // {
        sopsOutput = {
          file = "${name}-publisher";
          key = "access-key-id";
        };
      };
      "${name}-publisher-secret-key" = secret "secret-key" "garage-secret-key" // {
        sopsOutput = {
          file = "${name}-publisher";
          key = "secret-access-key";
        };
      };
    };
  publisherStringData = config: name: {
    access-key-id = config.age.secrets."${name}-publisher-key-id".sopsRef;
    secret-access-key = config.age.secrets."${name}-publisher-secret-key".sopsRef;
  };
  # gen-status's further names (environment service domains): the same bucket.
  genStatusAliases = [
    "gen-status-gen-wtf"
    "gen-status-gen-framework"
  ];
  sitesOf =
    cluster:
    let
      s = cluster.settings.kubernetes.services.web.static-sites;
    in
    {
      den = {
        domain = cluster.domainFor "den-docs-mirror";
        live = s.den.live;
      };
      gen-status = {
        domain = cluster.domainFor "gen-status";
        aliases = map cluster.domainFor genStatusAliases;
        live = s.gen-status.live;
      };
    };
in
{
  den.aspects.kubernetes.services.web.static-sites = {
    settings = {
      den.live = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Serve den.<domain> from its Garage bucket (uplink stops serving it).";
      };
      gen-status.live = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Serve gen-status.<domain> from its Garage bucket (uplink stops serving it).";
      };
      homepageRedirect = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "301 homepage.<domain> to dash.<domain> (set when uplink's homepage retires).";
      };
    };

    site-domains =
      { cluster, ... }:
      let
        sites = sitesOf cluster;
      in
      [
        {
          inherit (sites.den) domain live;
          apex = false;
          # Published from den's hosts (services/web/den-docs-publisher.nix).
          publisher.secretName = publisherSecret "den-docs";
        }
        {
          inherit (sites.gen-status) domain live aliases;
          apex = false;
          publisher.secretName = publisherSecret "gen-status";
          # As uplink's nginx: the data files revalidate after a minute.
          headers = [
            {
              prefix = "/data/";
              set."Cache-Control" = "public, max-age=60, must-revalidate";
            }
          ];
        }
      ];

    served-domains =
      { cluster, ... }:
      let
        s = cluster.settings.kubernetes.services.web.static-sites;
      in
      lib.optional (s.den.live || s.gen-status.live || s.homepageRedirect) (
        cluster.servedDomains {
          services =
            lib.optional s.den.live "den-docs-mirror"
            ++ lib.optionals s.gen-status.live ([ "gen-status" ] ++ genStatusAliases)
            ++ lib.optional s.homepageRedirect "homepage";
        }
      );

    age-secrets =
      { environment, ... }:
      {
        age.secrets =
          publisherAgeSecrets environment "gen-status" // publisherAgeSecrets environment "den-docs";
      };

    k8s-manifests =
      { config, cluster, ... }:
      let
        s = cluster.settings.kubernetes.services.web.static-sites;
        homepage = cluster.domainFor "homepage";
      in
      {
        # The publisher key the GarageKey imports (its default key names).
        applications.sites.resources = {
          secrets.${publisherSecret "gen-status"}.stringData = publisherStringData config "gen-status";
          secrets.${publisherSecret "den-docs"}.stringData = publisherStringData config "den-docs";

          httpRoutes = lib.optionalAttrs s.homepageRedirect {
            homepage-to-dash.spec = {
              hostnames = [ homepage ];
              parentRefs = [
                {
                  name = "default-gateway";
                  namespace = "gateways";
                  sectionName = "${cluster.resourceForDomain homepage}-https";
                }
              ];
              rules = [
                {
                  name = "to-dash";
                  filters = [
                    {
                      type = "RequestRedirect";
                      requestRedirect = {
                        hostname = cluster.domainFor "dash";
                        scheme = "https";
                        statusCode = 301;
                      };
                    }
                  ];
                }
              ];
            };
          };
        };
      };
  };
}
