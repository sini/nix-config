# A self-hosted GitHub Actions runner on a macOS host for one repository's macOS jobs
# (owner, 2026-12-21: xmsg's hosted macos-latest jobs go unacquired; "Self-hosted on patch").
#
# The Linux runners' model (services/ci/github-runners.nix), on nix-darwin:
#   - ephemeral: a fresh registration for every job, minted from the same owner PAT
#     (agenix, rekeyed for this host; inert where the environment has no token source);
#   - the unprivileged `_github-runner` user nix-darwin creates: no access to the owner's
#     0750 home, keychain, SSH keys, agent state or ~/.claude; no sudo;
#   - one runner, at Background QoS with Nice and low-priority I/O, so CI yields to the
#     owner's own work; it takes no sleep assertion (jobs queue while the Mac sleeps);
#   - the work directory on its own APFS volume with a quota (`quotaGB`), wiped by the
#     module on every service start; the store side is bounded by min-free/max-free below.
#
# Fork safety is the repository's: "require approval for all external contributors", and
# every self-hosted job gated to the repo's own events (see the Linux aspect's header).
{ lib, ... }:
{
  den.aspects.services.ci.github-runner-macos = {
    settings = {
      repo = lib.mkOption {
        type = lib.types.str;
        default = "sini/xmsg";
        description = "The repository (owner/name) this host's runner serves.";
      };
      label = lib.mkOption {
        type = lib.types.str;
        default = "xmsg-patch";
        description = "The label (beside self-hosted, macOS, ARM64) the repository's macOS jobs target.";
      };
      quotaGB = lib.mkOption {
        type = lib.types.ints.positive;
        default = 15;
        description = "Quota of the APFS volume holding the runner's work directory.";
      };
      minFreeGB = lib.mkOption {
        type = lib.types.ints.positive;
        default = 20;
        description = "nix min-free: below this much free disk during a build, the daemon collects garbage.";
      };
      maxFreeGB = lib.mkOption {
        type = lib.types.ints.positive;
        default = 40;
        description = "nix max-free: such a collection stops once this much disk is free.";
      };
    };

    age-secrets =
      { environment, ... }:
      let
        rekeyFile = environment.secretPath + "/github-runners/token.age";
      in
      {
        age.secrets = lib.optionalAttrs (builtins.pathExists rekeyFile) {
          github-runners-token = {
            inherit rekeyFile;
            owner = "_github-runner";
          };
        };
      };

    darwin =
      {
        config,
        host,
        pkgs,
        ...
      }:
      let
        s = host.settings.services.ci.github-runner-macos;
        haveToken = config.age.secrets ? github-runners-token;
        name = "${host.name}-${baseNameOf s.repo}";
        volume = "GHRunner";
        workDir = "/Volumes/${volume}/work";
        gib = n: n * 1024 * 1024 * 1024;
        rustupHome = "/var/lib/github-runners/rustup";
      in
      lib.mkIf haveToken {
        # The store side of the disk bound: during a build, collect garbage when free space
        # falls below min-free, until max-free is free (outside builds the weekly GC runs).
        nix.settings = {
          min-free = lib.mkForce (gib s.minFreeGB);
          max-free = lib.mkForce (gib s.maxFreeGB);
        };

        # The work directory's own APFS volume, with a quota, created once.
        system.activationScripts.postActivation.text = ''
          if [ ! -d /Volumes/${volume} ]; then
            container=$(/usr/sbin/diskutil info -plist / | /usr/bin/plutil -extract APFSContainerReference raw -)
            /usr/sbin/diskutil apfs addVolume "$container" APFS ${volume} -quota ${toString s.quotaGB}g
          fi
          mkdir -p ${workDir} ${rustupHome}
          chown _github-runner:_github-runner ${workDir} ${rustupHome}
          chmod 0750 ${workDir} ${rustupHome}
        '';

        services.github-runners.${name} = {
          enable = true;
          url = "https://github.com/${s.repo}";
          tokenFile = config.age.secrets.github-runners-token.path;
          ephemeral = true;
          replace = true;
          inherit name workDir;
          extraLabels = [ s.label ];
          # rustup for jobs that pin a toolchain the hosted image ships (xmsg's native-tests).
          extraPackages = [
            config.nix.package
            pkgs.git
            pkgs.rustup
          ];
          # HOME is the state directory, wiped before every ephemeral job; keep the
          # toolchains beside it so they download once.
          extraEnvironment.RUSTUP_HOME = rustupHome;
          serviceOverrides = {
            # The module sets Interactive; Background is the lowest-priority QoS class.
            ProcessType = lib.mkForce "Background";
            Nice = 10;
            LowPriorityIO = true;
            LowPriorityBackgroundIO = true;
          };
        };
      };
  };
}
