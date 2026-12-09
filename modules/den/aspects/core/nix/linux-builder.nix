# aarch64-linux build VM on Darwin, so this Mac can build Linux closures for the
# fleet locally instead of relying solely on remote builders.
{
  den.aspects.core.nix.linux-builder = {
    darwin =
      { config, ... }:
      let
        maxJobs = 6;
      in
      {
        nix = {
          distributedBuilds = true;

          # nix.linux-builder registers the VM as a build machine itself, with its ssh
          # key and host key. A second hand-written entry has neither, and a build sent
          # to it waits on a connection that cannot authenticate.
          linux-builder = {
            enable = true;
            inherit maxJobs;
            ephemeral = true;
            systems = [ "aarch64-linux" ];
            supportedFeatures = [ "kvm" ];
            config.virtualisation = {
              cores = config.nix.linux-builder.maxJobs;
              darwin-builder = {
                diskSize = 30 * 1024;
                memorySize = 8 * 1024;
              };
            };
          };

          settings.builders-use-substitutes = true;
        };

        launchd.daemons.linux-builder.serviceConfig = {
          StandardOutPath = "/var/log/darwin-builder.log";
          StandardErrorPath = "/var/log/darwin-builder.log";
        };
      };
  };
}
