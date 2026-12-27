# Canonical secretsConfig option — single source of truth for master
# identity paths used by agenix, nixidy, and sops-config.
{
  lib,
  rootPath,
  ...
}:
let
  inherit (lib) mkOption types;
in
{
  options.den.secretsConfig = {
    masterIdentities = mkOption {
      type = types.listOf types.path;
      description = "Age master identity public key paths for agenix-rekey";
      # Consumers hand these to rage as strings (agenix-rekey's apps, cluster-age, the sops
      # config). A path inside the flake source interpolates to a store path Nix never
      # writes (the source is evaluated in place), so rage finds no file; copy each one to
      # a real store path once, here, for every consumer.
      apply = map (
        p:
        builtins.path {
          path = p;
          name = baseNameOf p;
        }
      );
    };
  };

  config.den.secretsConfig = {
    masterIdentities = [
      (rootPath + "/.secrets/pub/master.pub")
      (rootPath + "/.secrets/pub/master-clone1.pub")
      (rootPath + "/.secrets/pub/master-clone2.pub")
    ];
  };
}
