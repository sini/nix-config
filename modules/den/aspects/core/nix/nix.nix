{ lib, ... }:
{
  den.aspects.core.nix = {
    # A host's build parallelism budget (the bgp pattern: the aspect declares, the host file sets).
    # Memory scales with max-jobs × cores, not with either alone: two link-heavy builds (a kernel
    # and chromium) each fanning out to every core is what pushes a host OOM, so a large host
    # keeps the product near its core count rather than at its square.
    settings = {
      maxJobs = lib.mkOption {
        type = lib.types.either lib.types.ints.positive (lib.types.enum [ "auto" ]);
        default = "auto";
        description = "Concurrent builds this host runs (nix max-jobs)";
      };
      cores = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 0;
        description = "Cores each build may use (nix cores; 0 = all)";
      };
      # A share of PHYSICAL RAM, not of what is free: a host whose own workload (a Kubernetes node's
      # pods) already holds most of its memory needs a smaller slice, or the slice's bound sits
      # above what the host can give.
      daemonMemoryHigh = lib.mkOption {
        type = lib.types.str;
        default = "60%";
        description = "nix-daemon.slice MemoryHigh (reclaim throttle)";
      };
      daemonMemoryMax = lib.mkOption {
        type = lib.types.str;
        default = "85%";
        description = "nix-daemon.slice MemoryMax (one build fails past it)";
      };
      # The user sessions' counterpart, per user (the user-.slice template): a ceiling below
      # physical RAM keeps system services and nix-daemon headroom in a global OOM, which
      # otherwise picks the daemon's slice (bitstream, 2026-12-04). null leaves it unbounded.
      userMemoryHigh = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "75%";
        description = "Each user's user-<uid>.slice MemoryHigh (reclaim throttle); null for none";
      };
      userMemoryMax = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "85%";
        description = "Each user's user-<uid>.slice MemoryMax (its largest processes are OOM-killed past it); null for none";
      };
      # Garbage collection schedule (owner, 2026-12-06: weekly on Sundays).
      gcDates = lib.mkOption {
        type = lib.types.str;
        default = "Sun 05:00";
        example = "daily";
        description = "NixOS nix.gc.dates: when the store is collected (systemd OnCalendar).";
      };
      gcInterval = lib.mkOption {
        type = lib.types.attrsOf lib.types.int;
        default = {
          Weekday = 0;
          Hour = 5;
          Minute = 0;
        };
        description = "nix-darwin nix.gc.interval: when the store is collected (launchd calendar; Weekday 0 = Sunday).";
      };
      gcLock = lib.mkOption {
        type = lib.types.strMatching "(/[A-Za-z0-9._-]+)+";
        default = "/var/db/nix-gc.lock";
        description = "On macOS, the file whose lock a store collection holds for as long as it runs; a CI job waits for it before its first step.";
      };
      gcBuildWaitMinutes = lib.mkOption {
        type = lib.types.ints.positive;
        default = 180;
        description = "How long a collection waits for running builds (on macOS, CI jobs) to finish before skipping that run.";
      };
    };

    os =
      { host, ... }:
      {
        nix = {
          nixPath = [ "nixpkgs=flake:nixpkgs" ];
          settings = {
            experimental-features = [
              "auto-allocate-uids"
              "cgroups"
              "flakes"
              "nix-command"
              "pipe-operators"
            ];

            allow-import-from-derivation = true;
            max-jobs = host.settings.core.nix.maxJobs;
            inherit (host.settings.core.nix) cores;
            use-xdg-base-directories = true;
            http-connections = 128;
            max-substitution-jobs = 128;
            log-lines = 25;
            min-free = 128000000;
            max-free = 1000000000;
            auto-optimise-store = true;
            warn-dirty = false;
            keep-outputs = true;
            keep-derivations = true;

            substituters = [
              "https://cache.nixos.org/"
              "https://nix-community.cachix.org"
              "https://numtide.cachix.org"
              "https://cache.numtide.com"
              # What our CI builds (kubernetes/services/dev/attic.nix): public-read.
              "https://attic.json64.dev/ci"
            ];

            trusted-public-keys = [
              "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
              "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
              "numtide.cachix.org-1:2ps1kLBUWjxIneOy1Ik6cQjb41X0iXVXeHigGmycPPE="
              "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
              "ci:1i+3fr0BNdABCWGG0CGUpcvzWCLpnx7/EuEQujmowmg="
            ];

            connect-timeout = 5;
            builders-use-substitutes = true;
            sandbox = "relaxed";
            fallback = true;
          };

          gc = {
            automatic = true;
            options = "--delete-older-than 8d";
          };
        };
      };

    darwin =
      {
        config,
        host,
        lib,
        pkgs,
        ...
      }:
      let
        collect = "${config.nix.package}/bin/nix-collect-garbage ${config.nix.gc.options}";
        # The lock comes before the look for a job, and a job's worker exists before it asks for
        # the lock (github-runner-macos.nix), so one always sees the other. It sits on a file
        # descriptor the collector inherits: however its parents end, it lasts as long as the
        # collector does and no longer. sudo closes descriptors, so it is taken behind sudo.
        lockedCollect = pkgs.writeShellScript "nix-gc-locked" ''
          lock=${host.settings.core.nix.gcLock}
          [ -r "$lock" ] || { echo "no lock file $lock; not collecting"; exit 1; }
          n=0
          until exec 9< "$lock" && /usr/bin/lockf -s -t 0 9 && ! /usr/bin/pgrep -x Runner.Worker > /dev/null; do
            exec 9<&-
            n=$((n + 1))
            if [ "$n" -gt ${toString host.settings.core.nix.gcBuildWaitMinutes} ]; then
              echo "a CI job or another collection is still running; skipping this run"
              exit 75
            fi
            /bin/sleep 60
          done
          # Straight to the log: the wait before this can last hours, and the caller logs last.
          echo "$(/bin/date): lock held, collecting" >> /var/log/nix-gc.log
          # Not through the daemon: the process that deletes must be the one holding the lock.
          export NIX_REMOTE=local
          exec /usr/sbin/taskpolicy -b ${collect}
        '';
        hostKey = lib.removeSuffix "\n" (builtins.readFile host.public_key);
        user = config.system.primaryUser;
      in
      {
        nix.settings = {
          # trusted-users (root-equivalent nix power) stays admin-only; allowed-users
          # (mere daemon access) covers every local login user. See the nixos arm.
          trusted-users = [
            "root"
            "@admin"
          ];
          allowed-users = [ "*" ];
          # shortcut: macOS caps a compiled sandbox profile at 64 KiB and Nix lists every
          # input's closure in it (NixOS/nix#4119), so derivations that aggregate the
          # user's packages (home-manager-path, user-environment, etc, …) cannot start
          # sandboxed. Nix 2.34.8 hid this behind a bug (an empty allow form, i.e. no
          # sandbox) that 2.34.9 fixed. Off on darwin until that is solved; NixOS keeps
          # relaxed. Tracked in ~/TODO.md.
          sandbox = lib.mkForce false;
          # Deduplication hard-links every store file into /nix/store/.links. macOS then checks a
          # store program's signature under that name and lists the whole directory (75 MB on
          # patch): syspolicyd read 30 MB/s without pause and CI rebuilds took 4-7 min, not 1
          # (2026-12-28). Nix lists it too, for every connection that adds a path.
          auto-optimise-store = lib.mkForce false;
        };
        nix.gc.interval = host.settings.core.nix.gcInterval;

        # macOS lets only a process with App Management or Full Disk Access delete an .app
        # bundle. A launchd job has neither, and the collector stops at the first refusal (exit
        # 1, 2026-12-27), so the store only grew. sshd's sessions have Full Disk Access, so the
        # job collects through a loopback login with the host key, which only root can read and
        # which can run nothing but the collection. It runs at background priority: the first
        # full collection at normal priority preceded a WindowServer watchdog panic (2026-12-28).
        users.users.${user}.openssh.authorizedKeys.keys = lib.mkIf config.nix.gc.automatic [
          ''command="/usr/bin/sudo -n ${lockedCollect}",restrict,from="127.0.0.1" ${hostKey}''
        ];
        # Created once and never replaced: a lock belongs to the file, not to its name.
        system.activationScripts.preActivation.text = ''
          [ -e ${host.settings.core.nix.gcLock} ] || /usr/bin/install -m 0444 -o root -g wheel /dev/null ${host.settings.core.nix.gcLock}
        '';
        launchd.daemons.nix-gc = lib.mkIf config.nix.gc.automatic {
          command = lib.mkForce (
            toString (
              pkgs.writeShellScript "nix-gc-loopback" ''
                echo "$(/bin/date): start (waits for CI jobs)"
                out=$(/usr/bin/ssh -n -F none -i /etc/ssh/ssh_host_ed25519_key \
                  -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes \
                  -o UserKnownHostsFile=${pkgs.writeText "loopback-known-hosts" "127.0.0.1 ${hostKey}\n"} \
                  ${user}@127.0.0.1 collect 2>&1)
                rc=$?
                printf '%s\n' "$out" | /usr/bin/tail -n 20
                echo "$(/bin/date): exit $rc"
                exit "$rc"
              ''
            )
          );
          serviceConfig.StandardOutPath = "/var/log/nix-gc.log";
          serviceConfig.StandardErrorPath = "/var/log/nix-gc.log";
        };
      };

    nixos =
      {
        config,
        lib,
        host,
        pkgs,
        ...
      }:
      {
        # A host that stopped hosting microvm guests loses the sweep with the host module, so
        # the persistent-store guests' root sets go here (docs/microvm-persistent-store.md
        # §2.4). Not in a guest: a guest never holds them.
        systemd.tmpfiles.rules = lib.mkIf (
          !(config.microvm.host.enable or false) && !(config.microvm.guest.enable or false)
        ) [ "R ${(import ../../virtualization/_persistent-store.nix { inherit lib; }).rootsDir}" ];

        nix = {
          settings = {
            # trusted-users grants root-equivalent nix power (override settings,
            # add substituters, import untrusted store paths) — admins only.
            trusted-users = [
              "root"
              "@wheel"
            ];
            # allowed-users only gates who may connect to the daemon; every local
            # login user needs it (HM activation, nix-shell). It is NOT a privilege
            # boundary, so it must not track wheel — decoupled from sudo like login.
            # With mutableUsers = false, local accounts are exactly the resolved
            # registry users, so "*" is precisely the login set.
            allowed-users = [ "*" ];
            # One cgroup per build under nix-daemon.slice, so the slice's MemoryMax and oomd's
            # pressure kill take a whole build out cleanly rather than its largest process (a
            # linker, a substitution, or the daemon itself).
            use-cgroups = true;
          };

          gc.dates = host.settings.core.nix.gcDates;
          daemonCPUSchedPolicy = lib.mkDefault "batch";
          daemonIOSchedClass = lib.mkDefault "idle";
          daemonIOSchedPriority = lib.mkDefault 7;
        };

        # OOM prevention: separate slice for nix-daemon
        systemd = {
          slices."nix-daemon".sliceConfig = {
            ManagedOOMMemoryPressure = "kill";
            ManagedOOMMemoryPressureLimit = "50%";
            # A pressure policy alone only reacts once the host is already
            # struggling, and it cannot act at all while the kernel still sees
            # swap to hand out. These are the standing bound: High throttles the
            # slice into reclaim, Max fails one build rather than letting the
            # builds take the machine with them. systemd resolves both against
            # physical RAM; a host with its own heavy workload sets smaller shares.
            MemoryHigh = host.settings.core.nix.daemonMemoryHigh;
            MemoryMax = host.settings.core.nix.daemonMemoryMax;
          };
          services."nix-daemon" = {
            serviceConfig = {
              Slice = "nix-daemon.slice";
              # Below the user manager's default 200, so a global OOM takes a user
              # workload (an eval, a session) first; above 0, so builds, which inherit it,
              # still go before system services. At 250 the kernel took the daemon itself
              # and every respawn (bitstream, 2026-12-04).
              OOMScoreAdjust = lib.mkDefault 100;
              Restart = "on-failure";
              RestartSec = 2;
            };
            # A kill storm must not leave the daemon and its socket failed for good.
            unitConfig.StartLimitIntervalSec = 0;
          };
          slices."user-" =
            let
              n = host.settings.core.nix;
            in
            lib.mkIf (n.userMemoryHigh != null || n.userMemoryMax != null) {
              overrideStrategy = "asDropin";
              sliceConfig =
                lib.optionalAttrs (n.userMemoryHigh != null) { MemoryHigh = n.userMemoryHigh; }
                // lib.optionalAttrs (n.userMemoryMax != null) { MemoryMax = n.userMemoryMax; };
            };
          services.nix-gc.serviceConfig = {
            CPUSchedulingPolicy = "batch";
            IOSchedulingClass = "idle";
            IOSchedulingPriority = 7;
            # Never collect under a running build: the GC can delete a remote build's
            # just-copied inputs before the build roots them (seen on cortex, 2026-12-06).
            # Each build has its own cgroup beside the daemon's (use-cgroups), so wait up to
            # gcBuildWaitMinutes for none to be busy; if builds are still running, skip this run.
            ExecCondition = "${pkgs.writeShellScript "nix-gc-no-active-builds" ''
              cg=/sys/fs/cgroup$(${pkgs.systemd}/bin/systemctl show nix-daemon.service -p ControlGroup --value)
              busy() {
                # A remote-build session copying inputs ahead of its build has no build
                # cgroup yet; its nix-store --serve runs as nix-remote-build.
                ${pkgs.procps}/bin/pgrep -u nix-remote-build -x nix-store >/dev/null 2>&1 && return 0
                for d in "$cg"/*/; do
                  [ "$(basename "$d")" = nix-daemon ] && continue
                  # cgroupfs files report size 0, so read the member list itself.
                  [ -n "$(<"$d/cgroup.procs")" ] && return 0
                done
                return 1
              }
              for _ in $(${pkgs.coreutils}/bin/seq ${toString host.settings.core.nix.gcBuildWaitMinutes}); do
                busy || exit 0
                ${pkgs.coreutils}/bin/sleep 60
              done
              echo "nix-gc: builds still running after ${toString host.settings.core.nix.gcBuildWaitMinutes} min; skipping this run" >&2
              exit 1
            ''}";
            TimeoutStartSec = "${toString (host.settings.core.nix.gcBuildWaitMinutes + 10)}min";
          };
        };
      };
  };
}
