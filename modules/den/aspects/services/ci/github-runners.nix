# Self-hosted GitHub Actions runners for the owner's repositories (owner, 2026-12-04:
# "Yes, self-host Linux CI"; on uplink-dev, 2026-12-05), so Linux CI stops queuing for
# hours on GitHub's shared runners.
#
# One ephemeral runner per repository in `repos` (a fresh registration for every job),
# each a DynamicUser of nixpkgs' services.github-runners, which already sets ProtectHome,
# ProtectSystem=strict, PrivateTmp and NoNewPrivileges: a job cannot read /home or the
# host's agenix secrets. All runners share one slice capped at `memoryMax` and `cpuQuota`,
# and their nix builds go through the daemon at `maxJobs` jobs of `cores` cores, so CI
# cannot starve the host's interactive sessions.
#
# Credential: one owner-created fine-grained PAT (resource owner sini; repository access:
# exactly the repos below; permission Administration: read and write), which the module
# uses to mint a registration token per job. It is an agenix secret on this host only.
# Until that secret exists the runners are not defined, so the aspect is inert.
#
# Network: the runner unit denies private, LAN and tailnet ranges except the attic gateway
# (proven in scratch units on uplink-dev: LAN and tailnet time out; attic, github.com and
# api.github.com answer). That does NOT bound builds: the job's nix builds run in the
# daemon, and uplink-dev's daemon offloads to remote builders (bitstream, cortex), where a
# fixed-output derivation has network. Accepted residual (owner, 2026-12-05, "trusted-only
# scope"): FODs offloaded to cortex/bitstream keep LAN egress; acceptable because the runner
# only takes trusted commits (main pushes and same-repo branches; fork PRs are routed to
# GitHub-hosted runners). Revisit if forks ever use it: then add a build-user egress rule on
# every build host, or give the runner its own daemon without remote builders.
#
# Fork safety lives in each repository: "require approval for all external contributors"
# for fork PR workflows, and every self-hosted job gated to the repo's own events
# (`if: github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository`).
{ lib, ... }:
{
  den.aspects.services.ci.github-runners = {
    settings = {
      repos = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "sini/xmsg" ];
        example = [
          "sini/xmsg"
          "sini/gen"
        ];
        description = "GitHub repositories (owner/name) that each get an ephemeral runner here.";
      };
      instances = lib.mkOption {
        type = lib.types.attrsOf lib.types.ints.positive;
        default = { };
        example = {
          "sini/xmsg" = 2;
        };
        description = "Runners per repository (default 1). The first keeps the plain name; the n-th is suffixed `-<n>`. All share the slice below.";
      };
      labels = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "nix" ];
        description = "Labels added to the runners' defaults (self-hosted, Linux, X64).";
      };
      memoryMax = lib.mkOption {
        type = lib.types.str;
        default = "16G";
        description = "MemoryMax of the slice all runners and their jobs share.";
      };
      cpuQuota = lib.mkOption {
        type = lib.types.str;
        default = "800%";
        description = "CPUQuota of the slice all runners and their jobs share.";
      };
      maxJobs = lib.mkOption {
        type = lib.types.ints.positive;
        default = 4;
        description = "nix max-jobs for builds a job starts.";
      };
      cores = lib.mkOption {
        type = lib.types.ints.positive;
        default = 8;
        description = "nix cores for builds a job starts.";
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
          };
        };
      };

    nixos =
      {
        config,
        host,
        pkgs,
        ...
      }:
      let
        s = host.settings.services.ci.github-runners;
        haveToken = config.age.secrets ? github-runners-token;
        runnerName = repo: "${builtins.replaceStrings [ "/" ] [ "-" ] repo}";
        # Every (repo, n) runner: n = 1 keeps the original unit and registration names.
        runners = lib.concatMap (
          repo:
          map (n: {
            inherit repo;
            name = runnerName repo + lib.optionalString (n > 1) "-${toString n}";
          }) (lib.range 1 (s.instances.${repo} or 1))
        ) s.repos;
      in
      lib.mkIf haveToken {
        systemd.slices.github-runners.sliceConfig = {
          MemoryMax = s.memoryMax;
          CPUQuota = s.cpuQuota;
        };

        # Never stop retrying: a burst of failed registrations must not park the unit.
        systemd.services = lib.listToAttrs (
          map (
            r: lib.nameValuePair "github-runner-${r.name}" { unitConfig.StartLimitIntervalSec = 0; }
          ) runners
        );

        services.github-runners = lib.listToAttrs (
          map (
            r:
            lib.nameValuePair r.name {
              enable = true;
              url = "https://github.com/${r.repo}";
              tokenFile = config.age.secrets.github-runners-token.path;
              ephemeral = true;
              replace = true;
              name = "${host.name}-${r.name}";
              extraLabels = s.labels;
              extraPackages = [
                config.nix.package
                pkgs.git
              ];
              extraEnvironment.NIX_CONFIG = ''
                max-jobs = ${toString s.maxJobs}
                cores = ${toString s.cores}
              '';
              serviceOverrides = {
                Slice = "github-runners.slice";
                # nixpkgs restarts an ephemeral runner only on success (after each job), so
                # one failed start, e.g. a GitHub registration that hangs past the start
                # timeout (2026-12-07), left the runner down for good. Retry every failure,
                # and give registration longer than systemd's default 90 s.
                Restart = lib.mkForce "always";
                RestartSec = "10s";
                TimeoutStartSec = "5min";
                # Checkouts get 0644/0755 like GitHub's hosted runners (the default umask
                # leaves them group-writable, which mode-exact CI checks reject).
                UMask = "0022";
                # Jobs reach the internet but not the LAN or tailnet; the attic cache is the
                # gateway address. Loopback stays open (resolved's stub, the daemon socket).
                # Builds run in the nix daemon, outside this unit (see the header).
                IPAddressDeny = [
                  "10.0.0.0/8"
                  "172.16.0.0/12"
                  "192.168.0.0/16"
                  "100.64.0.0/10"
                  "fc00::/7"
                  "fe80::/10"
                ];
                IPAddressAllow = [
                  "10.11.0.1/32"
                  "127.0.0.0/8"
                  "::1/128"
                ];
              };
            }
          ) runners
        );
      };
  };
}
