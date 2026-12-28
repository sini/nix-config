# claude-code config: a read-only declarative settings.json (seeded from cortex's
# canonical ~/.claude/settings.json) and the four-bucket ~/.claude state map that
# replaces the old blanket `persistHome [".claude"]`.
#
# The buckets:
#   - replicated (replicate.nix): memory + projects — Syncthing-synced AND
#     persisted below (stable storage so a home wipe doesn't re-pull from peers).
#   - generated (here): settings.json — a nix store symlink, identical on every
#     host. CC cannot mutate it at runtime; change config HERE, not in the TUI.
#   - persistHome: mutable local state worth keeping across a home wipe (/persist).
#   - cacheHome: regenerable scratch (/cache, separate dataset, not backed up).
#
# Switching blanket -> per-entry reuses the same /persist/.../.claude/* paths, so
# existing data is preserved; an entry omitted from every bucket is not deleted,
# only unmounted (recoverable by adding it to a bucket).
{ config, inputs, ... }:
let
  # Hosts with no nix memory cap to apply (darwin: no systemd scopes). A nix command
  # sent to one over ssh runs there, so this host's cap cannot wrap it.
  uncappedHosts = builtins.attrNames (config.flake.darwinConfigurations or { });
in
{
  # Claude Code plugin marketplaces, store-pinned: CC resolves plugins from these
  # nix-store paths instead of fetching from GitHub at runtime (consistent with the
  # read-only settings.json below). Plugin *enablement* lives in settings.enabledPlugins.
  flake-file.inputs = {
    # The built-in official marketplace, store-pinned: it backs the `installLocation` of
    # the `claude-plugins-official` entry in the generated registry below, so the four
    # official plugins resolve from the store instead of a network clone.
    claude-plugins-official = {
      url = "github:anthropics/claude-plugins-official";
      flake = false;
    };
  };

  den.aspects.applications.dev.ai.agents.claude = {
    homeLinux =
      { config, pkgs, ... }:
      {
        home.packages = [
          pkgs.socat
          pkgs.bubblewrap
          # xmsg-design's orchestrator lands a gated unit on xmsg main with this, under the
          # narrow allow-rule below (owner, 2026-12-06). Fast-forward only, enforced here and
          # by the repository's ruleset (no force push or deletion of main).
          (pkgs.writeShellApplication {
            name = "xmsg-land";
            runtimeInputs = [ pkgs.git ];
            text = ''
              if [ "$#" -ne 1 ] || ! [[ "$1" =~ ^[0-9a-f]{40}$ ]]; then
                echo "usage: xmsg-land <40-hex commit sha>" >&2
                exit 2
              fi
              sha=$1
              repo=${config.home.homeDirectory}/Documents/repos/sini/xmsg
              git -C "$repo" fetch --quiet origin main
              if ! git -C "$repo" cat-file -e "''${sha}^{commit}" 2>/dev/null; then
                echo "xmsg-land: ''${sha} is not a commit in $repo" >&2
                exit 1
              fi
              if ! git -C "$repo" merge-base --is-ancestor origin/main "''${sha}"; then
                echo "xmsg-land: ''${sha} does not fast-forward origin/main; refusing" >&2
                exit 1
              fi
              # A plain refspec: git refuses a non-fast-forward without + or --force.
              git -C "$repo" push origin "''${sha}:refs/heads/main"
            '';
          })
        ];
      };

    homeManager =
      {
        agent-extensions,
        config,
        host,
        inputs',
        lib,
        pkgs,
        user,
        ...
      }:
      let
        # Typed in schema/user.nix; `user` carries only what the user defined, so the
        # defaults are restated here, as every user.settings reader does.
        cfg = user.settings.claude or { };
        # Claude Code 2.1.339 compacts a 1M-context session at a 400k window (minus its 33k
        # buffer: ~367k), measured on blade 2026-12-10 with /context. Sessions started in a den,
        # den-ag-design, den-hoag or gen tree keep the full window instead, so their own
        # context gates (75% checkpoint due, 90% checkpoint and compact) and handoff run before any
        # compaction (owner, 2026-12-10). gated.sh's gauge reads the same variable.
        compactWindowScope = "^${config.home.homeDirectory}/(Documents/repos/(sini/(den|den-ag-design|den-hoag|gen(-[A-Za-z0-9_.-]+)?)|denful/den)|den-ag-design-teams|den-ag-design-writer)(/|$)";
        # The dispatch-parent profile: a claude started in an orchestrator project root (exactly
        # the gated projects and the xmsg design repo, by starting cwd) gets the host executor's
        # lifecycle socket in XMSG_MCP_EXECUTOR_LIFECYCLE_SOCKET, so its xmsg MCP offers the local
        # teams tools. Ordinary and content sessions start elsewhere and stay unwired. This scopes
        # tool EXPOSURE only: under owner_trust every same-UID caller of that socket is `owner`.
        # Not for a lane user: that host's executor is a pinned lane (bitstream's sini, owner team
        # only, owner-unsafe), not the fleet teams executor (xmsg-design ruling, 2026-12-14).
        laneUser = lib.elem config.home.username (
          host.settings.applications.dev.ai.mcp.xmsg.laneUsers or [ ]
        );
        # A host with a fleet executor instance beside its lane points the profile at that one.
        fleetInstance =
          host.settings.applications.dev.ai.agents.xmsg-executor.fleetInstance or {
            enable = false;
          };
        dispatchExecutor = if fleetInstance.enable then fleetInstance.name else "xmsg-executor";
        dispatchParentRoots = lib.optionals (!laneUser || fleetInstance.enable) (
          map (r: "${config.home.homeDirectory}/${r}") (
            (cfg.gatedProjects or [ ]) ++ lib.optional (cfg.xmsgDesign or null != null) cfg.xmsgDesign
          )
        );
        dispatchParentProfile = lib.optionalString (dispatchParentRoots != [ ]) ''
          if [ -z "''${XMSG_MCP_EXECUTOR_LIFECYCLE_SOCKET:-}" ] && [ -n "''${XDG_RUNTIME_DIR:-}" ] \
            && [ -S "$XDG_RUNTIME_DIR/${dispatchExecutor}/lifecycle.sock" ]; then
            case "$(realpath -m "$PWD")" in
              ${lib.concatMapStringsSep "|" (r: lib.escapeShellArg r) dispatchParentRoots})
                export XMSG_MCP_EXECUTOR_LIFECYCLE_SOCKET="$XDG_RUNTIME_DIR/${dispatchExecutor}/lifecycle.sock" ;;
            esac
          fi
        '';
        claudePackage = pkgs.symlinkJoin {
          name = "claude-code-${baseClaude.version}";
          inherit (baseClaude) version meta;
          passthru = baseClaude.passthru or { };
          paths = [ baseClaude ];
          nativeBuildInputs = [ pkgs.makeWrapper ];
          postBuild = ''
            wrapProgram "$out/bin/claude" --run '
              if [ -z "''${CLAUDE_CODE_AUTO_COMPACT_WINDOW:-}" ] \
                && printf "%s\n" "$(realpath -m "$PWD")" | ${pkgs.gnugrep}/bin/grep -Eq "${compactWindowScope}"; then
                export CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000
              fi'
          ''
          + lib.optionalString (dispatchParentProfile != "") ''
            wrapProgram "$out/bin/claude" --run ${lib.escapeShellArg dispatchParentProfile}
          '';
        };
        baseClaude = inputs'.llm-agents.packages.claude-code;
        # The nix memory cap (core.users.home-manager-shared); empty where it cannot be
        # enforced, and then its rule, guard clause and brief sentence are left out.
        nixCap = lib.concatStringsSep " " config.agents.nixEvalCap;
        capped = config.agents.nixEvalCap != [ ];
        # A command that is `ssh <uncapped host> ...` runs its nix there, where no cap exists.
        uncappedSsh = lib.concatStringsSep "|" uncappedHosts;
        # The cap is den / den-ag-design / gen law (owner, 2026-12-05): their evals are the
        # memory-heavy ones. A session is in scope by its PROJECT (the transcript's project
        # directory, which keeps the starting repo even when it works in a /tmp worktree), or
        # when the command or its cwd touches one of those repositories.
        capGuard = lib.optionalString capped ''
                    tpath=$(jq -r '.transcript_path // empty' <<<"$payload" 2>/dev/null)
                    project=$(printf '%s\n' "$tpath" | sed -nE 's|.*/\.claude/projects/([^/]+)/.*|\1|p')
                    # Codex: its session log's first record (session_meta) holds the STARTING cwd;
                    # the log is the payload's transcript_path, else found by session_id.
                    start=""
                    if [ -z "$project" ]; then
                      rollout=""
                      case $tpath in */.codex/sessions/*.jsonl) rollout=$tpath ;; esac
                      if [ -z "$rollout" ]; then
                        sid=$(jq -r '.session_id // empty' <<<"$payload" 2>/dev/null)
                        [ -n "$sid" ] && rollout=$(find "$HOME/.codex/sessions" -name "rollout-*$sid.jsonl" -print -quit 2>/dev/null)
                      fi
                      [ -n "$rollout" ] && start=$(head -n1 "$rollout" 2>/dev/null | jq -r '.payload.cwd // empty' 2>/dev/null)
                    fi
                    wcwd=$(jq -r '.workspace_cwd // empty' <<<"$payload" 2>/dev/null)
                    den_scope=0
                    printf '%s\n' "$project" | grep -Eq -- '-(den|den-ag-design|den-hoag)$|-den-ag-design-|-gen(-[A-Za-z0-9_.-]+)?$|-denful-den$' && den_scope=1
                    printf '%s %s %s %s\n' "$cmd" "$cwd" "$start" "$wcwd" | grep -Eq '/repos/(sini/(den|den-ag-design|den-hoag|gen(-[A-Za-z0-9_.-]+)?)|denful/den)([/[:space:]]|$)' && den_scope=1
                    if [ "$den_scope" = 1 ] && ! printf '%s' "$cmd" | grep -q 'MemoryMax=' \
          ${
            lib.optionalString (uncappedHosts != [ ])
              "            && ! printf '%s' \"$cmd\" | grep -Eq '^[[:space:]]*ssh([[:space:]]+-[^[:space:]]+([[:space:]]+[^-[:space:]][^[:space:]]*)?)*[[:space:]]+([^@[:space:]]+@)?(${uncappedSsh})([.][^[:space:]]*)?[[:space:]]' \\\n"
          }            && printf '%s\n' "$cmd" | grep -Eq "''${at}(nix[[:space:]]+(eval|build|flake[[:space:]]+check|develop[[:space:]].*(-c|--command)[[:space:]]+ci)|nix-unit)([[:space:]]|\$)"; then
                      refuse "Refused: run nix eval/build/flake check/nix-unit uncapped. Re-run as:
                    ${nixCap} $cmd
                    (rc 137 under the cap is a finding; never re-run it uncapped.)"
                    fi
        '';
        extensionsList = lib.flatten agent-extensions;

        skillExts = lib.filter (e: e.type or "" == "skill" || e.type or "" == "mcp") extensionsList;
        mcpExts = lib.filter (e: e.type or "" == "mcp") extensionsList;
        pluginExts = lib.filter (e: e.type or "" == "plugin") extensionsList;

        claudeSkills = lib.foldl' (
          acc: e: if (e ? skills) then acc // (lib.mapAttrs (_: src: src.outPath or src) e.skills) else acc
        ) { } skillExts;

        claudeAgents = lib.foldl' (
          acc: e: if (e ? agents) then acc // e.agents else acc
        ) { } extensionsList;

        claudeCommands = lib.foldl' (
          acc: e: if (e ? commands) then acc // e.commands else acc
        ) { } extensionsList;

        # Two transports. A server declaring `url` is remote — claude-code
        # connects over HTTP and there is no process to spawn, so `command` is
        # absent and forcing type=stdio onto it produces an entry the client
        # cannot use. Everything else is a local process. Keyed on `url` rather
        # than an explicit flag so existing stdio aspects need no change.
        claudeMcpServers = lib.foldl' (
          acc: e:
          acc
          // (lib.mapAttrs (
            _name: server:
            if server ? url then
              {
                type = server.type or "http";
                inherit (server) url;
              }
              // lib.optionalAttrs (server ? headers) { inherit (server) headers; }
              # A bearer token from a file the server names: claude-code runs
              # headersHelper at connect time, so the token never enters the store.
              // lib.optionalAttrs (server ? bearerTokenFile) {
                headersHelper = "printf '{\"Authorization\":\"Bearer %s\"}' \"$(cat \"$HOME/${lib.removePrefix "~/" server.bearerTokenFile}\")\"";
              }
            else
              {
                type = "stdio";
                inherit (server) command;
                args = server.args or [ ];
                env = server.env or { };
              }
          ) (e.mcpServers or { }))
        ) { } mcpExts;

        claudeMarketplaces = lib.foldl' (
          acc: e: acc // { ${e.marketplace.name} = e.marketplace.src; }
        ) { } pluginExts;

        claudeEnabledPlugins = lib.foldl' (
          acc: e: acc // { ${e.marketplace.pluginId} = e.marketplace.enabled or true; }
        ) { } pluginExts;

        # Projects, relative to home, whose sessions get the orchestrator hooks (gated.sh).
        # Matched exactly against the STARTING cwd, so a worktree below one stays ungated.
        gatedProjects = cfg.gatedProjects or [ ];
        # The xmsg arc's design repo. Its sessions get their own boot and pre-compact pointers,
        # keyed on the start directory (started_at in gated.sh); it is NOT gated, so none of
        # den-ag-design's budget, handoff and hold law applies there. Unset: both exit at once.
        xmsgStarted =
          if cfg.xmsgDesign or null == null then
            "exit 0"
          else
            ''[ "$(started_at)" = "$(realpath -m "${config.home.homeDirectory}/${cfg.xmsgDesign}")" ] || exit 0'';
      in
      {
        home.packages = [
          inputs'.llm-agents.packages.crush
          pkgs.nodejs_22
          # pkgs.markitdown
        ];

        # Don't track ~/.claude in any repo.
        programs.git.ignores = [
          ".claude"
        ];

        programs.claude-code = {
          enable = true;
          package = claudePackage;
          enableMcpIntegration = true;
          mcpServers = claudeMcpServers;
          skills = claudeSkills;
          agents = claudeAgents;
          commands = claudeCommands;

          # User-scope rules (~/.claude/rules/): load in every project and reach subagents.
          # bash-guard.sh enforces the detectable half; these carry the reasons.
          rules = {
            shell-zsh = ''
              # The Bash tool runs zsh, not bash

              Write zsh: quote every expansion, prefer arrays to word-splitting, use `''${(P)var}`
              for indirection or `bash -c '...'` where a bash idiom is genuinely wanted, and read
              exit status unpiped (`cmd > file; echo $?`).

              | bash idiom | in zsh | failure |
              |---|---|---|
              | `''${!var}` | `''${(P)var}` | loud: bad substitution |
              | unquoted `$list` word-splits | stays one word | silent: every count, the control included, reads 0 |
              | `$PIPESTATUS` | `$pipestatus` | silent empty |
              | `shopt` | `setopt` | loud |
              | `"$sha:lib/x"` | history modifier `:l` (also `:h :t :r :e :s`) eats the path; brace it, `"''${sha}:lib/x"` | silent: wrong or empty output, exit 0 |
              | a variable named `path` (or `cdpath`, `fpath`) | tied to `PATH`; assigning it removes every command | silent: `command not found` on stderr only |

              A positive control that reads 0 has found a broken predicate, not an absence.
            '';
            process-safety = ''
              # Processes: kill and wait by PID

              - Never `pkill -f`, `killall`, or `kill` on `pgrep -f` output. `-f` matches the full
                command line, and the shell running the command contains the pattern, so it matches
                itself and its parent (it has killed the orchestrator). Kill only PIDs you captured
                with `$!` at launch.
              - Wait on a `$!` PID (`while kill -0 "$pid"`) or a marker the producer itself writes,
                always under `timeout` (`timeout 3600 zsh -c 'until …'`). Never `pgrep -f` from the
                waiting shell: it matches itself and never ends.
              - A foreground command that hits the tool timeout moves to the background and keeps
                running. End your own waiters before starting new ones, and when a rebase kills the
                run they wait on.
            '';
          }
          // lib.optionalAttrs capped {
            nix-eval = ''
              # Cap every nix evaluation (den, den-ag-design and gen sessions)

              Applies to sessions working on den, den-ag-design, den-hoag or a gen repository,
              their worktrees and scratch clones included (in /tmp too). Other sessions (nix-config,
              xmsg and the rest) run nix uncapped; bash-guard.sh enforces the same scope.

              In scope, run every `nix eval`, `nix build`, `nix flake check`, nix-unit and
              `nix develop ./ci --command ci` under a memory cap:

                  ${nixCap} <command>

              A regression can make any eval runaway, and the host is shared. Exit 137 under the cap
              is a finding (a possible memory regression): report it with its command and never re-run
              it uncapped.

              NixOS host builds are exempt: run `nix-flake-build --max-jobs=4 --cores=8 <host>`
              without the cap. A full host evaluation is legitimately large (three hosts in one
              process peak near 12 GiB), and the two flags bound the build's concurrency.

              In den-ag-design, heavy runs (suites, census, deps, perf-bench) also go through
              `STATUS/heavy-lock.zsh`, taken once per phase, never per command and never as a private
              lock. The whole command, `HEAVY_JOB` included, is at the top of `STATUS/HEAVY-RUNS.md`.
            '';
          };

          lspServers.nix = {
            command = lib.getExe pkgs.nil;
            extensionToLanguage.".nix" = "nix";
          };

          # Empty on purpose: the registry is written below instead. This option is typed
          # `attrsOf (either package path)`, so every entry it can express is a `directory`
          # source — and CC reserves the name `claude-plugins-official` to GitHub sources in
          # the `anthropics` org, so the one entry that must be in that file is the one entry
          # this option cannot produce.
          marketplaces = { };

          settings = {
            theme = "auto";
            verbose = true;
            effortLevel = "xhigh";
            remoteControlAtStartup = false;
            includeCoAuthoredBy = false;
            gitAttribution = false;
            attribution = {
              commit = "";
              pr = "";
            };

            #autoMemoryEnabled = false; # I copied this from someones config, need to figure out what their memory looks like...
            autoMemoryDirectory = "~/.claude/memory";

            teammateMode = "in-process";

            # CC compacts an idle session before the 1h prompt cache expires ("Compacted while
            # idle"), losing context we would rather keep. Auto-compact at the window edge stays on.
            idleCompaction = false;

            # No Artifacts: xmsg aims at tools shared across harnesses, and project assets stay
            # local or on owner-controlled sites (owner, 2026-12-23). The setting, the env var
            # and the deny rules below each turn them off (claude-code 2.1.354).
            enableArtifact = false;

            permissions = {
              allow = [
                # Edit(**) covers Write/MultiEdit/NotebookEdit; Read(**) covers Grep/Glob
                "Read(**)"
                "Edit(**)"
                "Grep(**)"
                "LS(**)"
                "WebSearch"
                "TodoRead(**)"
                "TodoWrite(**)"
                "Task(**)"

                # xmsg-design lands gated units on xmsg main (fast-forward only; see xmsg-land).
                "Bash(xmsg-land *)"

                # git (read-only)
                "Bash(git status *)"
                "Bash(git diff *)"
                "Bash(git log *)"
                "Bash(git show *)"
                "Bash(git blame *)"
                "Bash(git rev-parse *)"
                "Bash(git remote *)"
                "Bash(git branch:*)"

                # git (write). Subagents cannot establish user intent from a teammate
                # message, so these previously round-tripped through the orchestrator.
                # Push to `origin main` only: no wildcard remote, ref or flag, so a
                # force-push or a push to another branch still prompts. The `-C` and
                # `HEAD:main` forms are the ones worktree agents use (owner 2026-10-19).
                "Bash(git push origin main)"
                "Bash(git push origin HEAD:main)"
                "Bash(git -C * push origin main)"
                "Bash(git -C * push origin HEAD:main)"
                "Bash(git fetch *)"
                "Bash(git add *)"
                "Bash(git commit *)"

                # gates
                "Bash(treefmt *)"
                "Bash(just *)"

                # nix
                "Bash(nix eval *)"
                "Bash(nix flake *)"
                "Bash(nix build *)"
                "Bash(nix fmt)"
                "Bash(nix develop *)"

                # Read-only file operations
                "Bash(ls:*)"
                "Bash(cat:*)"
                "Bash(head:*)"
                "Bash(tail:*)"
                "Bash(grep:*)"
                "Bash(rg:*)"
                "Bash(fd:*)"
                "Bash(find:*)"
                "Bash(which:*)"
                "Bash(pwd)"
                "Bash(whoami)"
                "Bash(uname:*)"
                "Bash(wc *)"

                # view / search
                "Bash(rg *)"
                "Bash(jq *)"
                "Bash(yq *)"
                "Bash(sort *)"
                "Bash(journalctl *)"
              ];

              # Prompt even under an allow rule or auto mode, nested subcommands included.
              ask = [
                # Pattern kills have killed the orchestrator (pkill -f matched its own shell).
                "Bash(pkill *)"
                "Bash(killall *)"
                # Never stash in a shared checkout: peer sessions work in it.
                "Bash(git stash *)"
              ];

              # The Artifact tools (enableArtifact above), the claude.ai Claude Docs connector
              # (every tool of it; owner, 2026-12-24), and nix-config's generated files (its
              # CLAUDE.md "Do Not Edit" list) in every checkout and worktree of it. The repo
              # gitignores .claude, so the rule lives here.
              deny = [
                "Artifact"
                "ArtifactComments"
                "ArtifactData"
                "mcp__claude_ai_Claude_Docs"
              ]
              ++ lib.concatMap (
                repo:
                map (p: "Edit(~/${repo}/${p})") [
                  "flake.nix"
                  "README.md"
                  "TOPOLOGY.md"
                  "diagrams/**"
                  "generated/**"
                  ".pre-commit-config.yaml"
                  "charts/**/default.nix"
                  "images/*/*/**"
                ]
              ) (cfg.nixConfigCheckouts or [ ]);
            };

            env = {
              CLAUDE_CODE_DISABLE_ARTIFACT = "1";
              # Usage metrics and error reports stay home (owner, 2026-12-24). Not the umbrella
              # CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: it switches off more than these two.
              DISABLE_TELEMETRY = "1";
              DISABLE_ERROR_REPORTING = "1";
              CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS = "1";

              # The one supported way to give Bash tool shells a per-directory environment.
              # Measured in claude-code 2.1.229: the binary reads this path and prepends its
              # contents to the shell it spawns —
              #   let n = Q.CLAUDE_ENV_FILE; if (n) { let i = readFile(n); if (i) r.push(i) }
              # The hooks below keep the snapshot current. Without it, agents inherit NOTHING from
              # a devshell: measured in a live session, a cwd with an allowed .envrc still gave
              # PRJ_ROOT/IN_NIX_SHELL/DIRENV_DIR all unset, so every dispatch had to hand-carry
              # `bd -C` and absolute tool paths in prompt text.
              CLAUDE_ENV_FILE = "${config.home.homeDirectory}/.claude/direnv-snapshot.sh";
              ENABLE_TOOL_SEARCH = "auto:5";

              # DISABLE_TELEMETRY also disables the GrowthBook feature-gate client,
              # and gate lookups short-circuit to their compiled-in default *before*
              # consulting the on-disk cache in ~/.claude.json. Several user-visible
              # features default to off and are gate-enabled, so telemetry-off silently
              # removes them (e.g. `tengu_ccr_bridge` gates the whole Remote Control
              # surface: /remote-control, `claude remote-control`, --rc, the settings
              # toggle). This flag is upstream's supported opt-out: keep telemetry off,
              # but let gate reads fall back to the cached payload. Note the cache no
              # longer refreshes while telemetry is off, so gate values are frozen at
              # whatever was last fetched — hence ~/.claude.json is persisted below.
              # CLAUDE_CODE_GB_DISK_CACHE_WHEN_TELEMETRY_OFF = "1";
            };

            enabledPlugins = {
              # This one comes from the official marketplace, which CC installs and
              # owns itself (see marketplaces above). Everything else is store-pinned
              # and resolves from nix-store paths. commit-commands, skill-creator and
              # code-simplifier are off: unused, session overhead (owner, 2026-12-20).
              "rust-analyzer-lsp@claude-plugins-official" = true;
            }
            // claudeEnabledPlugins;

            # Two events, deliberately: session start, and every directory change. NOT PreToolUse —
            # refreshing per tool call is the fork-bomb shape the upstream example warns about.
            # `|| true` so a direnv failure never blocks a session or a tool call.
            hooks = {
              SessionStart = [
                {
                  hooks = [
                    {
                      type = "command";
                      command = "bash ${config.home.homeDirectory}/.claude/load-direnv.sh || true";
                    }
                  ];
                }
                {
                  hooks = [
                    {
                      type = "command";
                      command = "bash ${config.home.homeDirectory}/.claude/budget.sh SessionStart || true";
                    }
                  ];
                }
                {
                  matcher = "compact";
                  hooks = [
                    {
                      type = "command";
                      command = "bash ${config.home.homeDirectory}/.claude/checkpoint-resume.sh || true";
                    }
                  ];
                }
                {
                  hooks = [
                    {
                      type = "command";
                      command = "bash ${config.home.homeDirectory}/.claude/xmsg-session-boot.sh || true";
                    }
                  ];
                }
              ];

              # Gated like budget.sh: the den-ag-design fleet's brief invariants, into each subagent.
              SubagentStart = [
                {
                  hooks = [
                    {
                      type = "command";
                      command = "bash ${config.home.homeDirectory}/.claude/subagent-brief.sh || true";
                    }
                  ];
                }
              ];
              CwdChanged = [
                {
                  hooks = [
                    {
                      type = "command";
                      command = "bash ${config.home.homeDirectory}/.claude/load-direnv.sh || true";
                    }
                  ];
                }
              ];

              # A subagent finished. Measured failure this addresses: agents go idle WITHOUT
              # delivering their report — the notification arrives and the findings do not — and
              # the reflex is to re-prompt, which costs a round-trip on work that is already done.
              # Worse, an attempt that FAILED and wrote nothing is indistinguishable from work
              # never started when seen from outside. This makes the stop visible and names the
              # correct next move.
              SubagentStop = [
                {
                  hooks = [
                    {
                      type = "command";
                      command = "bash ${config.home.homeDirectory}/.claude/subagent-stop.sh || true";
                    }
                  ];
                }
                # ★ THE budget.sh SubagentStop CALL IS RETIRED — measured 2026-09-01 to deliver
                # NOTHING to the model in any output shape (see the PreToolUse block below).
                # It is not moved here but replaced there, because a budget reading is only
                # actionable BEFORE a dispatch, not after one ends.
                # ★★ subagent-stop.sh ABOVE IS ON THE SAME DEAD CHANNEL and is deliberately
                # left wired: it still writes its log, which is what proved the firing. Its
                # tree-first text has never reached a model and needs a live beat — the
                # natural one is PreToolUse/Agent, since "never re-dispatch, read the tree
                # first" is actionable exactly when the next dispatch is about to happen.
                # Carried as its own change rather than folded in here.
              ];

              # ★★ THE DISPATCH GATE MOVED TO PreToolUse/Agent, MEASURED 2026-09-01, AND THE MOVE
              # STANDS — but ★★★ ITS STATED GROUND WAS FALSE AND IS STRUCK (2026-09-01, later the
              # same day, from the docs at v2.1.251). The struck sentence read: "It was on
              # SubagentStart, whose output NEVER REACHED THE MODEL".
              # ★★★ `SubagentStart` DOES REACH A MODEL — THE SUBAGENT'S. Documented at
              # code.claude.com/docs/en/hooks#subagentstart: `additionalContext` is "String added
              # to the subagent's context at the start of its conversation, before its first
              # prompt". The probe counted attachment records in the ORCHESTRATOR's transcript,
              # where that injection never appears BY CONSTRUCTION — a predicate that could not
              # have matched, returning a confident zero. VERIFIED LIVE the same day:
              # `cbm-subagent-reminder`, wired on this very event, emits exactly that JSON shape
              # and has been delivering into every subagent all along.
              # ★★ TWO INDEPENDENT WAYS THIS EVENT READS DEAD, needing DIFFERENT fixes — check
              # which before concluding: (1) wrong OBSERVER, as above; (2) wrong SHAPE —
              # `SubagentStart` accepts `additionalContext` ONLY and is NOT among the four events
              # that deliver PLAIN STDOUT to a model (`UserPromptSubmit`, `UserPromptExpansion`,
              # `SessionStart`, `PostModelSwitch`), so a hook echoing prose genuinely delivers
              # nothing. budget.sh's default arm echoes prose, so on this event it would have hit
              # (2) as well.
              # ⇒ WHAT SURVIVES: the MOVE was right and the REASON was wrong. A budget reading is
              # the ORCHESTRATOR's and is actionable before a dispatch; SubagentStart addresses
              # the SUBAGENT and is the wrong recipient for it. Conclusion survives, basis
              # replaced. The SubagentStop half of the struck sentence is untouched and stands.
              # PreToolUse/Agent is strictly better than SubagentStart even setting delivery
              # aside — it fires BEFORE the dispatch rather than after it starts, which is
              # where a "no new dispatch" gate has to bite to prevent anything.
              # Every tool, not only Agent: the full reading still lands at each dispatch, and
              # on any other tool budget.sh speaks only on a gate crossing. That is what gets
              # the 90 gate to an orchestrator whatever woke it.
              PreToolUse = [
                {
                  hooks = [
                    {
                      type = "command";
                      command = "bash ${config.home.homeDirectory}/.claude/budget.sh PreToolUse || true";
                    }
                  ];
                }
                # Warn (never block) before messaging one of this session's own subagents whose
                # context is past 400k tokens: each late message re-reads the whole context.
                # Gated like budget.sh; speaks on every oversized send (_subagent-size-guard.sh).
                {
                  matcher = "^SendMessage$";
                  hooks = [
                    {
                      type = "command";
                      command = "bash ${config.home.homeDirectory}/.claude/subagent-size-guard.sh || true";
                    }
                  ];
                }
                # NO `|| true`: exit 2 is the refusal. Every session, not gated.
                {
                  matcher = "Bash";
                  hooks = [
                    {
                      type = "command";
                      command = "bash ${config.home.homeDirectory}/.claude/bash-guard.sh";
                      # A timed-out hook does not block. The probe-evidence check takes ~83 s
                      # cold in a checkout holding the full probe corpus, past the 60 s default.
                      timeout = 120;
                    }
                  ];
                }
              ];

              # Plain stdout reaches the model here. Gate crossings only, as for PreToolUse.
              UserPromptSubmit = [
                {
                  hooks = [
                    {
                      type = "command";
                      command = "bash ${config.home.homeDirectory}/.claude/budget.sh UserPromptSubmit || true";
                    }
                  ];
                }
              ];

              # ★★★ PostToolUse/Agent WAS WIRED HERE 2026-09-01 AND IS WITHDRAWN THE SAME DAY,
              # ON TWO INDEPENDENT GROUNDS. Recorded rather than deleted, because the reasoning
              # is what stops it being re-proposed.
              # THE PROBLEM IT AIMED AT IS REAL: PreToolUse reports at DISPATCH, which is right
              # for the GATE ("no new dispatch" must bite before a dispatch) but is not when the
              # orchestrator CHOOSES. That moment is when an agent RETURNS, and there the reading
              # was absent, so it got INFERRED — measured that day: several turns asserted
              # "ctx ~70%, near the no-dispatch line" and self-throttled while the next real
              # reading was 52%, and closeout was entered at 59.7%.
              # ★ GROUND 1 — WRONG BEAT, BY CONSTRUCTION. The Agent tool RETURNS AT SPAWN
              # ("Spawned successfully … the agent is now running"), so PostToolUse/Agent fires
              # microseconds after PreToolUse at the SAME beat. It duplicates the dispatch
              # reading and never observes a completion, however well it delivers.
              # ★ GROUND 2 — NO HOOK IS NEEDED. `budget.sh` READS ON DEMAND:
              #     printf '{"transcript_path":"<session>.jsonl"}' | bash ~/.claude/budget.sh manual
              #     ⇒ BUDGET manual · ctx 64.0% · 5h 29.0% (86m) · 7d 22.0%    (measured)
              # Without the payload `ctx` degrades to `?` and the 5h/7d arms still read, so the
              # transcript path is what the ctx arm needs. A command the model can run at any
              # beat strictly dominates a hook that fires at one beat and must be verified.
              # ⇒ THE COMPLETION BEAT HAS NO LIVE HOOK CHANNEL and does not need one:
              # SubagentStop is measured dead, TeammateIdle is a strict subset of it (see below),
              # and the on-demand read covers every beat including those two.

              # TeammateIdle is DELIBERATELY NOT WIRED. It fires (measured: claude-code
              # 2.1.246, coincident with SubagentStop to the same second across 5 dispatches),
              # but its payload is a strict SUBSET: it carries teammate_name and team_name,
              # which duplicate SubagentStop's agent_type and session_id, and lacks agent_id,
              # agent_transcript_path, last_assistant_message and background_tasks. Same
              # moment, less data — so wiring it would only duplicate the firing.

              # About to compact. Steers the summary and holds early auto compaction; see the
              # script. NO `|| true`: exit 2 is how it holds, and the script exits 0 otherwise.
              PreCompact = [
                {
                  hooks = [
                    {
                      type = "command";
                      command = "bash ${config.home.homeDirectory}/.claude/pre-compact.sh";
                    }
                  ];
                }
                {
                  hooks = [
                    {
                      type = "command";
                      command = "bash ${config.home.homeDirectory}/.claude/xmsg-pre-compact.sh || true";
                    }
                  ];
                }
              ];
            };
          };
        };

        # ★ CC'S MARKETPLACE REGISTRY, WRITTEN WHOLE SO HOME-MANAGER IS ITS ONLY WRITER.
        # The module's `marketplaces` option produced the same six store-pinned entries but
        # could not produce the seventh, and that seventh was the entire conflict: CC appended
        # `claude-plugins-official` itself and its write replaced HM's symlink with a plain
        # file, which HM then moved to `<name>..hm-backup` on the next activation and refused
        # to move again on the one after — `home-manager-<user>.service` exits 1 and the
        # colmena deploy dies with it. Measured against both CC-written copies on cortex: the
        # six HM entries come through byte-identical, the appended official entry is the only
        # difference, and the file's mtime equals that entry's `lastUpdated` — CC's sole write
        # here is registering that one marketplace.
        #
        # `autoUpdate = false` on every entry is what holds it. CC resolves the flag as: an
        # explicit entry value wins, else a built-in name set decides — and
        # `claude-plugins-official` is in that set, so this name alone defaults to `true` and
        # gets a startup refresh that rewrites the file. The six directory entries have never
        # been rewritten precisely because they carry the flag; the official one now does too.
        #
        # The official entry must declare the GitHub source it really is (CC validates the
        # reserved name against its source), while `installLocation` reads the pinned input —
        # declared source, store-resolved content, no clone and no network on a fresh host.
        home.file.".claude/plugins/known_marketplaces.json".source =
          (pkgs.formats.json { }).generate "claude-code-known-marketplaces.json"
            (
              lib.mapAttrs (_: src: {
                source = {
                  source = "directory";
                  path = "${src}";
                };
                installLocation = "${src}";
                lastUpdated = "1970-01-01T00:00:00Z";
                autoUpdate = false;
              }) claudeMarketplaces
              // {
                claude-plugins-official = {
                  source = {
                    source = "github";
                    repo = "anthropics/claude-plugins-official";
                  };
                  installLocation = "${inputs.claude-plugins-official}";
                  lastUpdated = "1970-01-01T00:00:00Z";
                  autoUpdate = false;
                };
              }
            );

        # RETIRED: `.claude/env.sh` used to live here, on the belief that Claude Code sources it.
        # It does not. Measured against claude-code 2.1.229: `env.sh` occurs ZERO times in the
        # binary, with live controls in the same run (`settings.json` 201, `CLAUDE.md` 201,
        # `.claude` 2933). It never ran. The supported mechanism is CLAUDE_ENV_FILE above.
        # SubagentStop: make a silent idle visible, and name the correct next move.
        # Does not try to decide whether a report arrived. It records the stop and states the
        # rule, which is what the orchestrator actually gets wrong under pressure.
        #
        # ★ THE STATED REASON FOR THAT WAS "the hook cannot see the conversation" AND IT IS
        # FALSE (measured 2026-08-31): the SubagentStop payload carries
        # `last_assistant_message`, present with correct content in 3 of 3 captures, plus
        # `agent_transcript_path` to the subagent's own transcript. The hook COULD tell a
        # delivered report from a silent idle mechanically rather than instructing the reader
        # to go and check — the discipline-to-mechanism move handoff-gate.sh already made.
        # The conclusion (state the rule, don't adjudicate) is LEFT STANDING; only its basis
        # is corrected. Making it report-aware changes what it says to the orchestrator and
        # is an owner call, not a comment fix.
        home.file.".claude/subagent-stop.sh" = {
          executable = true;
          text = ''
            #!/usr/bin/env bash
            set -uo pipefail
            log="$HOME/.claude/subagent-stops.log"
            mkdir -p "$(dirname "$log")"
            printf '%s\tstopped\n' "$(date -Is)" >> "$log" 2>/dev/null || true
            . "$HOME/.claude/gated.sh" 2>/dev/null || exit 0
            gated || exit 0
            cat <<'MSG'
            A subagent just STOPPED.

            If its report has NOT arrived: TREE FIRST, then prompt ONCE. Never re-dispatch — a
            resend duplicates completed work, while a message revives the agent with its context.
            Read the artefact it was told to write before assuming nothing happened: reports
            routinely cross the idle notification.

            A silent idle is NOT a clean result. Never infer a finding, a pass, or an absence from
            a report that never arrived — say it is outstanding.

            An attempt that failed and wrote NOTHING looks identical from here to work never
            started. If the tree is unchanged, that is "no artefact", never "no attempt".
            MSG
            exit 0
          '';
        };

        # ONE LEAN BUDGET LINE per firing. It reports STATE and the tripped gate; it does
        # NOT restate the rules. The rules live in den-ag-design STATUS/RESUME-PROMPT-ARCH.md
        # and are read once at boot — a policy repeated on every firing is a second copy that
        # decays, and 400 identical repetitions train the reader to skip the line that finally
        # differs.
        #
        # Field availability, measured (claude-code 2.1.246, payload capture 2026-08-31):
        #   SessionStart  : session_id transcript_path cwd model source [prompt_id]
        #   SubagentStart : session_id transcript_path cwd agent_id agent_type prompt_id
        #   SubagentStop  : the above + agent_transcript_path last_assistant_message
        #                   background_tasks effort stop_hook_active permission_mode
        # `model` reaches ONLY SessionStart, which is why the divisor below cannot come from
        # the payload on the events that need it most.
        home.file.".claude/budget.sh" = {
          executable = true;
          text = ''
            #!/usr/bin/env bash
            set -uo pipefail
            # Written by the status line (tools/ccstatusline.nix).
            sub="$HOME/.cache/claude-usage.json"
            event="''${1:-unknown}"

            # ★★★ FIRING LOG — this is what separates "the hook NEVER FIRED" from "the hook
            # FIRED AND REACHED NOBODY", and those are different defects with different fixes.
            # The second is the silent one: SubagentStop fired correctly on every one of ten
            # probe dispatches and delivered ZERO, and only its own logfile proved the
            # difference. Without a line like this a delivery count of 0 is UNDECIDABLE, and
            # an undecidable zero reads as a dead channel. One append per hook invocation.
            # The gates are the den-ag-design orchestrator's law, so every hook firing is
            # gated (see gated.sh). `manual` is the on-demand read and is never gated. The
            # log sits BELOW the gate: this fires on every tool call in every session.
            . "$HOME/.claude/gated.sh" 2>/dev/null || exit 0
            [ "$event" = manual ] || gated || exit 0
            printf '%s\t%s\n' "$(date -Is)" "$event" \
              >> "$HOME/.claude/budget-fires.log" 2>/dev/null || true
            ctx=$(ctx_pct)
            # This hook runs before the harness writes its compact_boundary, so the transcript's
            # last usage is still the old window's.
            [ "$(hook_field .source)" != compact ] || ctx="?"

            # Each window counts by itself, and only while unexpired and read within 30 minutes.
            five="?"; seven="?"; mins="?"
            if [ -s "$sub" ]; then
              vals=$(jq -r '(now|floor) as $n
                | def live: if (.resets_at? // 0) > $n and $n - (.read_at // 0) < 1800 then . else null end;
                (.five_hour|live) as $f | (.seven_day|live) as $s
                | [($f.used_percentage // "?"), ($s.used_percentage // "?"),
                   (if $f then ($f.resets_at - $n) / 60 | floor else "?" end)] | @tsv' "$sub" 2>/dev/null)
              [ -z "$vals" ] || IFS=$'\t' read -r five seven mins <<< "$vals"
            fi

            # Thresholds are HERE because a hook has to decide; the rules they serve are in
            # the bootstrap prompt. WEEKLY OUTRANKS CONTEXT: a session limit resumes cleanly,
            # a weekly limit needs handoff and recovery, so it is evaluated last and wins.
            #
            # ★ EACH GATE NAMES ITS CONSTRAINT, NEVER A MOOD (HANDOFF-RULES.md rule 4:
            # "vigilance is a procedure, not a mood"). The two closeout gates are DIFFERENT
            # KINDS OF EVENT and must not read alike: ctx>=90 has a real deadline, because the
            # window only shrinks and compaction is the cliff. 7d>=95 has none — 5% is hours
            # of light single-agent work, or under an hour at 4x parallel Opus. Wording it as
            # an emergency buys a rushed handoff in the one case where recovery is expensive
            # and handoff QUALITY is the whole point.
            # ★★★ THE 70 GATE BLOCKS FRESH SUBJECTS, NOT DELIVERY (owner-ruled 2026-09-01). It
            # printed "NO NEW DISPATCH - in-flight only", which was read as a STOP-WORK signal
            # with 30% of the window left: the fleet went idle and the session reported that
            # nothing could be done rather than finishing what was open. 30% is ample to finish
            # delivery AND write a clean handoff. The line is the SUBJECT, not the tool call —
            # fix rounds, gate contacts, landings, banking and filing an already-measured
            # finding all CONTINUE and are expected; only opening an untouched subject stops.
            # Wording it as "no new dispatch" also made an idle fleet look like an empty queue,
            # when a stream with an unlanded revision or an unbanked report is still open.
            # ★★★ THRESHOLDS RAISED AND THE PURPOSE RESTATED — OWNER, 2026-09-02, verbatim:
            # "we're good to go until >= 90% and start new work all the way up to 75%. The reason
            # we monitor context is to ensure that we're able to provide a comprehensive and clean
            # handoff." Three changes, and the third is the one that matters:
            #   · 70 -> 75 for the fresh-subject line.
            #   · The separate 85% PREPARE CLOSEOUT step RETIRES. Work continues to 90 and closeout
            #     begins there; a middle rung that only says "get ready" spent a reading on nothing.
            #   · THE GROUND OF THE 90 ROW CHANGES while its number does not. It is no longer
            #     "compaction is the deadline" — it is that the remaining window IS the handoff.
            #     The gates are HANDOFF PROTECTION, not an anti-compaction reflex: a session that
            #     spends its last window writing a THIN handoff has failed the purpose even if it
            #     never compacted, and one that compacts having already banked everything has lost
            #     little. Judge a reading against the handoff you could still write, not the cliff.
            # ★★★ THE 90 ROW'S WORDING CHANGED — OWNER, 2026-12-27: it read CLOSE OUT, which ended
            # sessions that only needed to compact. It now asks for the checkpoint, then either move.
            # ★★★ THE 75 ROW NO LONGER STOPS WORK — OWNER, 2026-12-27: it asks for a current
            # checkpoint. A compaction reloads role and law, so there is no handoff to save room for.
            # The 7d row fires only on a live feed; an old one reads as unknown (same ruling).
            # The 2026-09-02 ruling: DO NOT REPORT THIS LINE TO THE OWNER. It is instrumentation for the
            # orchestrator's own scheduling; narrating it upward spends his attention on a number he
            # did not ask for. Law side: STATUS/RESUME-PROMPT-ARCH.md's budget section, amended in
            # the same act with the old thresholds struck rather than deleted.
            gate=""
            if [ "$ctx" != "?" ]; then
              gate=$(awk -v c="$ctx" 'BEGIN{
                if (c+0 >= 90)      print "CHECKPOINT (ctx>=90) - write your checkpoint, then compact or start fresh";
                else if (c+0 >= 75) print "CHECKPOINT DUE (ctx>=75) - bring your checkpoint and its law: lines up to date, then carry on; new work is fine";
              }')
            fi
            if [ "$seven" != "?" ] && awk -v w="$seven" 'BEGIN{exit !(w+0>=95)}'; then
              gate="CLEAN CLOSEOUT (7d>=95) - unhurried; finish in-flight, no new dispatch"
            fi

            line=$(printf 'BUDGET %s · ctx %s%% · 5h %s%% (%sm) · 7d %s%%%s' \
              "$event" "$ctx" "$five" "$mins" "$seven" "''${gate:+ · GATE: $gate}")

            # ★ DELIVERY DIFFERS BY EVENT, MEASURED 2026-09-01 (claude-code 2.1.246), and
            # plain stdout reaches the model on SessionStart ONLY. Armed probe, 10 fires:
            # a SubagentStop hook emitting `systemMessage` AND
            # `hookSpecificOutput.additionalContext` produced ZERO deliveries — the event
            # has no attachment record at all (control: SessionStart => 7). The same
            # `additionalContext` shape on PreToolUse DID land. So this is not a schema
            # problem on SubagentStop; that event cannot reach the model in any shape.
            # ★ THE `hookSpecificOutput` ARM STAYS GENERALISED over event name rather than
            # hardcoding PreToolUse: the shape is what the event family accepts, and threading
            # `$event` costs nothing while letting a future wiring reuse it without editing the
            # emitter. PostToolUse is NOT wired (see the hooks block: wrong beat, and the
            # on-demand read supersedes it) — this arm simply does not refuse it.
            # ★★ WHEN A DELIVERY COUNT IS 0, IT IS UNDECIDABLE UNTIL THE FIRING LOG IS READ.
            # `~/.claude/budget-fires.log` gets one append per invocation, so "never fired" and
            # "fired and reached nobody" are distinguishable — the distinction SubagentStop's
            # ten-fire probe needed its own logfile to make. Count deliveries as records of
            # type "attachment" in the session transcript, NEVER as a raw grep: the event name
            # appears in this file and in any tool call that installs a probe.
            # ★ OUTSIDE SessionStart AND Agent DISPATCHES THE LINE CARRIES ONLY A GATE CROSSING,
            # once per event kind. PreToolUse and UserPromptSubmit both carry it because the
            # orchestrator mostly wakes on task notifications and peer messages, and whether
            # those fire UserPromptSubmit is unmeasured. The record is per event so one channel
            # delivering into nothing cannot mute the other.
            if [ "$event" != SessionStart ] && [ "$event" != manual ] && [ "$(hook_field .tool_name)" != Agent ]; then
              seen="$marker.gate.$event"
              if [ -z "$gate" ]; then rm -f "$seen"; exit 0; fi
              [ "$gate" != "$(cat "$seen" 2>/dev/null)" ] || exit 0
              printf '%s' "$gate" > "$seen"
            fi
            case "$event" in
              PreToolUse* | PostToolUse*)
                printf '%s' "$line" \
                  | jq -Rs --arg ev "$event" '{hookSpecificOutput:{hookEventName:$ev,additionalContext:.}}'
                ;;
              *) printf '%s\n' "$line" ;;
            esac
            exit 0
          '';
        };

        # Sourced by every den-ag-design hook: budget.sh, pre-compact.sh, subagent-stop.sh and
        # beads.nix's SessionStart pair. A session is GATED when it STARTED at one of
        # `gatedProjects`; every other session (xmsg responders, ad-hoc work) gets stock
        # behaviour, and every failure here reads as ungated.
        # ★ KEYED BY SESSION, NOT BY THE CWD AT FIRING. CwdChanged is live, so an orchestrator
        # inside a worktree would drop out, and an ungated session reading den-ag-design would
        # drop in. The marker is written at SessionStart by whichever gated hook runs first:
        # hooks on one event run in parallel, so a separate marker hook would race its readers.
        # The session_id survives compaction (measured: one id across 8 boundaries in one
        # transcript), and subagent transcripts record the parent's, so subagents inherit it.
        # ★ SOURCING THIS CONSUMES STDIN: a sourcing hook reads the payload via hook_field.
        home.file.".claude/subagent-size-guard.sh" = {
          executable = true;
          source = ./_subagent-size-guard.sh;
        };

        home.file.".claude/gated.sh".text = ''
          hook_payload=""
          [ -t 0 ] || hook_payload=$(cat 2>/dev/null || true)
          hook_field() { printf '%s' "$hook_payload" | jq -r "($1) // empty" 2>/dev/null || true; }
          sid=$(hook_field .session_id)
          marker=""
          if [ -n "$sid" ] && [ -n "''${XDG_RUNTIME_DIR:-}" ]; then
            marker="$XDG_RUNTIME_DIR/claude-gated/$sid"
          fi

          gated() {
            ${if gatedProjects == [ ] then "return 1" else ''[ -n "$marker" ] || return 1''}
            if [ "$(hook_field .hook_event_name)" = SessionStart ]; then
              case "$(realpath -m "$(hook_field .cwd)" 2>/dev/null)" in
                ${
                  # No projects: unreachable past the `return 1` above, but a case arm must parse.
                  if gatedProjects == [ ] then
                    "/dev/null/none"
                  else
                    lib.concatMapStringsSep "|" (
                      p: ''"$(realpath -m "${config.home.homeDirectory}/${p}")"''
                    ) gatedProjects
                })
                  # The model reaches SessionStart only; ctx_pct reads it back from here.
                  mkdir -p "''${marker%/*}" 2>/dev/null \
                    && hook_field '.model | if type == "string" then . else .id end' > "$marker" 2>/dev/null \
                    || true
                  ;;
              esac
            fi
            [ -e "$marker" ]
          }

          # The project's own reports on this session, or an UNKNOWN in their place. Read-only
          # and bounded: each script stops itself (1.6 s, 2.2 s), and its *_INNER variable
          # would switch that bound off.
          project="${config.home.homeDirectory}/${lib.concatStrings (lib.take 1 gatedProjects)}"
          project_report() { # <first word of the report> <script> <args...>
            local out word="$1" script="$2"
            shift 2
            out=$(env -u CHECKPOINT_INNER -u LAW_INNER -u CHECKPOINT_ROOT timeout -k 0.5 3 ${lib.getExe pkgs.zsh} -f \
              "$project/STATUS/$script" "$@" --session "$sid" 2>/dev/null < /dev/null) || return 1
            case "$out" in "$word v1 role="*) printf '%s\n' "$out" ;; *) return 1 ;; esac
          }
          checkpoint_status() {
            project_report checkpoint checkpoint.zsh status && return
            printf 'checkpoint v1 role=unknown session=%.8s\n' "$sid"
            printf 'UNKNOWN: no report from %s/STATUS/checkpoint.zsh; your summary is not current state. Read live state before acting.\n' "$project"
          }
          # Where the current law is and what moved since this session's checkpoint. No law text.
          law_status() {
            project_report law law.zsh && return
            printf 'law v1 role=unknown session=%.8s\n' "$sid"
            printf 'UNKNOWN: no report from %s/STATUS/law.zsh; a summary is not law. Fetch, then read origin/main:STATUS/REHYDRATE.md, or if it is missing CLAUDE.md, STATUS/ADR-INDEX.md and the clauses your unit is under. If you cannot, stay read-only and tell the writer, or the owner if there is none, which source is missing.\n' "$project"
          }
          checkpoint_role() { checkpoint_status | sed -nE '1s/^checkpoint v1 role=([a-z-]+) .*/\1/p'; }
          resume_doc() {
            case "$1" in
              writer | last-known-writer) echo "STATUS/RESUME-PROMPT-ARCH.md § After a compaction" ;;
              none) echo "STATUS/RESUME-PROMPT-ARCH.md for a named successor, STATUS/RESUME-PROMPT-LEAF.md for anyone else" ;;
              *) echo "STATUS/RESUME-PROMPT-LEAF.md" ;;
            esac
          }

          # ★ DIVISOR DEFAULTS TO 1,000,000 (owner-ruled 2026-08-31): every orchestrator is
          # Opus or Fable, and transcript_path is always the ORCHESTRATOR's window, never a
          # subagent's. It fails toward UNDER-reporting, so an orchestrator on a 200K model
          # would read 5x low and reach compaction rather than raise a false alarm.
          # ★ NEVER TAKE THE MODEL FROM THE TRANSCRIPT. It records `claude-opus-5` with the
          # `[1m]` marker STRIPPED (measured: 218/218 assistant messages) while the
          # SessionStart payload records `claude-opus-5[1m]`. Trusting it selects a 200000
          # divisor and reports 133% where the truth is 26.6% — tripping every gate at once.
          # The window's last usage, or nothing. This runs on every tool call, so read the tail
          # first: the last usage record is almost always there; the whole file is the fallback.
          ctx_tokens() {
            local t tok
            # A compact_boundary voids every usage from before it, by time: kept messages are
            # written after it, zeroed or (in a fork) with their old figures.
            local q='reduce (inputs | fromjson? | objects) as $m ({b: "", v: null};
                       if $m.subtype == "compact_boundary" then {b: ($m.timestamp // ""), v: "none"}
                       elif $m.type == "assistant" and $m.isSidechain != true and ($m.timestamp // "~") > .b then
                         ($m.message.usage? // {}
                          | (.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0)) as $n
                         | if $n > 0 then .v = $n else . end
                       else . end) | .v // empty'
            t=$(hook_field .transcript_path)
            if [ -z "$t" ] || [ ! -s "$t" ]; then return 0; fi
            tok=$(tail -n 400 "$t" | jq -Rnr "$q" 2>/dev/null || true)
            [ -n "$tok" ] || tok=$(jq -Rnr "$q" "$t" 2>/dev/null || true)
            case "$tok" in "" | *[!0-9]*) ;; *) echo "$tok" ;; esac
          }

          # Percent of the window for a token count (default: ctx_tokens), or "?".
          ctx_pct() {
            local model tok="''${1-$(ctx_tokens)}" limit=1000000
            model=$(hook_field '.model | if type == "string" then . else .id end')
            if [ -z "$model" ] && [ -n "$marker" ]; then model=$(cat "$marker" 2>/dev/null || true); fi
            case "$model" in
              "" | *"[1m]") ;;
              claude-haiku-* | claude-sonnet-5) limit=200000 ;;
            esac
            # The harness compacts at its auto-compact window (the claude wrapper sets it for
            # den-scope sessions); a smaller window is the real ceiling, so gates read it.
            case "''${CLAUDE_CODE_AUTO_COMPACT_WINDOW:-}" in
              "" | *[!0-9]*) ;;
              *) [ "$CLAUDE_CODE_AUTO_COMPACT_WINDOW" -lt "$limit" ] && limit=$CLAUDE_CODE_AUTO_COMPACT_WINDOW ;;
            esac
            if [ -z "$tok" ]; then echo "?"; return 0; fi
            awk -v t="$tok" -v l="$limit" 'BEGIN{printf "%.1f", t*100/l}'
          }

          # The realpath this session STARTED at: recorded at its first SessionStart and never
          # rewritten (mv -n), so neither a cd nor a SessionStart(compact) re-fire elsewhere moves
          # it. PreCompact and re-fired SessionStart payloads carry the LIVE cwd, so keying on
          # .cwd would hand a den-ag-design session that cd'd here the xmsg pointers as well.
          # Empty when unknown.
          start=""
          if [ -n "$sid" ] && [ -n "''${XDG_RUNTIME_DIR:-}" ]; then
            start="$XDG_RUNTIME_DIR/claude-start/$sid"
          fi
          started_at() {
            [ -n "$start" ] || return 0
            if [ ! -e "$start" ] && [ "$(hook_field .hook_event_name)" = SessionStart ]; then
              mkdir -p "''${start%/*}" 2>/dev/null \
                && realpath -m "$(hook_field .cwd)" > "$start.$$" 2>/dev/null \
                && mv -n "$start.$$" "$start" 2>/dev/null
              rm -f "$start.$$"
            fi
            cat "$start" 2>/dev/null || true
          }
        '';

        # xmsg-design's boot pointer: the analogue of den-ag-design's beads-session-boot, for
        # sessions that STARTED in xmsg-design (any SessionStart source; the start is sticky).
        home.file.".claude/xmsg-session-boot.sh".text = ''
          . "$HOME/.claude/gated.sh" 2>/dev/null || exit 0
          ${xmsgStarted}
          cat << 'BOOT'
          xmsg-design session. BOOT ORDER, both under the xmsg-design root:
            1. STATUS/RESUME-PROMPT-XMSG.md
            2. STATUS/XMSG-RESUME.md
          The tracker is the xmsg store, selected by the repo's .envrc: `br where` there must
          print prefix xmsg. den-hoag means you are reading the wrong store.
          BOOT
        '';

        # xmsg-design's compaction steer, beside pre-compact.sh (which stays gated to
        # den-ag-design). It never holds (no exit 2) and calls no br: hooks see the
        # settings.env BEADS_DIR, not the repo's.
        home.file.".claude/xmsg-pre-compact.sh".text = ''
          . "$HOME/.claude/gated.sh" 2>/dev/null || exit 0
          ${xmsgStarted}
          cat << 'MSG'
          SUMMARY INSTRUCTIONS — xmsg-design session. Carry these VERBATIM, never paraphrased:
            · every live agent: name/id, its task, and the artefact it was told to write
            · every owner ruling not yet written into STATUS/XMSG-RESUME.md
            · in-flight xmsg- bead ids with their state
          End the summary with the resume path: read STATUS/RESUME-PROMPT-XMSG.md, then
          STATUS/XMSG-RESUME.md, then reconcile both against the xmsg store before acting.
          MSG
          exit 0
        '';

        # ★ PreCompact's STDOUT IS THE SUMMARIZER'S INPUT, NOT THE AGENT'S (measured,
        # claude-code 2.1.292: `lve()` joins the stdout of every passing hook into
        # `newCustomInstructions`, which merges with any `/compact <args>`). The agent gets no
        # turn before the boundary, so an instruction to "bank now" reaches a reader without
        # tools. This is written TO the summarizer, and exit 2 is the only lever on the agent.
        home.file.".claude/pre-compact.sh" = {
          executable = true;
          text = ''
            #!/usr/bin/env bash
            set -uo pipefail
            . "$HOME/.claude/gated.sh" 2>/dev/null || exit 0
            gated || exit 0

            # ★ AUTO BELOW THE 90 GATE IS HELD. Measured: every auto boundary in the
            # orchestrator's transcripts was IDLE compaction, firing ~50 min after an
            # away_summary at 22–77% of the window, never the threshold. Holding it costs a
            # cold cache; letting it through costs the context the 90 gate exists to spend on
            # the handoff. Manual (the owner's choice), >=90 and an unreadable ctx all pass.
            # ★ THE ESCAPE IS FOR A MISREAD DIVISOR (a mid-session switch to a 200K model, which
            # the marker does not track), and it must never wedge the hard limit. An auto attempt
            # after a hold passes when the window GREW within 15 minutes, which is a threshold
            # retry turn after turn, or when it came within 60s, which is a reactive compact
            # following its failed request. An idle retry adds no tokens, so it is held again.
            # Every decision is logged: a hold that leaks is otherwise invisible.
            trigger=$(hook_field .trigger)
            tok=$(ctx_tokens)
            ctx=$(ctx_pct "$tok")
            decide() {
              [ "$trigger" = auto ] || { echo "pass:$trigger"; return; }
              [ "$ctx" != "?" ] || { echo "pass:no-ctx"; return; }
              awk -v c="$ctx" 'BEGIN{exit !(c+0 < 90)}' || { echo "pass:gate"; return; }
              local now prev_at prev_tok
              now=$(date +%s)
              read -r prev_at prev_tok 2>/dev/null < "$marker.held" || prev_at=0
              if [ $((now - prev_at)) -lt 60 ]; then echo "pass:reactive"; return; fi
              if [ $((now - prev_at)) -lt 900 ] && [ "$tok" -gt "''${prev_tok:-0}" ]; then
                echo "pass:grown"
                return
              fi
              echo "$now $tok" > "$marker.held"
              echo hold
            }
            decision=$(decide)
            printf '%s\t%s\t%s\tctx=%s\ttok=%s\t%s\n' "$(date -Is)" "$sid" "$trigger" "$ctx" "$tok" "$decision" \
              >> "$HOME/.claude/precompact-decisions.log" 2>/dev/null || true
            if [ "$decision" = hold ]; then
              echo "auto compaction held at ctx $ctx%: below the 90% checkpoint gate" >&2
              exit 2
            fi

            role=$(checkpoint_role)
            cat <<MSG
            SUMMARY INSTRUCTIONS — den-ag-design session, role $role. Carry these VERBATIM, never paraphrased:
              · every live agent: name/id, its task, and the artefact it was told to write
              · every owner ruling, fork or residue NOT yet banked in a bead body, with its bead id
              · in-flight bead ids with their state, and the repo state measured below
              · for each unit in flight, the law it is under as REFERENCES ONLY (ADR and section, or bead
                id and block), marked "re-read before acting"; never restate what a ruling says
            End the summary with the resume path: git fetch, then from origin/main, never this checkout,
            STATUS/REHYDRATE.md in full and $(resume_doc "$role"); then this session's own checkpoint,
            reconciled with receipts.

            MSG
            echo "Measured at the boundary (ctx $ctx%):"
            if command -v br >/dev/null 2>&1; then
              n=$(br list --status in_progress --limit 0 2>/dev/null | grep -c "" || echo "?")
              echo "  in_progress rows      : $n   (a status nobody stands behind is a claim with no writer)"
              br sync --status 2>/dev/null | grep -i dirty | sed "s/^/  export /" || true
            else
              echo "  tracker               : br not on PATH here"
            fi
            for r in ${lib.concatMapStringsSep " " (r: ''"$HOME"/${r}'') (cfg.compactionRepos or [ ])}; do
              [ -d "$r/.git" ] || continue
              st=$(git -C "$r" status --porcelain 2>/dev/null | wc -l)
              ah=$(git -C "$r" rev-list --count @{u}..HEAD 2>/dev/null || echo 0)
              [ "$st" -gt 0 ] || [ "$ah" -gt 0 ] && printf "  %-22s %s modified, %s unpushed\n" "$(basename "$r")" "$st" "$ah"
            done
            exit 0
          '';
        };

        # PreToolUse/Bash: the prose law that must hold every time — pkill -f, self-matching
        # pgrep waits, the nix memory cap, and the zsh idioms that fail silently.
        home.file.".claude/bash-guard.sh" = {
          executable = true;
          text = ''
            #!/usr/bin/env bash
            # PreToolUse/Bash: refuse the shapes the prose law forbids. Exit 2 blocks with stderr as feedback.
            set -uo pipefail
            payload=$(cat)
            cmd=$(jq -r '.tool_input.command // empty' <<<"$payload" 2>/dev/null) || exit 0
            cwd=$(jq -r '.cwd // empty' <<<"$payload" 2>/dev/null)
            [ -n "$cmd" ] || exit 0
            # Command position: line start, after ; & | ( ` or $(, past env assignments and timeout/sudo.
            at='(^|[;&|(`]|\$\()[[:space:]]*(([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*|sudo|env|timeout[[:space:]]+[^[:space:]]+)[[:space:]]+)*'
            refuse() { printf '%s\n' "$1" >&2; exit 2; }

            if printf '%s\n' "$cmd" | grep -Eq "''${at}pkill[[:space:]]([^;&|]*[[:space:]])?(-[a-zA-Z]*f|--full)"; then
              refuse "Refused: pkill -f matches its own shell and has killed the orchestrator. Kill only a PID you captured with \$! at launch."
            fi
            if printf '%s' "$cmd" | tr '\n' ' ' | grep -Eq '(while|until)[[:space:]].*pgrep[[:space:]]([^;&|]*[[:space:]])?(-[a-zA-Z]*f|--full)'; then
              refuse "Refused: a pgrep -f wait loop matches its own command line and never ends. Wait on a \$! PID (while kill -0 \$pid) or a marker the producer writes, under timeout."
            fi
            ${capGuard}# Probe-evidence guards for gen-harness repos (den-ag-design's reports/*.probes split). Shortcut:
            # these parse the command string, so a removal inside a script, find -delete or rmtree is unseen.
            unq() { local s=$1; s=''${s#[\"\']}; s=''${s%[\"\']}; s=''${s/#\~/$HOME}; [[ $s = /* ]] || s="$base/$s"; printf '%s' "$s"; }
            # The command's working dir: a leading `cd <dir> &&`, else the payload cwd.
            base=''${cwd:-$PWD}
            lead=$(printf '%s\n' "$cmd" | sed -nE '1s/^[[:space:]]*cd[[:space:]]+([^;&|[:space:]]+)[[:space:]]*&&.*/\1/p')
            [ -z "$lead" ] || base=$(unq "$lead")
            # git -C <dir> overrides it for the git checks.
            gdir=$base
            gc=$(printf '%s\n' "$cmd" | sed -nE 's/.*git[[:space:]]+-C[[:space:]]+([^;&|[:space:]]+).*/\1/p' | head -1)
            [ -z "$gc" ] || gdir=$(unq "$gc")
            gitsub="''${at}git([[:space:]]+-[Cc][[:space:]]+[^[:space:]]+)*[[:space:]]+"

            # (A) A gen-harness repo (ci/flake.nix calls mkCi) commits and pushes only with its hooks installed.
            if printf '%s\n' "$cmd" | grep -Eq "''${gitsub}(commit|push)([[:space:]]|\$)"; then
              top=$(git -C "$gdir" rev-parse --show-toplevel 2>/dev/null) || top=""
              if [ -n "$top" ] && grep -qs mkCi "$top/ci/flake.nix"; then
                hook=$(git -C "$top" rev-parse --path-format=absolute --git-path hooks/pre-commit)
                grep -qsF 'gen-harness: staged-tree commit hook' "$hook" \
                  || refuse "Refused: $top has no gen-harness git hooks, so probes would not be snapshotted and a forced probe add is not refused. Load the devshell first: \`direnv allow\` in $top, or \`nix develop ./ci\`."
              fi
            fi

            # (B) Removing a checkout, or probe dirs in one, first runs its STATUS/probe-evidence.zsh check:
            # 0 = snapshotted, 2 = not applicable, anything else refuses.
            targets=()
            if printf '%s\n' "$cmd" | grep -Eq "''${gitsub}worktree[[:space:]]+remove"; then
              read -ra w <<<"$(printf '%s\n' "$cmd" | grep -oE 'worktree[[:space:]]+remove[^;&|]*' | head -1)"
              for a in "''${w[@]:2}"; do [[ $a = -* ]] || targets+=("$(unq "$a")"); done
            fi
            if printf '%s\n' "$cmd" | grep -Eq "''${gitsub}clean([[:space:]]+[^;&|]*)?[[:space:]]-[a-zA-Z]*[xX]"; then
              targets+=("$gdir")
            fi
            while IFS= read -r seg; do
              read -ra w <<<"$seg"
              rec=0 args=()
              for a in "''${w[@]:1}"; do
                case $a in --recursive) rec=1 ;; --*) ;; -*[rR]*) rec=1 ;; -*) ;; *) args+=("$(unq "$a")") ;; esac
              done
              # Only a checkout root, a reports/ ancestor or a probe dir is a probe loss.
              [ "$rec" = 1 ] && for t in "''${args[@]}"; do targets+=("$t"); for c in "$t"/*/; do [ -e "$c.git" ] && targets+=("''${c%/}"); done; done
            done < <(printf '%s\n' "$cmd" | grep -oE "''${at}rm[[:space:]][^;&|]*" | sed -E 's/^.*rm[[:space:]]/rm /')
            for t in "''${targets[@]}"; do
              [ -d "$t" ] || continue
              t=$(cd "$t" && pwd -P)
              top=$(git -C "$t" rev-parse --show-toplevel 2>/dev/null) || continue
              [ -f "$top/STATUS/probe-evidence.zsh" ] || continue
              case "$top/reports/" in "$t"/*) ;; *) [[ $t = *.probes* ]] || continue ;; esac
              err=$(cd "$top" && zsh STATUS/probe-evidence.zsh check 2>&1 >/dev/null); rc=$?
              case $rc in 0 | 2) ;; 1) refuse "Refused: $top has probe dirs not yet on the evidence ref; removing $t would lose them. Commit or push there first (the hooks snapshot them).
            $err" ;;
                *) refuse "Refused: probe-evidence check failed in $top (rc $rc), so $t may hold unsnapshotted probes.
            $err" ;;
              esac
            done
            # The Bash tool runs zsh: these bash idioms fail, several silently.
            lint=""
            printf '%s' "$cmd" | grep -Eq '\$\{!' && lint="$lint
              \''${!var} -> \''${(P)var}"
            printf '%s' "$cmd" | grep -Eq '\$\{?PIPESTATUS' && lint="$lint
              \$PIPESTATUS -> \$pipestatus"
            printf '%s\n' "$cmd" | grep -Eq "''${at}shopt([[:space:]]|\$)" && lint="$lint
              shopt -> setopt"
            printf '%s' "$cmd" | grep -Eq '"\$[A-Za-z_][A-Za-z0-9_]*:[lhtres]' && lint="$lint
              \"\$var:x\" applies a zsh history modifier -> brace it: \"\''${var}:x\""
            printf '%s\n' "$cmd" | grep -Eq '(^|[;&|[:space:]])path=|for[[:space:]]+path[[:space:]]' && lint="$lint
              path= rebinds PATH in zsh -> rename the variable"
            [ -z "$lint" ] || refuse "Refused: the Bash tool runs zsh; fix these bash idioms:$lint"
            exit 0
          '';
        };

        home.file.".claude/subagent-brief.sh" = {
          executable = true;
          text = ''
            #!/usr/bin/env bash
            # SubagentStart: the brief invariants every den-ag-design dispatch must carry, injected into the subagent.
            set -uo pipefail
            . "$HOME/.claude/gated.sh" 2>/dev/null || exit 0
            gated || exit 0
            jq -nc --arg c "Brief invariants (den-ag-design fleet): Write your report as a file, and deliver it through SubagentHandback if your tools include it, otherwise SendMessage to the orchestrator. Write scratch only under <scratchpad>/<agent-name>-private/. Never pkill -f, killall, or kill on pgrep -f output; kill only a PID captured with \$!. Wait on a \$! PID or a producer-written marker, always under timeout, never pgrep -f from the waiting shell. Take STATUS/heavy-lock.zsh once per heavy phase, never per command, with the whole command from STATUS/HEAVY-RUNS.md (HEAVY_JOB is required).${lib.optionalString capped " Run every nix eval/build/check under ${nixCap}; rc 137 under the cap is a finding."}" \
              '{hookSpecificOutput: {hookEventName: "SubagentStart", additionalContext: $c}}'
          '';
        };

        # Compaction summarizes the conversation; SessionStart(compact) stdout is re-added verbatim.
        # It carries this session's OWN state and where the law is reloaded from, both owned by the
        # project (STATUS/checkpoint.zsh, STATUS/REHYDRATE.md). Never a handoff's text: that is the
        # last close's, and it read as live work to every session, writer or not.
        home.file.".claude/checkpoint-resume.sh" = {
          executable = true;
          text = ''
            #!/usr/bin/env bash
            set -uo pipefail
            . "$HOME/.claude/gated.sh" 2>/dev/null || exit 0
            gated || exit 0
            checkpoint_status
            law_status
            exit 0
          '';
        };

        home.file.".claude/load-direnv.sh" = {
          executable = true;
          text = ''
            #!/usr/bin/env bash
            # Refresh the CLAUDE_ENV_FILE snapshot from direnv for the CURRENT directory.
            #
            # ★ THE HAZARD THIS SHAPE AVOIDS: evaluating direnv on every shell fork-bombs the host,
            # and an agent asked to fix it re-triggers the same loop. So this runs on exactly TWO
            # hook events — session start and directory change — and writes a SNAPSHOT the harness
            # then reads per shell. It never evaluates during a Bash call.
            set -uo pipefail
            snap="''${CLAUDE_ENV_FILE:-$HOME/.claude/direnv-snapshot.sh}"
            mkdir -p "$(dirname "$snap")"
            # No .envrc here: leave whatever the last directory established rather than blanking it,
            # so moving into an unmanaged directory does not strip the tools mid-task.
            [ -e .envrc ] || exit 0
            command -v direnv >/dev/null || exit 0
            tmp="$(mktemp)"
            if direnv export bash 2>/dev/null > "$tmp"; then
              # Write via temp+mv: a half-written snapshot is sourced by every later shell, so a
              # partial write is worse than a stale one.
              mv "$tmp" "$snap"
            else
              rm -f "$tmp"
            fi
            exit 0
          '';
        };
      };

    # Mutable local state — survives a home wipe, in /persist, NOT synced.
    # memory + projects are replicated (replicate.nix); they live here too so a
    # wipe doesn't force Syncthing to re-pull the whole set from peers.
    persistHome = {
      directories = [
        ".claude/memory"
        ".claude/projects"
        ".claude/plugins"
        ".claude/file-history"
        ".claude/tasks"
        ".claude/todos"
        ".claude/teams"
        ".claude/workflows"
        ".claude/backups"
        ".claude/sessions"
        ".claude/jobs"
      ];
      files = [
        ".claude/.credentials.json"
        ".claude/history.jsonl"
        # Not under .claude/ — CC's main state file: per-project history, MCP server
        # approvals, onboarding state, and the cached GrowthBook feature payload the
        # env flag above falls back to. With telemetry off that payload is never
        # refetched, so losing this file permanently disables every gated feature.
        ".claude.json"
      ];
    };

    # Regenerable scratch — /cache dataset, not backed up. Lost-on-wipe is fine.
    cacheHome = {
      directories = [
        ".claude/cache"
        ".claude/paste-cache"
        ".claude/session-env"
        ".claude/shell-snapshots"
        ".claude/statsig"
        ".claude/debug"
        ".claude/daemon"
        ".claude/ide"
      ];
      files = [
        ".claude/stats-cache.json"
        ".claude/mcp-needs-auth-cache.json"
        ".claude/.last-cleanup"
        ".claude/daemon.log"
      ];
    };

    # Tagged with the user, so a cluster hub can group the dirs it collects.
    replicateHome =
      { user, ... }:
      {
        user = user.name;
        directories = [
          ".claude/memory"
          ".claude/projects"
        ];
      };
  };
}
