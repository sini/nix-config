# The gen-status publisher's credentials, on every dev host (roles.dev), so
# den-ag-design can publish from any of them (docs/static-sites-to-garage.md; the
# mechanism is _site-publisher.nix):
#
#   /run/agenix/gen-status-publish-env
#     AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_DEFAULT_REGION=garage,
#     GEN_STATUS_S3_ENDPOINT=https://s3.<domain>, GEN_STATUS_BUCKET
#
# den-ag-design's `publish-gen-status` sources it and runs `aws s3 sync`. The key
# can write only the gen-status bucket. The publish scripts find aws, and chromium
# for the check after a publish, on the system PATH.
{ den, rootPath, ... }:
{
  den.aspects.services.web.gen-status-publisher =
    import ./_site-publisher.nix {
      name = "gen-status";
      service = "gen-status";
      prefix = "GEN_STATUS";
      inherit den rootPath;
    }
    // {
      nixos =
        { pkgs, ... }:
        {
          environment.systemPackages = [
            pkgs.awscli2
            pkgs.chromium
          ];
        };
    };
}
