# The gen-framework.com publisher's credentials on a host that publishes the Gen docs
# preview (owner, 2026-12-23; the mechanism is _site-publisher.nix):
#
#   /run/agenix/site-gen-framework-com-publish-env
#     AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_DEFAULT_REGION=garage,
#     GEN_FRAMEWORK_S3_ENDPOINT=https://s3.<domain>, GEN_FRAMEWORK_BUCKET=gen-framework.com
#
# The key is the apex site's own (garage/sites.nix) and can write only its bucket.
{ den, rootPath, ... }:
{
  den.aspects.services.web.gen-framework-publisher = import ./_site-publisher.nix {
    name = "site-gen-framework-com";
    bucket = "gen-framework.com";
    prefix = "GEN_FRAMEWORK";
    inherit den rootPath;
  };
}
