# The den docs mirror's publisher credentials (den.<domain>, the den docs preview) on a
# host that publishes it (docs/static-sites-to-garage.md; the mechanism is
# _site-publisher.nix):
#
#   /run/agenix/den-docs-publish-env
#     AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_DEFAULT_REGION=garage,
#     DEN_DOCS_S3_ENDPOINT=https://s3.<domain>, DEN_DOCS_BUCKET
#
# The key can write only the den docs bucket (kubernetes/services/web/static-sites.nix).
{ den, rootPath, ... }:
{
  den.aspects.services.web.den-docs-publisher = import ./_site-publisher.nix {
    name = "den-docs";
    service = "den-docs-mirror";
    prefix = "DEN_DOCS";
    inherit den rootPath;
  };
}
