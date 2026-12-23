# A static site's publisher credentials on a host that publishes it
# (docs/static-sites-to-garage.md). The host becomes a recipient of the same two age
# secrets the cluster's site GarageKey imports (kubernetes/services/web/static-sites.nix),
# and gets them as one env file, readable only by the system owner:
#
#   /run/agenix/<name>-publish-env
#     AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_DEFAULT_REGION=garage,
#     <PREFIX>_S3_ENDPOINT=https://s3.<domain>, <PREFIX>_BUCKET
#
# The publisher sources it and runs `aws s3 sync`. The key can write only its bucket.
{
  # The site's name: the secrets' directory and file prefix (<name>-publisher, …).
  name,
  # The environment service whose domain is the bucket (environments/prod.nix).
  service ? null,
  # Or the bucket itself (an apex site's domain).
  bucket ? null,
  # The env-variable prefix for the endpoint and bucket (GEN_STATUS, DEN_DOCS, …).
  prefix,
  den,
  rootPath,
}:
let
  # The cluster and its secrets are the prod environment's, whatever this host's.
  prodEnv = den.environments.prod;
  dir = rootPath + "/.secrets/env/prod/${name}-publisher";
in
{
  age-secrets =
    { config, host, ... }:
    {
      age.secrets = {
        # The same rekeyFiles and generators as the cluster's, so agenix-rekey gives
        # this host the same values.
        "${name}-publisher-key-id" = {
          rekeyFile = dir + "/key-id.age";
          generator.script = "garage-key-id";
        };
        "${name}-publisher-secret-key" = {
          rekeyFile = dir + "/secret-key.age";
          generator.script = "garage-secret-key";
        };
        "${name}-publish-env" = {
          rekeyFile = host.secretPath + "/${name}-publish-env.age";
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
            ${prefix}_BUCKET=${if bucket != null then bucket else prodEnv.getDomainFor service}
          '';
          owner = host.system-owner;
          mode = "0400";
        };
      };
    };
}
