# The publishing keys of every static site, on each host that takes roles.dev, so any of
# them can publish any site (docs/static-sites-to-garage.md). Per site, one env file
# readable only by the system owner:
#
#   /run/agenix/<name>-publish-env
#     AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_DEFAULT_REGION=garage,
#     <PREFIX>_S3_ENDPOINT=https://s3.<domain>, <PREFIX>_BUCKET
#
# A publisher sources it and runs `aws s3 sync`; each key can write only its own bucket.
# It is the key the cluster's GarageKey imports (kubernetes/services/web/static-sites.nix,
# storage/garage/sites.nix), from the same two age secrets.
{
  den,
  lib,
  rootPath,
  ...
}:
let
  # The cluster and its secrets are the prod environment's, whatever this host's.
  prodEnv = den.environments.prod;

  slug = lib.replaceStrings [ "." ] [ "-" ];

  # Every domain with a landing bucket of its own (web.landing, den/domains).
  apexDomains = lib.attrNames (
    lib.filterAttrs (_: d: lib.any (i: (i.name or null) == "web.landing") d.includes) den.domains
  );

  sites = {
    gen-status = {
      prefix = "GEN_STATUS";
      bucket = prodEnv.getDomainFor "gen-status";
    };
    den-docs = {
      prefix = "DEN_DOCS";
      bucket = prodEnv.getDomainFor "den-docs-mirror";
    };
  }
  // lib.listToAttrs (
    map (
      domain:
      lib.nameValuePair "site-${slug domain}" {
        # The Gen docs publisher reads the shorter name.
        prefix =
          if domain == "gen-framework.com" then
            "GEN_FRAMEWORK"
          else
            lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] (slug domain));
        bucket = domain;
      }
    ) apexDomains
  );
in
{
  den.aspects.services.web.site-publishers = {
    age-secrets =
      { config, host, ... }:
      {
        age.secrets = lib.concatMapAttrs (
          name:
          { prefix, bucket }:
          let
            dir = rootPath + "/.secrets/env/prod/${name}-publisher";
          in
          {
            # The cluster's rekeyFiles and generators. Intermediary: only the env file
            # made from them reaches the host.
            "${name}-publisher-key-id" = {
              rekeyFile = dir + "/key-id.age";
              generator.script = "garage-key-id";
              intermediary = true;
            };
            "${name}-publisher-secret-key" = {
              rekeyFile = dir + "/secret-key.age";
              generator.script = "garage-secret-key";
              intermediary = true;
            };
            "${name}-publish-env" = {
              rekeyFile = dir + "/publish-env.age";
              generator.dependencies = [
                config.age.secrets."${name}-publisher-key-id"
                config.age.secrets."${name}-publisher-secret-key"
              ];
              generator.script = "template-file";
              settings.template = ''
                AWS_ACCESS_KEY_ID=%${name}-publisher-key-id%
                AWS_SECRET_ACCESS_KEY=%${name}-publisher-secret-key%
                AWS_DEFAULT_REGION=garage
                ${prefix}_S3_ENDPOINT=https://${prodEnv.getDomainFor "garage-s3"}
                ${prefix}_BUCKET=${bucket}
              '';
              owner = host.system-owner;
              mode = "0400";
            };
          }
        ) sites;
      };

    # aws for every publisher; chromium for gen-status's check after a publish.
    os =
      { pkgs, ... }:
      {
        environment.systemPackages = [ pkgs.awscli2 ];
      };
    nixos =
      { pkgs, ... }:
      {
        environment.systemPackages = [ pkgs.chromium ];
      };
  };
}
