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
#
# The defaults are cortex's lane (Codex teammates on sini/xmsg). Another host sets
# `settings` for its own lane: the harness (`codex` or `claude`, each one pinned program),
# the repository the dedicated clone follows, the budget, and whether its daemon admits
# executor teammates (`--svc-exe 'team_*=<xmsg-executor>'`) so their readiness registers.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  topConfig = config;
  # The cluster whose Mission Control drives executors over federation
  # (kubernetes/services/ai/mission-control.nix, settings.collector.remoteExecutors).
  mcCluster = lib.findFirst (
    cl: cl.settings.kubernetes.services.ai.mission-control.collector.enable or false
  ) null (builtins.attrValues (topConfig.den.clusters or { }));
  settingsOptions = {
    harness = mkOption {
      type = types.enum [
        "codex"
        "claude"
      ];
      default = "codex";
      description = "The one pinned program teammates run: codex-acp over codex, or claude-agent-acp over claude-code.";
    };
    pinId = mkOption {
      type = types.str;
      default = "codex-acp-v1";
      description = "Qualification pin id of the program.";
    };
    model = mkOption {
      type = types.attrsOf types.str;
      default = {
        provider = "openai";
        name = "gpt-6.2-sol";
      };
      description = "The model as the adapter reports it; readback must match before prompting.";
    };
    nativeModelId = mkOption {
      type = types.str;
      default = "gpt-6.2-sol";
      description = "The model id passed to the native program.";
    };
    nativeMode = mkOption {
      type = types.str;
      default = "agent-full-access";
      description = "The native permission mode of the owner-selected unsafe profile.";
    };
    repo = mkOption {
      type = types.str;
      default = "xmsg";
      description = "Workspace repo id, the project and the dedicated clone's directory name.";
    };
    upstream = mkOption {
      type = types.str;
      default = "https://github.com/sini/xmsg.git";
      description = "The repository the dedicated clone is made from and fetched.";
    };
    repository = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "An existing local repository the lane works from, used as is (never cloned or fetched); null makes the dedicated clone of `upstream`.";
    };
    baseRevision = mkOption {
      type = types.nullOr (types.strMatching "[0-9a-f]{40}");
      default = null;
      description = "The default base; null records the clone's origin/main once, at creation.";
    };
    approvedRoot = mkOption {
      type = types.str;
      default = "xmsg-teams";
      description = "Directory under the home where teammate worktrees are made.";
    };
    controlRevision = mkOption {
      type = types.ints.positive;
      default = 2;
      description = "control.revision; bump with any change to the control plane.";
    };
    maxWallMs = mkOption {
      type = types.ints.positive;
      default = 3600000;
      description = "A teammate's wall-clock budget.";
    };
    passEnv = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Variables the executor passes to the adapter (launch_environment.pass_env).";
    };
    beadsDirInWorktree = mkOption {
      type = types.bool;
      default = false;
      description = "Claude profiles only: each launch gets a private settings file with env.BEADS_DIR = <owned worktree>/.beads (claude_settings_env.beads_dir_in_worktree), so a writer in a fresh worktree uses that worktree's tracker DB.";
    };
    claudeAutoWithoutBypass = mkOption {
      type = types.bool;
      default = false;
      description = "Headless owner-unsafe Claude profile only (never the tmux profiles, which the owner policy check refuses): native mode auto without the bypassPermissions mode (claude_auto_without_bypass).";
    };
    autoInput = mkOption {
      type = types.bool;
      default = false;
      description = "bus.auto_input: automatic content input from the bus.";
    };
    listSocket = mkOption {
      type = types.bool;
      default = false;
      description = "Set bus.list_socket to this node's daemon HTTP socket, which the executor reads for handoff verification and for owner-started herdr panes (viewing or stopping those stays off until enabled in the executor's journal).";
    };
    tmuxTemplates = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Owner-attachable tmux teammates launched from Mission Control (xmsg
        docs/operations/owner-tmux-teammates): Codex and Claude TUIs in panes of a private
        tmux server, each offered twice, prompting in the pane or with full access
        (owner, 2026-12-05). Bump controlRevision when turning this on or off.
      '';
    };
    admitTeammates = mkOption {
      type = types.bool;
      default = false;
      description = "Admit executor teammates in this node's daemon (--svc-exe 'team_*=<xmsg-executor>').";
    };
    fleetInstance = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = "A second executor for this user on the fleet `xmsg` input with the module's default teams and the tmux prompting templates (cortex's set), beside a pinned lane executor. Its own state, runtime and lifecycle socket, units, tmux server and session prefix; no Mission Control grants and no `team_*` admission. The dispatch-parent profile points at it.";
      };
      name = mkOption {
        type = types.str;
        default = "xmsg-executor-fleet";
        description = "Unit, state-directory and runtime-directory name of the fleet instance.";
      };
      controlRevision = mkOption {
        type = types.ints.positive;
        default = 1;
        description = "The fleet instance's control revision (its own journal).";
      };
      sessionPrefix = mkOption {
        type = types.str;
        default = "xmsgf";
        description = "The fleet instance's tmux session prefix (distinct from the primary's `xmsg`).";
      };
    };
  };
  # The module's own defaults: the fleet instance's settings (cortex's template set).
  settingsDefaults = (lib.evalModules { modules = [ { options = settingsOptions; } ]; }).config;
in
{
  # The executor's adapters and runtimes, held at the llm-agents revision whose versions
  # match xmsg's qualified pins (claude-acp-v1 0.108.0/2.1.327, codex-acp-v1
  # 2.7.0/0.169.1, agy-acp-v1 1.5.10). check-config refuses any other version, so the
  # fleet's own llm-agents bump must not move them; bump this only with a re-qualification.
  flake-file.inputs.llm-agents-executor.url = "github:numtide/llm-agents.nix/aca6bfb2440503d090003b1064a44df8a8a54b5f";

  den.aspects.applications.dev.ai.agents.xmsg-executor = {
    settings = settingsOptions;

    homeLinux =
      {
        config,
        host,
        inputs',
        osConfig,
        pkgs,
        ...
      }:
      let
        s0 = host.settings.applications.dev.ai.agents.xmsg-executor;
        uid = toString osConfig.users.users.${config.home.username}.uid;
        laneInput =
          if lib.elem config.home.username (host.settings.applications.dev.ai.mcp.xmsg.laneUsers or [ ]) then
            "xmsg-lane"
          else
            host.settings.applications.dev.ai.mcp.xmsg.input or "xmsg";
        # One executor instance: the primary (`xmsg-executor`, this host's settings) or the
        # fleet instance beside a lane (settings.fleetInstance).
        instance =
          {
            name,
            s,
            xmsgInput,
            primary,
            tmuxSocket,
            sessionPrefix,
          }:
          let
            mc = mcCluster.settings.kubernetes.services.ai.mission-control.collector;
            # Mission Control's calls arrive as `remote:<collector>/<iss>#<sub>`, never as owner.
            remote =
              primary && mcCluster != null && lib.elem host.name mc.remoteExecutors && mc.ownerSubject != null;
            remotePrincipal = "remote:sini.collector/https://${
              topConfig.den.environments.${mcCluster.environment}.getDomainFor "kanidm"
            }/oauth2/openid/mission-control#${mc.ownerSubject}";
            executor = inputs'.${xmsgInput}.packages.xmsg-executor;
            # The out-of-band approval channel, under the spelling this host's executor takes:
            # xmsg #433 renamed it from "human"; a host held on an earlier release keeps the old names.
            approval =
              if xmsgInput == "xmsg-held" then
                {
                  socketKey = "human_socket";
                  credentialKey = "human_credential_file";
                  checkpointsKey = "human_checkpoints";
                  reviewMode = "human_only";
                  socket = "human.sock";
                  credential = "human-proof";
                  name = "human";
                }
              else
                {
                  socketKey = "approval_socket";
                  credentialKey = "approval_credential_file";
                  checkpointsKey = "approval_checkpoints";
                  reviewMode = "approval_channel_only";
                  socket = "approval.sock";
                  credential = "approval-proof";
                  name = "approval";
                };
            # Each harness's adapter and native executable (the pins hashed below).
            programPaths = {
              codex = {
                adapter = "${inputs'.llm-agents-executor.packages.codex-acp}/bin/codex-acp";
                native = "${inputs'.llm-agents-executor.packages.codex}/bin/codex";
              };
              claude = {
                adapter = "${inputs'.llm-agents-executor.packages.claude-agent-acp}/bin/claude-agent-acp";
                native = "${inputs'.llm-agents-executor.packages.claude-code}/bin/claude";
              };
              # agy serves ACP itself (`agy acp`): one executable is both.
              agy = {
                adapter = "${inputs'.llm-agents-executor.packages.antigravity-cli}/bin/agy";
                native = "${inputs'.llm-agents-executor.packages.antigravity-cli}/bin/agy";
              };
            };
            versions = {
              codex = {
                adapter = inputs'.llm-agents-executor.packages.codex-acp.version;
                runtime = inputs'.llm-agents-executor.packages.codex.version;
              };
              claude = {
                adapter = inputs'.llm-agents-executor.packages.claude-agent-acp.version;
                runtime = inputs'.llm-agents-executor.packages.claude-code.version;
              };
              agy = {
                adapter = inputs'.llm-agents-executor.packages.antigravity-cli.version;
                runtime = inputs'.llm-agents-executor.packages.antigravity-cli.version;
              };
            };
            xmsg = config.programs.xmsg.package;
            # Where the daemon's sockets are pinned, take them from the same option, never from
            # `xmsg doctor` (which can report the managed directory the daemon no longer uses).
            socketsDir = config.programs.xmsg.server.sockets.dir;
            home = config.home.homeDirectory;
            state = "${config.xdg.stateHome}/${name}";
            owned = s.repository == null;
            repository = if owned then "${state}/repos/${s.repo}" else s.repository;
            inherit (s) upstream;
            environmentId = "${host.name}-headless";
            git = "${pkgs.git}/bin/git";
            # The service's git sees no user config, so certificates come from the system.
            gitEnv = "GIT_SSL_CAINFO=/etc/ssl/certs/ca-certificates.crt GIT_CONFIG_GLOBAL=/dev/null";
            fetch = pkgs.writeShellScript "${name}-fetch" ''
              set -eu
              [ -d ${repository}/.git ] || exit 0
              env ${gitEnv} ${git} -C ${repository} fetch --quiet --prune origin
            '';
            approvedRoot = "${home}/${s.approvedRoot}";

            # The model as the adapter reports it; the executor requires that readback to
            # match before prompting.
            inherit (s) model nativeModelId nativeMode;
            unobserved = {
              state = "unknown";
              reason = "owner trust: not observed";
            };

            # The owner-attachable tmux templates: a team and profile per harness and permission
            # mode, each selecting a named mode (`program_mode`) of its harness's one qualified pin.
            tmuxUnqualified = {
              state = "unknown";
              reason = "native TUI protections are not qualified by check-config";
            };
            tmuxTemplates = [
              {
                team = "codex-tmux";
                harness = "codex";
                # Codex registers on the bus only after its first turn.
                starter = true;
                mode = "prompting";
                full = false;
                nativeMode = "agent";
                model = {
                  provider = "openai";
                  name = "gpt-6.2-sol";
                };
                nativeModelId = "gpt-6.2-sol";
                terminal = [
                  "--no-daemon"
                  "--model"
                  "gpt-6.2-sol"
                  "--sandbox"
                  "workspace-write"
                  "--ask-for-approval"
                  "on-request"
                ];
              }
              {
                team = "codex-tmux-full";
                harness = "codex";
                # Codex registers on the bus only after its first turn.
                starter = true;
                mode = "full-access";
                full = true;
                nativeMode = "agent-full-access";
                model = {
                  provider = "openai";
                  name = "gpt-6.2-sol";
                };
                nativeModelId = "gpt-6.2-sol";
                terminal = [
                  "--no-daemon"
                  "--model"
                  "gpt-6.2-sol"
                  "--sandbox"
                  "danger-full-access"
                  "--ask-for-approval"
                  "never"
                ];
              }
              {
                team = "claude-tmux";
                harness = "claude";
                mode = "prompting";
                full = false;
                # ACP's mode for a safe Claude profile is "default" (the executor and
                # claude-agent-acp refuse "manual"); the TUI prompts via --permission-mode below.
                nativeMode = "default";
                model = {
                  provider = "anthropic";
                  name = "claude-opus-5-5";
                };
                nativeModelId = "opus";
                terminal = [
                  "--model"
                  "opus"
                  "--permission-mode"
                  "manual"
                ];
              }
              {
                team = "claude-tmux-full";
                harness = "claude";
                mode = "full-access";
                full = true;
                nativeMode = "bypassPermissions";
                model = {
                  provider = "anthropic";
                  name = "claude-opus-5-5";
                };
                nativeModelId = "opus";
                terminal = [
                  "--model"
                  "opus"
                  "--permission-mode"
                  "bypassPermissions"
                ];
              }
              # agy: a cold starter types a fixed line once its composer appears; /exit closes it.
              # The full-access variant passes check-config but its end-to-end launch is not yet
              # verified upstream (xmsg #446).
              {
                team = "agy-tmux";
                harness = "agy";
                mode = "prompting";
                full = false;
                nativeMode = "default";
                model = agyModel;
                nativeModelId = agyModel.name;
                terminal = [
                  "--model"
                  agyModel.name
                  "--sandbox"
                ];
                quitKeys = agyQuit;
                starter = true;
                # Noninteractive approval for xmsg MCP operations only (owner, 2026-12-14; xmsg
                # #759): permissions.allow = ["mcp(xmsg/*)"], everything else stays request-review.
                # xmsg's daemon ACLs and execution bindings remain the permission source.
                agyXmsgMcpAllow = true;
              }
              {
                team = "agy-tmux-full";
                harness = "agy";
                mode = "full-access";
                full = true;
                nativeMode = "default";
                model = agyModel;
                nativeModelId = agyModel.name;
                terminal = [
                  "--model"
                  agyModel.name
                  "--dangerously-skip-permissions"
                ];
                quitKeys = agyQuit;
                starter = true;
              }
            ];
            agyModel = {
              provider = "google";
              name = "gemini-4-hydrogen-medium";
            };
            agyQuit = [
              "/exit"
              "Enter"
            ];
            tmux = lib.optionals s.tmuxTemplates tmuxTemplates;
            # The qualified pins; a host's own harness keeps its configured pin.
            pinFor =
              harness:
              if harness == s.harness then
                s.pinId
              else
                {
                  codex = "codex-acp-v1";
                  claude = "claude-acp-v1";
                  agy = "agy-acp-v1";
                }
                .${harness};
            tmuxProfile = t: "${t.team}-owner";
            tmuxMode = t: if t.full then "unsafe" else "safe";
            tmuxGrants = lib.concatMap (
              t:
              map
                (verb: {
                  principal = "owner";
                  inherit verb;
                  target = {
                    kind = "team";
                    team_id = t.team;
                  };
                })
                [
                  "dispatch"
                  "stop"
                  "status"
                  "result"
                ]
            ) tmux;
            tmuxProfiles = map (t: {
              id = tmuxProfile t;
              revision = "1";
              project = s.repo;
              inherit (t) harness;
              environment = t.team;
              mode = tmuxMode t;
              enabled = true;
              owner_selected = true;
            }) tmux;
            tmuxDefaults = map (t: {
              team_id = t.team;
              profile_id = tmuxProfile t;
              lifecycle_verbs = [
                "stop"
                "status"
                "result"
              ];
              resolved = {
                inherit (t) harness model;
                program_mode = t.mode;
                environment = {
                  id = t.team;
                  executor = "local";
                  host = host.name;
                  project = s.repo;
                  profile = tmuxProfile t;
                  backend.multiplexer.adapter = "tmux";
                };
                profile = {
                  mode = tmuxMode t;
                  owner_selection_required = t.full;
                  protections = {
                    hard_denials = tmuxUnqualified;
                    ${approval.checkpointsKey} = tmuxUnqualified;
                  };
                };
                qualification = {
                  pin_id = pinFor t.harness;
                  adapter_version = versions.${t.harness}.adapter;
                  runtime_version = versions.${t.harness}.runtime;
                  protocol_version = 1;
                  profile = tmuxMode t;
                  native_mode = t.nativeMode;
                  review_mode = approval.reviewMode;
                  protocol_schema = "acp-v1";
                  inherit (t) model;
                  effective_config_digest = builtins.concatStringsSep "" (builtins.genList (_: "0") 64);
                };
                workspace = {
                  repo_identity = s.repo;
                  base_revision = null;
                  destination_selector = "owned";
                  context_refs = [ ];
                  patch_ref = null;
                };
                required_capabilities = [ ];
                budget = {
                  worker_slots = 2;
                  reviewer_slots = 0;
                  max_wall_ms = 3600000;
                  max_content_bytes = 1048576;
                  max_prompt_turns = 16;
                };
              };
            }) tmux;
            tmuxModes =
              harness:
              lib.listToAttrs (
                map (t: {
                  name = t.mode;
                  value = {
                    native_mode = t.nativeMode;
                    profile = tmuxMode t;
                    terminal = {
                      arguments = t.terminal;
                      quit_keys =
                        t.quitKeys or [
                          "C-c"
                          "C-c"
                        ];
                    }
                    // lib.optionalAttrs (t.starter or false) { starter = true; }
                    // lib.optionalAttrs (t.agyXmsgMcpAllow or false) { agy_xmsg_mcp_allow = true; };
                  };
                }) (lib.filter (t: t.harness == harness) tmux)
              );
            # The harnesses the tmux templates add beyond the host's own, each with one program
            # whose original settings are its prompting mode's.
            extraHarnesses = lib.subtractLists [ s.harness ] (lib.unique (map (t: t.harness) tmux));
            tmuxPrograms = map (
              harness:
              let
                t = lib.findFirst (t: t.harness == harness && !t.full) null tmux;
              in
              {
                pin_id = pinFor harness;
                adapter = null;
                native = null;
                arguments = lib.optionals (harness == "agy") [ "acp" ];
                native_mode = t.nativeMode;
                inherit (t) model;
                native_model_id = t.nativeModelId;
                modes = tmuxModes harness;
              }
            ) extraHarnesses;
            # Each program's adapter and native, in `programs` order, hashed by `template`.
            programExecutables = map (h: programPaths.${h}) ([ s.harness ] ++ extraHarnesses);

            # Everything but the executable pins and the start-time values.
            static = {
              version = 1;
              owner_trust = true;
              control = {
                # cortex 2: the workspace moved to the dedicated clone.
                # +1 while Mission Control drives this executor remotely: adopting its grants.
                revision = s.controlRevision + (if remote then 1 else 0);
                local_host = host.name;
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
                    ]
                  ++ tmuxGrants
                  ++ lib.optionals remote (
                    # Every session on this executor, whoever launched it (node_sessions admits
                    # only these verbs), and launching any of the teams.
                    map
                      (verb: {
                        principal = remotePrincipal;
                        inherit verb;
                        target.kind = "node_sessions";
                      })
                      [
                        "status"
                        "result"
                        "stop"
                        "approve"
                        "events"
                        "pane"
                      ]
                    ++ map (team: {
                      principal = remotePrincipal;
                      verb = "dispatch";
                      target = {
                        kind = "team";
                        team_id = team;
                      };
                    }) ([ "owner" ] ++ map (t: t.team) tmux)
                  );
                profiles = [
                  (
                    {
                      id = "owner-unsafe";
                      revision = "1";
                      project = s.repo;
                      inherit (s) harness;
                      environment = environmentId;
                      mode = "unsafe";
                      enabled = true;
                      owner_selected = true;
                    }
                    // lib.optionalAttrs s.beadsDirInWorktree {
                      claude_settings_env.beads_dir_in_worktree = true;
                    }
                    // lib.optionalAttrs s.claudeAutoWithoutBypass {
                      claude_auto_without_bypass = true;
                    }
                  )
                ]
                ++ tmuxProfiles;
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
                      inherit (s) harness;
                      inherit model;
                      environment = {
                        id = environmentId;
                        executor = "local";
                        host = host.name;
                        backend = "headless";
                        project = s.repo;
                        profile = "owner-unsafe";
                      };
                      profile = {
                        mode = "unsafe";
                        owner_selection_required = true;
                        protections = {
                          hard_denials = unobserved;
                          ${approval.checkpointsKey} = unobserved;
                        };
                      };
                      qualification = {
                        pin_id = s.pinId;
                        adapter_version = versions.${s.harness}.adapter;
                        runtime_version = versions.${s.harness}.runtime;
                        protocol_version = 1;
                        profile = "unsafe";
                        native_mode = nativeMode;
                        review_mode = approval.reviewMode;
                        protocol_schema = "acp-v1";
                        inherit model;
                        # Not compared under owner trust: both sides come from this file.
                        effective_config_digest = builtins.concatStringsSep "" (builtins.genList (_: "0") 64);
                      };
                      workspace = {
                        repo_identity = s.repo;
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
                        max_wall_ms = s.maxWallMs;
                        max_content_bytes = 1048576;
                        max_prompt_turns = 16;
                      };
                    };
                  }
                ]
                ++ tmuxDefaults;
              }
              // lib.optionalAttrs s.tmuxTemplates {
                # The tmux panes' approval prompts are answered in the pane; Mission Control's
                # Approve/Deny goes through the approval channel.
                approval = {
                  approvers = [ { kind = "operator"; } ];
                  notify = [ ];
                };
              };
              programs = [
                (
                  {
                    pin_id = s.pinId;
                    adapter = null;
                    native = null;
                    arguments = [ ];
                    native_mode = nativeMode;
                    inherit model;
                    native_model_id = nativeModelId;
                  }
                  // lib.optionalAttrs (tmuxModes s.harness != { }) { modes = tmuxModes s.harness; }
                )
              ]
              ++ tmuxPrograms;
              workspaces = [
                {
                  repo_id = s.repo;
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
              }
              // lib.optionalAttrs (s.passEnv != [ ] || s.tmuxTemplates) {
                pass_env = lib.unique (
                  s.passEnv
                  ++ lib.optionals s.tmuxTemplates [
                    "LANG"
                    "XDG_RUNTIME_DIR"
                    "XMSG_AGENT_SOCK"
                    "XMSG_HTTP_SOCK"
                    "XMSG_REGISTER_SOCK"
                  ]
                );
              };
              paths = {
                journal = "${state}/journal";
                runtime_root = "${state}/runtime";
                owner_credential_file = "${state}/owner-proof";
                ${approval.credentialKey} = "${state}/${approval.credential}";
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
                (
                  if !s.tmuxTemplates then
                    ''
                      adapter=$(readlink -f ${programPaths.${s.harness}.adapter})
                      native=$(readlink -f ${programPaths.${s.harness}.native})
                      jq --arg adapter "$adapter" --arg adapterSha "$(sha256sum "$adapter" | cut -c1-64)" \
                         --arg native "$native" --arg nativeSha "$(sha256sum "$native" | cut -c1-64)" \
                        '.programs[0].adapter = { path: $adapter, sha256: $adapterSha }
                         | .programs[0].native = { path: $native, sha256: $nativeSha }' \
                        "$staticPath" > $out
                    ''
                  else
                    ''
                      pin() { p=$(readlink -f "$1"); jq -n --arg p "$p" --arg h "$(sha256sum "$p" | cut -c1-64)" '{path: $p, sha256: $h}'; }
                      cp "$staticPath" cfg.json
                      i=0
                      ${lib.concatMapStrings (e: ''
                        jq --argjson a "$(pin ${e.adapter})" --argjson n "$(pin ${e.native})" --argjson i $i \
                          '.programs[$i].adapter = $a | .programs[$i].native = $n' cfg.json > next.json
                        mv next.json cfg.json
                        i=$((i + 1))
                      '') programExecutables}
                      jq --argjson tmux "$(pin ${pkgs.tmux}/bin/tmux)" \
                         --argjson run "$(pin ${osConfig.systemd.package}/bin/systemd-run)" \
                        '.multiplexers = [{ adapter: "tmux", executable: $tmux, socket: ${
                          if tmuxSocket == null then "null" else builtins.toJSON tmuxSocket
                        }, session_prefix: "${sessionPrefix}", systemd_run: $run, observe_pane: true }]' \
                        cfg.json > $out
                    ''
                );

            prepare = pkgs.writeShellScript "${name}-prepare" ''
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
              rt="$XDG_RUNTIME_DIR/${name}"
              mkdir -p "$st/runtime" "$rt" ${approvedRoot}
              chmod 700 "$st" "$st/runtime" "$rt" ${approvedRoot}
              # 32 random bytes as 64 hex characters, no newline (32..128 bytes, owner != ${approval.name}).
              for f in owner-proof ${approval.credential}; do
                [ -s "$st/$f" ] || head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$st/$f"
              done
              ${
                if owned then
                  ''
                    # The dedicated clone: made once, then only fetched. Its origin/main at
                    # creation is the configured default base, recorded once and never rewritten.
                    if [ ! -d ${repository}/.git ]; then
                      mkdir -p "$st/repos"
                      chmod 700 "$st/repos"
                      env ${gitEnv} git clone --quiet ${upstream} ${repository}
                      ${
                        if s.baseRevision != null then
                          ''echo ${s.baseRevision} > "$st/base-revision"''
                        else
                          ''git -C ${repository} rev-parse --verify origin/main > "$st/base-revision"''
                      }
                    else
                      env ${gitEnv} git -C ${repository} fetch --quiet --prune origin \
                        || echo "xmsg-executor: fetch failed; starting with the commits already present" >&2
                    fi
                  ''
                else
                  ''
                    # The lane's own repository, used as is: it must exist. Its main when first
                    # seen is the default base, recorded once and never rewritten.
                    if [ ! -d ${repository}/.git ]; then
                      echo "xmsg-executor: ${repository} is not a git repository" >&2
                      exit 1
                    fi
                    [ -s "$st/base-revision" ] || ${
                      if s.baseRevision != null then
                        ''echo ${s.baseRevision} > "$st/base-revision"''
                      else
                        ''git -C ${repository} rev-parse --verify main > "$st/base-revision"''
                    }
                  ''
              }
              base=$(cat "$st/base-revision")
              case "$base" in
                *[!0-9a-f]* | "") echo "xmsg-executor: $st/base-revision is not a commit id" >&2; exit 1 ;;
              esac
              ${
                if socketsDir != null then
                  ''
                    # The daemon's sockets are pinned (programs.xmsg.server.sockets.dir).
                    agent=${socketsDir}/agent.sock
                    register=${socketsDir}/register.sock
                  ''
                else
                  ''
                    doctor=$(${xmsg}/bin/xmsg doctor 2>&1 || true)
                    agent=$(printf '%s\n' "$doctor" | sed -n 's/^checked socket\.agent: //p')
                    register=$(printf '%s\n' "$doctor" | sed -n 's/^checked socket\.register: //p')
                  ''
              }
              # At boot xmsg.service is "started" before it binds its sockets (bitstream,
              # 2026-12-18: prepare ran ~2 s early and failed); wait for them, bounded.
              for _ in $(seq 30); do
                [ -S "$agent" ] && [ -S "$register" ] && break
                sleep 1
              done
              if [ ! -S "$agent" ] || [ ! -S "$register" ]; then
                echo "xmsg-executor: this node's xmsg daemon sockets were not found" >&2
                exit 1
              fi
              ${lib.optionalString s.listSocket ''
                # The daemon binds its HTTP socket beside the agent socket.
                http=''${agent%/*}/http.sock
                for _ in $(seq 30); do
                  [ -S "$http" ] && break
                  sleep 1
                done
                [ -S "$http" ] || { echo "xmsg-executor: this node's xmsg daemon HTTP socket was not found" >&2; exit 1; }
              ''}jq --arg rt "$rt" --arg base "$base" --arg agent "$agent" --arg register "$register"${lib.optionalString s.listSocket " --arg http \"$http\""} '
                .paths += {
                  lifecycle_socket: ($rt + "/lifecycle.sock"),
                  owner_socket: ($rt + "/owner.sock"),
                  ${approval.socketKey}: ($rt + "/${approval.socket}"),
                  attribution_socket: ($rt + "/attribution.sock")
                }
                | .workspaces[0].base_revision = $base
                ${
                  if s.tmuxTemplates then
                    ''
                      | .control.defaults[].resolved.workspace.base_revision = $base
                                  | .multiplexers[0].socket = ($rt + "/tmux.sock")''
                  else
                    "| .control.defaults[0].resolved.workspace.base_revision = $base"
                }
                | .bus = { node: "${config.home.username}.${host.name}", register_socket: $register, agent_socket: $agent, auto_input: ${lib.boolToString s.autoInput}${lib.optionalString s.listSocket ", list_socket: $http"} }
              ' ${template} > "$st/config.json.new"
              chmod 600 "$st/config.json.new"
              mv -f "$st/config.json.new" "$st/config.json"
              ${executor}/bin/xmsg-executor check-config --config "$st/config.json"
            '';
          in
          {
            # claude-teams: the dispatch parent whose xmsg MCP gets the local teams tools through this
            # executor's lifecycle socket (pkgs/by-name/claude-teams), on every host with the executor.
            home.packages = lib.optionals primary [
              executor
              pkgs.local.claude-teams
            ];

            # Codex's TUI stops at its first-run folder-trust dialog until the repository root
            # is trusted, so a tmux teammate never reaches its composer. Every teammate worktree
            # shares the clone's root; the owner already runs full-access teammates on it.
            programs.codex.settings.projects.${repository}.trust_level = lib.mkIf (
              s.tmuxTemplates && lib.any (t: t.harness == "codex") tmux
            ) "trusted";

            # Forward Mission Control's federated executor calls to this executor, including
            # remote Approve/Deny through the node-local approval channel (its credential never
            # leaves this host). Absolute paths: the module refuses relative ones.
            programs.xmsg.server.executorForward = lib.mkIf remote (
              let
                rt = "/run/user/${uid}/${name}";
              in
              {
                socket = "${rt}/lifecycle.sock";
                approvalSocket = "${rt}/${approval.socket}";
                approvalCredentialFile = "${state}/${approval.credential}";
              }
            );

            programs.xmsg.server.svcExe = lib.mkIf (primary && s.admitTeammates) {
              "team_*" = "${executor}/bin/xmsg-executor";
              # The executor also registers the stall-notice service; without it the bus
              # refuses that registration (xmsg reference/executor-contracts.mdx).
              "executor-stall-notices" = "${executor}/bin/xmsg-executor";
            };

            # A dispatch's base is current origin/main, so the clone must already have it.
            systemd.user.services."${name}-fetch" = lib.mkIf owned {
              Unit.Description = "Fetch xmsg-executor's dedicated ${s.repo} clone";
              Service = {
                Type = "oneshot";
                ExecStart = "${fetch}";
              };
            };
            systemd.user.timers."${name}-fetch" = lib.mkIf owned {
              Unit.Description = "Fetch xmsg-executor's dedicated ${s.repo} clone every 5 minutes";
              Timer = {
                OnBootSec = "2min";
                OnUnitActiveSec = "5min";
              };
              Install.WantedBy = [ "timers.target" ];
            };

            systemd.user.services.${name} = {
              Unit = {
                Description = "xmsg-executor: owner-trust lifecycle broker for the owner's teammates";
                After = [ "xmsg.service" ];
                Wants = [ "xmsg.service" ];
                # A start that keeps failing stops after 5 tries instead of looping.
                StartLimitIntervalSec = 300;
                StartLimitBurst = 5;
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
      in
      lib.mkMerge (
        [
          (instance {
            name = "xmsg-executor";
            s = s0;
            xmsgInput = laneInput;
            primary = true;
            tmuxSocket = null;
            sessionPrefix = "xmsg";
          })
        ]
        ++ lib.optional s0.fleetInstance.enable (instance {
          inherit (s0.fleetInstance) name sessionPrefix;
          s = settingsDefaults // {
            tmuxTemplates = true;
            inherit (s0.fleetInstance) controlRevision;
          };
          xmsgInput = host.settings.applications.dev.ai.mcp.xmsg.input or "xmsg";
          primary = false;
          tmuxSocket = "/run/user/${uid}/${s0.fleetInstance.name}/tmux.sock";
        })
      );
  };
}
