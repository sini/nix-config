# xmsg-executor (github:sini/xmsg, extensions/executor) for the owner's own sessions:
# they launch Codex teammates through it the way Claude Code launches subagents
# (xmsg-lywe.7). Included only where the pilot runs (cortex's sini).
#
# The RuntimeConfig follows xmsg's docs/reference/executor-contracts.mdx:
#   - owner_trust = true: serve attests same-UID callers itself (principal `owner`) and
#     derives adapter qualification from the configured templates and pins;
#   - the owner-selected UNSAFE profile with Codex's `agent-full-access` mode: teammates
#     run unattended, like the owner's manual full access (owner ruling, 2026-12-03);
#   - one Codex default (pin codex-acp-v1: codex-acp 2.7.0 over codex 0.169.1), its
#     adapter and native executables pinned by sha256 at build time;
#   - a bus section on this node's daemon sockets, and one workspace: a dedicated clone
#     of sini/xmsg owned by this service (never the owner's shared checkout, which the
#     executor's cleared-env git sees as dirty and whose HEAD moves under it), worked
#     under ~/xmsg-teams.
# The clone is only ever fetched: ExecStartPre fetches on each start and a timer every
# 5 minutes, since a dispatch names its own base (current origin/main) and that commit
# must be present. Its HEAD is never moved after the clone is made. The configured
# base_revision is only the default; it is recorded once, when the clone is made, and
# never rewritten (rewriting it at the same control.revision leaves the journal's copy
# stale). A change to the workspace or any other control-plane value bumps
# control.revision.
# Values only known at start (the runtime dir, the daemon's socket paths) are filled in
# by the ExecStartPre step, which also creates the private credential files once and
# installs the config at mode 0600 (serve refuses anything else). check-config must
# then print "configuration valid; owner trust enabled".
#
# KillMode=process: teammates outlive a serve restart; serve reconciles them on start.
{
  den.aspects.applications.dev.ai.agents.xmsg-executor = {
    homeLinux =
      {
        config,
        inputs',
        pkgs,
        ...
      }:
      let
        executor = inputs'.xmsg.packages.xmsg-executor;
        codexAcp = inputs'.llm-agents.packages.codex-acp;
        codex = inputs'.llm-agents.packages.codex;
        xmsg = config.programs.xmsg.package;
        home = config.home.homeDirectory;
        state = "${config.xdg.stateHome}/xmsg-executor";
        repository = "${state}/repos/xmsg";
        upstream = "https://github.com/sini/xmsg.git";
        git = "${pkgs.git}/bin/git";
        # The service's git sees no user config, so certificates come from the system.
        gitEnv = "GIT_SSL_CAINFO=/etc/ssl/certs/ca-certificates.crt GIT_CONFIG_GLOBAL=/dev/null";
        fetch = pkgs.writeShellScript "xmsg-executor-fetch" ''
          set -eu
          [ -d ${repository}/.git ] || exit 0
          env ${gitEnv} ${git} -C ${repository} fetch --quiet --prune origin
        '';
        approvedRoot = "${home}/xmsg-teams";

        # Codex's model as codex-acp reports it; the executor requires that readback
        # to match before prompting.
        model = {
          provider = "openai";
          name = "gpt-6.2-sol";
        };
        nativeModelId = "gpt-6.2-sol";
        nativeMode = "agent-full-access";
        unobserved = {
          state = "unknown";
          reason = "owner trust: not observed";
        };

        # Everything but the executable pins and the start-time values.
        static = {
          version = 1;
          owner_trust = true;
          control = {
            # 2: the workspace moved to the dedicated clone.
            revision = 2;
            local_host = "cortex";
            grants =
              map
                (verb: {
                  principal = "owner";
                  inherit verb;
                  target = {
                    kind = "team";
                    team_id = "owner";
                  };
                })
                [
                  "dispatch"
                  "send"
                  "interrupt"
                  "resume"
                  "stop"
                  "status"
                  "result"
                ];
            profiles = [
              {
                id = "owner-unsafe";
                revision = "1";
                project = "xmsg";
                harness = "codex";
                environment = "cortex-headless";
                mode = "unsafe";
                enabled = true;
                owner_selected = true;
              }
            ];
            defaults = [
              {
                team_id = "owner";
                profile_id = "owner-unsafe";
                # steer is not_supported under owner trust (no capability records).
                lifecycle_verbs = [
                  "send"
                  "interrupt"
                  "resume"
                  "stop"
                  "status"
                  "result"
                ];
                resolved = {
                  harness = "codex";
                  inherit model;
                  environment = {
                    id = "cortex-headless";
                    executor = "local";
                    host = "cortex";
                    backend = "headless";
                    project = "xmsg";
                    profile = "owner-unsafe";
                  };
                  profile = {
                    mode = "unsafe";
                    owner_selection_required = true;
                    protections = {
                      hard_denials = unobserved;
                      human_checkpoints = unobserved;
                    };
                  };
                  qualification = {
                    pin_id = "codex-acp-v1";
                    adapter_version = "2.7.0";
                    runtime_version = "0.169.1";
                    protocol_version = 1;
                    profile = "unsafe";
                    native_mode = nativeMode;
                    review_mode = "human_only";
                    protocol_schema = "acp-v1";
                    inherit model;
                    # Not compared under owner trust: both sides come from this file.
                    effective_config_digest = builtins.concatStringsSep "" (builtins.genList (_: "0") 64);
                  };
                  workspace = {
                    repo_identity = "xmsg";
                    base_revision = null;
                    destination_selector = "owned";
                    context_refs = [ ];
                    patch_ref = null;
                  };
                  required_capabilities = [ ];
                  # max_prompt_turns: 1..16 per the executor's turn cap.
                  budget = {
                    worker_slots = 2;
                    reviewer_slots = 0;
                    max_wall_ms = 3600000;
                    max_content_bytes = 1048576;
                    max_prompt_turns = 16;
                  };
                };
              }
            ];
          };
          programs = [
            {
              pin_id = "codex-acp-v1";
              adapter = null;
              native = null;
              arguments = [ ];
              native_mode = nativeMode;
              inherit model;
              native_model_id = nativeModelId;
            }
          ];
          workspaces = [
            {
              repo_id = "xmsg";
              inherit repository;
              approved_root = approvedRoot;
              base_revision = null;
              destination_selector = "owned";
            }
          ];
          launch_environment = {
            search_path = [
              "/etc/profiles/per-user/${config.home.username}/bin"
              "/run/current-system/sw/bin"
              "/run/wrappers/bin"
            ];
            account_home = home;
          };
          paths = {
            journal = "${state}/journal";
            runtime_root = "${state}/runtime";
            owner_credential_file = "${state}/owner-proof";
            human_credential_file = "${state}/human-proof";
          };
        };

        # The executable pins, hashed at build time from the resolved store files.
        template =
          pkgs.runCommand "xmsg-executor-config-template.json"
            {
              nativeBuildInputs = [ pkgs.jq ];
              static = builtins.toJSON static;
              passAsFile = [ "static" ];
            }
            ''
              adapter=$(readlink -f ${codexAcp}/bin/codex-acp)
              native=$(readlink -f ${codex}/bin/codex)
              jq --arg adapter "$adapter" --arg adapterSha "$(sha256sum "$adapter" | cut -c1-64)" \
                 --arg native "$native" --arg nativeSha "$(sha256sum "$native" | cut -c1-64)" \
                '.programs[0].adapter = { path: $adapter, sha256: $adapterSha }
                 | .programs[0].native = { path: $native, sha256: $nativeSha }' \
                "$staticPath" > $out
            '';

        prepare = pkgs.writeShellScript "xmsg-executor-prepare" ''
          set -eu
          umask 077
          PATH=${
            pkgs.lib.makeBinPath [
              pkgs.coreutils
              pkgs.git
              pkgs.gnused
              pkgs.jq
            ]
          }
          st=${state}
          rt="$XDG_RUNTIME_DIR/xmsg-executor"
          mkdir -p "$st/runtime" "$rt" ${approvedRoot}
          chmod 700 "$st" "$st/runtime" "$rt" ${approvedRoot}
          # A serve stopped by SIGTERM leaves its sockets behind, and the next serve
          # refuses to bind over them (invalid_configuration). No serve runs while
          # ExecStartPre does, so they are stale.
          rm -f "''${rt:?}/lifecycle.sock" "''${rt:?}/owner.sock" "''${rt:?}/human.sock"
          # 32 random bytes as 64 hex characters, no newline (32..128 bytes, owner != human).
          for f in owner-proof human-proof; do
            [ -s "$st/$f" ] || head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$st/$f"
          done
          # The dedicated clone: made once, then only fetched. Its origin/main at creation
          # is the configured default base, recorded once and never rewritten.
          if [ ! -d ${repository}/.git ]; then
            mkdir -p "$st/repos"
            chmod 700 "$st/repos"
            env ${gitEnv} git clone --quiet ${upstream} ${repository}
            git -C ${repository} rev-parse --verify origin/main > "$st/base-revision"
          else
            env ${gitEnv} git -C ${repository} fetch --quiet --prune origin \
              || echo "xmsg-executor: fetch failed; starting with the commits already present" >&2
          fi
          base=$(cat "$st/base-revision")
          case "$base" in
            *[!0-9a-f]* | "") echo "xmsg-executor: $st/base-revision is not a commit id" >&2; exit 1 ;;
          esac
          doctor=$(${xmsg}/bin/xmsg doctor 2>&1 || true)
          agent=$(printf '%s\n' "$doctor" | sed -n 's/^checked socket\.agent: //p')
          register=$(printf '%s\n' "$doctor" | sed -n 's/^checked socket\.register: //p')
          if [ ! -S "$agent" ] || [ ! -S "$register" ]; then
            echo "xmsg-executor: this node's xmsg daemon sockets were not found" >&2
            exit 1
          fi
          jq --arg rt "$rt" --arg base "$base" --arg agent "$agent" --arg register "$register" '
            .paths += {
              lifecycle_socket: ($rt + "/lifecycle.sock"),
              owner_socket: ($rt + "/owner.sock"),
              human_socket: ($rt + "/human.sock"),
              attribution_socket: ($rt + "/attribution.sock")
            }
            | .workspaces[0].base_revision = $base
            | .control.defaults[0].resolved.workspace.base_revision = $base
            | .bus = { node: "sini.cortex", register_socket: $register, agent_socket: $agent, auto_input: false }
          ' ${template} > "$st/config.json.new"
          chmod 600 "$st/config.json.new"
          mv -f "$st/config.json.new" "$st/config.json"
          ${executor}/bin/xmsg-executor check-config --config "$st/config.json"
        '';
      in
      {
        home.packages = [ executor ];

        # A dispatch's base is current origin/main, so the clone must already have it.
        systemd.user.services.xmsg-executor-fetch = {
          Unit.Description = "Fetch xmsg-executor's dedicated xmsg clone";
          Service = {
            Type = "oneshot";
            ExecStart = "${fetch}";
          };
        };
        systemd.user.timers.xmsg-executor-fetch = {
          Unit.Description = "Fetch xmsg-executor's dedicated xmsg clone every 5 minutes";
          Timer = {
            OnBootSec = "2min";
            OnUnitActiveSec = "5min";
          };
          Install.WantedBy = [ "timers.target" ];
        };

        systemd.user.services.xmsg-executor = {
          Unit = {
            Description = "xmsg-executor: owner-trust lifecycle broker for the owner's teammates";
            After = [ "xmsg.service" ];
            Wants = [ "xmsg.service" ];
          };
          Service = {
            ExecStartPre = "${prepare}";
            ExecStart = "${executor}/bin/xmsg-executor serve --config ${state}/config.json";
            KillMode = "process";
            Restart = "on-failure";
            RestartSec = 5;
          };
          Install.WantedBy = [ "default.target" ];
        };
      };
  };
}
