# A self-hosted GitHub Actions runner on a macOS host for one repository's macOS jobs
# (owner, 2026-12-21: xmsg's hosted macos-latest jobs go unacquired; "Self-hosted on patch").
#
# The Linux runners' model (services/ci/github-runners.nix), on nix-darwin:
#   - ephemeral: a fresh registration for every job, minted from the same owner PAT
#     (agenix, rekeyed for this host; inert where the environment has no token source);
#   - the unprivileged `_github-runner` user nix-darwin creates: no access to the owner's
#     0750 home, keychain, SSH keys, agent state or ~/.claude; no sudo;
#   - Standard QoS (not Background, which throttles the runner's own GitHub connection)
#     with Nice and low-priority I/O, so CI yields to the
#     owner's own work; it takes no sleep assertion (jobs queue while the Mac sleeps);
#   - the work directory and the job's caches (XDG_CACHE_HOME: xmsg's cargo target) on their
#     own APFS volume with a quota (`quotaGB`), wiped by the module on every service start; the
#     store side is bounded by min-free/max-free below.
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
      instances = lib.mkOption {
        type = lib.types.ints.positive;
        default = 1;
        description = "Runners for the repository here; the first keeps the plain name, the n-th is suffixed `-<n>`. Each has its own work directory on the quota volume.";
      };
      quotaGB = lib.mkOption {
        type = lib.types.ints.positive;
        default = 60;
        description = "Quota of the APFS volume holding every runner's work directory and caches, set when the volume is created (macOS cannot change it afterwards). Sized for a full cargo target on each of two runners: one took 23 GB (2026-12-28).";
      };
      maxJobs = lib.mkOption {
        type = lib.types.ints.positive;
        default = 2;
        description = "nix max-jobs on this host (daemon-wide): the CI jobs build through it, and the default (one per core, each using every core) let two jobs push an 8-core Mac to load 100.";
      };
      cores = lib.mkOption {
        type = lib.types.ints.positive;
        default = 4;
        description = "nix cores per build on this host (daemon-wide).";
      };
      gcWaitMinutes = lib.mkOption {
        type = lib.types.ints.positive;
        default = 60;
        description = "How long a job waits for a scheduled store collection to end before it fails.";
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
        base = "${host.name}-${baseNameOf s.repo}";
        volume = "GHRunner";
        # n = 1 keeps the original runner name and work directory.
        runners = map (n: {
          name = base + lib.optionalString (n > 1) "-${toString n}";
          workDir = "/Volumes/${volume}/work" + lib.optionalString (n > 1) "-${toString n}";
        }) (lib.range 1 s.instances);
        workDirs = lib.concatMapStringsSep " " (r: r.workDir) runners;
        # Runs in the job's worker before the first step. A non-zero exit fails the job, but its
        # `always()` steps still run, so those must not need nix.
        awaitCollection = pkgs.writeShellScript "await-nix-gc.sh" ''
          if ! exec 9< ${host.settings.core.nix.gcLock}; then
            echo "::error::no lock file ${host.settings.core.nix.gcLock} on this runner"
            exit 1
          fi
          if ! /usr/bin/lockf -s -t ${toString (s.gcWaitMinutes * 60)} 9; then
            echo "::error::a store collection still held this runner after ${toString s.gcWaitMinutes} min"
            exit 1
          fi
        '';
        gib = n: n * 1024 * 1024 * 1024;
      in
      lib.mkIf haveToken {
        # The store side of the disk bound: during a build, collect garbage when free space
        # falls below min-free, until max-free is free (outside builds the weekly GC runs).
        nix.settings = {
          # Bound the build parallelism the CI jobs can draw from the daemon (2026-12-22:
          # max-jobs 8 x every core took patch to load 103 with two jobs).
          max-jobs = lib.mkForce s.maxJobs;
          cores = lib.mkForce s.cores;
          min-free = lib.mkForce (gib s.minFreeGB);
          max-free = lib.mkForce (gib s.maxFreeGB);
        };

        # The work directory's own APFS volume, with a quota, created once.
        system.activationScripts.postActivation.text = ''
          if [ ! -d /Volumes/${volume} ]; then
            container=$(/usr/sbin/diskutil info -plist / | /usr/bin/plutil -extract APFSContainerReference raw -)
            /usr/sbin/diskutil apfs addVolume "$container" APFS ${volume} -quota ${toString s.quotaGB}g
          fi
          mkdir -p ${workDirs}
          chown _github-runner:_github-runner ${workDirs}
          chmod 0750 ${workDirs}
        '';

        services.github-runners = lib.listToAttrs (
          map (
            r:
            lib.nameValuePair r.name {
              enable = true;
              url = "https://github.com/${s.repo}";
              tokenFile = config.age.secrets.github-runners-token.path;
              ephemeral = true;
              replace = true;
              inherit (r) name workDir;
              extraLabels = [ s.label ];
              extraEnvironment = {
                XDG_CACHE_HOME = "${r.workDir}/.cache";
                ACTIONS_RUNNER_HOOK_JOB_STARTED = "${awaitCollection}";
              };
              extraPackages = [
                config.nix.package
                pkgs.git
              ];
              serviceOverrides = {
                # Not Background: macOS throttles background-QoS networking under load, and the
                # runner's own GitHub calls (job renewal, registration) then time out until
                # GitHub abandons the job (2026-12-22: 7-8 s per request at load 100 against
                # 0.15 s). Standard keeps the network; Nice and low-priority I/O still make jobs
                # yield to the owner.
                ProcessType = lib.mkForce "Standard";
                Nice = 10;
                LowPriorityIO = true;
                LowPriorityBackgroundIO = true;
                # The module restarts only after a clean exit. After a reboot the first start
                # precedes the token and the volume, fails, and left both runners down.
                KeepAlive = lib.mkForce true;
              };
            }
          ) runners
        );
      };
  };
}
