# The teams v1 pilot (xmsg-lywe.2) on an isolated bus: a second xmsg daemon and a second
# xmsg-executor for the owner, beside (never instead of) the main pair.
#
# - `xmsg-pilot`: `xmsg serve` with its own database, sockets and sessions directory, no
#   federation listener and no peers, so nothing outside this host user reaches it and it
#   reads none of the main bus's sessions. It forwards executor calls to the pilot executor
#   (`--executor-forward-socket`), for a test Mission Control that points only at this pair.
# - `xmsg-executor-pilot`: owner trust, its bus on the pilot daemon, and only SAFE profiles
#   (Artemis's F3 acceptance: SAFE, human-only, bus isolation): a Claude parent (Sonnet,
#   claude-acp-v1) and up to two Codex teammates (codex-acp-v1), each on the held, qualified
#   pins (agents/xmsg-executor.nix, llm-agents-executor). agy is out of this pilot: it has no
#   approval-channel-only mode, so it launches only under an owner-selected UNSAFE profile.
# - One workspace: a scratch repository made once (one empty commit) under
#   ~/Documents/repos/sini/.scratch/lywe-pilot, with teammate worktrees beside it.
#
# With `testMissionControl` (default off; Artemis's acceptance first), a test Mission Control
# drives this pair over the same executorForward path the live one uses: the pilot daemon
# listens for federation on 127.0.0.1 only and admits exactly one peer, `mc-pilot.cortex`,
# whose certificate the same scratch CA signed; `xmsg-mc-pilot` serves on 127.0.0.1:9431
# (reached through `ssh -L 9431:127.0.0.1:9431 cortex`), signing in through its own Kanidm
# client `mission-control-pilot`. Neither the pilot nor mc-pilot is in xmsg-fleet.nix, and
# no real node trusts the scratch CA. Design: xmsg-design
# reports/xmsg/xmsg-lywe-pilot-test-mc-scout-v0.md sections 4 and 5.
{ lib, config, ... }:
let
  inherit (lib) mkOption types;
  prod = config.den.environments.${config.den.clusters.axon.environment};
  kanidmIss = "https://${prod.getDomainFor "kanidm"}/oauth2/openid/mission-control-pilot";
  # json's kanidm person UUID (the owner `sub`, as in clusters/axon.nix).
  ownerSub = "b01ebf55-9b81-4d78-a308-8c2b9e5b46c0";
  ownerMail =
    let
      u = config.den.users.registry.json or { };
    in
    if (u.identity.email or null) != null then u.identity.email else "json@${prod.email.domain}";
in
{
  den.aspects.applications.dev.ai.agents.xmsg-pilot = {
    settings = {
      scratchDir = mkOption {
        type = types.str;
        default = "Documents/repos/sini/.scratch/lywe-pilot";
        description = "The pilot's directory under the home: `repo` (the scratch repository) and `worktrees` (the approved root).";
      };
      controlRevision = mkOption {
        type = types.ints.positive;
        default = 1;
        description = "The pilot executor's control.revision; bump with any change to its control plane.";
      };
      compactCodexEnabled = mkOption {
        type = types.bool;
        default = false;
        description = "Enable manual context compaction for managed Codex on the pilot executor only.";
      };
      compactClaudeEnabled = mkOption {
        type = types.bool;
        default = false;
        description = "Enable manual context compaction for managed Claude (claude-acp) on the pilot executor only.";
      };
      maxWallMs = mkOption {
        type = types.ints.positive;
        default = 1800000;
        description = "Each pilot session's wall-clock budget (30 minutes).";
      };
      testMissionControl = mkOption {
        type = types.bool;
        default = false;
        description = "Run the loopback test Mission Control (xmsg-mc-pilot) against this pair, with the pilot daemon's loopback federation listener and the `mission-control-pilot` Kanidm client.";
      };
      codexTeammates = mkOption {
        type = types.ints.between 1 2;
        default = 2;
        description = "Concurrent Codex teammates (the pilot's cap: two teammates and one parent).";
      };
    };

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
        s = host.settings.applications.dev.ai.agents.xmsg-pilot;
        held = inputs'.llm-agents-executor.packages;
        executor = inputs'.xmsg.packages.xmsg-executor;
        xmsg = config.programs.xmsg.package;

        home = config.home.homeDirectory;
        uid = toString osConfig.users.users.${config.home.username}.uid;
        rt = "/run/user/${uid}";
        busDir = "${rt}/xmsg-pilot";
        execRt = "${rt}/xmsg-executor-pilot";
        daemonState = "${config.xdg.stateHome}/xmsg-pilot";
        state = "${config.xdg.stateHome}/xmsg-executor-pilot";
        scratch = "${home}/${s.scratchDir}";
        repository = "${scratch}/repo";
        approvedRoot = "${scratch}/worktrees";
        repo = "lywe-pilot";
        # The pilot daemon's own node name, from its scratch certificate's SPIFFE URI
        # (`.../host/<host>/user/<user>` gives `<user>.<host>`); without --fed-cert it would
        # take the main daemon's `<user>.<host>`.
        pilotUser = "${config.home.username}-pilot";
        node = "${pilotUser}.${host.name}";
        pki = "${daemonState}/pki";
        trustDomain = "spiffe://lywe-pilot.invalid/host/${host.name}/user";
        mcPeer = "mc-pilot.${host.name}";
        fedPort = "7789";
        mcPort = "9431";
        mcState = "${config.xdg.stateHome}/xmsg-mc-pilot";
        mcOn = s.testMissionControl;
        # The one peer the pilot daemon admits: the test Mission Control. `address` is a dead
        # loopback placeholder the loader requires on an entry that is not observe-only.
        peersFile = pkgs.writeText "xmsg-pilot-peers.json" (
          builtins.toJSON {
            peers.${mcPeer} = {
              address = "127.0.0.1:9";
              ca = "${pki}/ca.crt";
              identities = [ "${trustDomain}/mc-pilot" ];
              allow = [
                "observe"
                "executor_observe"
                "execute"
                "approve"
              ];
            };
          }
        );
        mcConfig = pkgs.writeText "xmsg-mc-pilot.json" (
          builtins.toJSON {
            client_cert = "${pki}/mc-pilot.crt";
            client_key = "${pki}/mc-pilot.key";
            sources = [
              {
                inherit node;
                address = "127.0.0.1:${fedPort}";
                ca = "${pki}/ca.crt";
                identity = "${trustDomain}/${pilotUser}";
                labels = false;
              }
            ];
            web_tls = {
              cert = "${pki}/web.crt";
              key = "${pki}/web.key";
            };
            mission_control = {
              public_origin = "https://localhost:${mcPort}";
              redirect_uri = "https://localhost:${mcPort}/login/callback";
              issuer = kanidmIss;
              client_id = "mission-control-pilot";
              client_secret_file = osConfig.age.secrets.mission-control-pilot-oidc-client-secret.path;
              allowlist_file = osConfig.age.secrets.mission-control-pilot-allowlist.path;
              native_client_id = "xmsg-tui-pilot";
              request_offline_access = false;
              # The /next/ preview UI, as on the live MC (owner's preview ruling, 2026-12-12).
              preview_next = true;
              remote_executors = [
                {
                  inherit node;
                  observe = true;
                  poll_ms = 5000;
                  actor = {
                    iss = kanidmIss;
                    sub = ownerSub;
                  };
                  commands = [
                    "dispatch"
                    "stop"
                    "decide"
                  ];
                }
              ];
            };
          }
        );
        remotePrincipal = "remote:${mcPeer}/${kanidmIss}#${ownerSub}";
        environmentId = "${host.name}-pilot-headless";

        sockets = {
          agent = "${busDir}/agent.sock";
          register = "${busDir}/register.sock";
          http = "${busDir}/http.sock";
        };

        unobserved = {
          state = "unknown";
          reason = "owner trust: not observed";
        };

        programs = {
          claude = {
            pin = "claude-acp-v1";
            adapter = "${held.claude-agent-acp}/bin/claude-agent-acp";
            native = "${held.claude-code}/bin/claude";
            adapterVersion = held.claude-agent-acp.version;
            runtimeVersion = held.claude-code.version;
            nativeMode = "default";
            model = {
              provider = "anthropic";
              name = "claude-sonnet-5-5";
            };
            nativeModelId = "sonnet";
          };
          codex = {
            pin = "codex-acp-v1";
            adapter = "${held.codex-acp}/bin/codex-acp";
            native = "${held.codex}/bin/codex";
            adapterVersion = held.codex-acp.version;
            runtimeVersion = held.codex.version;
            # codex-acp-v1 takes only read-only | workspace-write (xmsg acp/codex.rs); "agent"
            # made every headless pilot-codex spawn fail in configure (xmsg-yo25.2).
            nativeMode = "workspace-write";
            model = {
              provider = "openai";
              name = "gpt-6.2-sol";
            };
            nativeModelId = "gpt-6.2-sol";
          };
        };

        teams = [
          {
            team = "pilot-parent";
            harness = "claude";
            slots = 1;
          }
          {
            team = "pilot-codex";
            harness = "codex";
            slots = s.codexTeammates;
          }
        ];
        profileId = t: "${t.team}-safe";
        compactOn = {
          codex = s.compactCodexEnabled;
          claude = s.compactClaudeEnabled;
        };

        # A SAFE Codex worker in a tmux pane (xmsg-lywe.21): a Teams assignment needs a
        # replyable brief, which the executor only gives a tmux backend. It selects the Codex
        # program's `prompting` mode (the main codex-tmux template's) on the scratch repo.
        tmuxTeam = {
          team = "pilot-codex-tmux";
          harness = "codex";
          slots = s.codexTeammates;
          adapter = "tmux";
          compact = true;
          mode = "prompting";
          terminal = [
            "--no-daemon"
            "--model"
            programs.codex.nativeModelId
            "--sandbox"
            "workspace-write"
            "--ask-for-approval"
            "on-request"
            # Codex starts its MCP servers with a scrubbed environment, so the worker's xmsg
            # child would reach the MAIN bus; forward the pilot's sockets (xmsg-lywe.22).
            "-c"
            ''mcp_servers.xmsg.env_vars=["XMSG_AGENT_SOCK","XMSG_REGISTER_SOCK","XMSG_HTTP_SOCK"]''
          ];
        };
        # The same worker in a herdr pane, for the live check of the herdr backend: its own
        # `xmsg-pilot` herdr session (never the owner's default one), and no `compact`.
        herdrTeam = tmuxTeam // {
          team = "pilot-codex-herdr";
          adapter = "herdr";
          compact = false;
        };
        muxTeams = [
          tmuxTeam
          herdrTeam
        ];
        tmuxUnqualified = {
          state = "unknown";
          reason = "native TUI protections are not qualified by check-config";
        };

        static = {
          version = 1;
          owner_trust = true;
          control = {
            revision = s.controlRevision;
            compact_codex_enabled = s.compactCodexEnabled;
            compact_claude_enabled = s.compactClaudeEnabled;
            local_host = host.name;
            grants =
              lib.concatMap (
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
                    "send"
                    "interrupt"
                    "resume"
                    "stop"
                    "status"
                    "result"
                    "compact"
                  ]
              ) teams
              ++ lib.concatMap (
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
                  (
                    [
                      "dispatch"
                      "stop"
                      "status"
                      "result"
                    ]
                    ++ lib.optional t.compact "compact"
                  )
              ) muxTeams
              # The test Mission Control's owner, through executorForward: launch and stop the
              # parent only (it dispatches its teammates), and read, approve and watch every
              # session (node_sessions refuses dispatch).
              ++ lib.optionals mcOn (
                map
                  (verb: {
                    principal = remotePrincipal;
                    inherit verb;
                    target = {
                      kind = "team";
                      team_id = "pilot-parent";
                    };
                  })
                  [
                    "dispatch"
                    "status"
                    "result"
                    "stop"
                  ]
                ++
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
                    ]
              );
            profiles =
              map (t: {
                id = profileId t;
                revision = "1";
                project = repo;
                inherit (t) harness;
                environment = environmentId;
                mode = "safe";
                enabled = true;
                owner_selected = false;
              }) teams
              ++ map (t: {
                id = profileId t;
                revision = "1";
                project = repo;
                inherit (t) harness;
                environment = t.team;
                mode = "safe";
                enabled = true;
                owner_selected = false;
              }) muxTeams;
            defaults =
              map (
                t:
                let
                  p = programs.${t.harness};
                in
                {
                  team_id = t.team;
                  profile_id = profileId t;
                  lifecycle_verbs = [
                    "send"
                    "interrupt"
                    "resume"
                    "stop"
                    "status"
                    "result"
                  ]
                  # A team-level `compact` grant doesn't reach a session; this does.
                  ++ lib.optional compactOn.${t.harness} "compact";
                  resolved = {
                    inherit (t) harness;
                    inherit (p) model;
                    environment = {
                      id = environmentId;
                      executor = "local";
                      host = host.name;
                      backend = "headless";
                      project = repo;
                      profile = profileId t;
                    };
                    profile = {
                      mode = "safe";
                      owner_selection_required = false;
                      protections = {
                        hard_denials = unobserved;
                        approval_checkpoints = unobserved;
                      };
                    };
                    qualification = {
                      pin_id = p.pin;
                      adapter_version = p.adapterVersion;
                      runtime_version = p.runtimeVersion;
                      protocol_version = 1;
                      profile = "safe";
                      native_mode = p.nativeMode;
                      review_mode = "approval_channel_only";
                      protocol_schema = "acp-v1";
                      inherit (p) model;
                      # Not compared under owner trust: both sides come from this file.
                      effective_config_digest = builtins.concatStringsSep "" (builtins.genList (_: "0") 64);
                    };
                    workspace = {
                      repo_identity = repo;
                      base_revision = null;
                      destination_selector = "owned";
                      context_refs = [ ];
                      patch_ref = null;
                    };
                    required_capabilities = [ ];
                    budget = {
                      worker_slots = t.slots;
                      reviewer_slots = 0;
                      max_wall_ms = s.maxWallMs;
                      max_content_bytes = 1048576;
                      max_prompt_turns = 16;
                    };
                  };
                }
              ) teams
              ++ map (
                t:
                let
                  p = programs.${t.harness};
                in
                {
                  team_id = t.team;
                  profile_id = profileId t;
                  lifecycle_verbs = [
                    "stop"
                    "status"
                    "result"
                  ]
                  # Lets the owner compact the sessions they launch on this team; a team-level
                  # `compact` grant doesn't reach a session.
                  ++ lib.optional (t.compact && compactOn.${t.harness}) "compact";
                  resolved = {
                    inherit (t) harness;
                    inherit (p) model;
                    program_mode = t.mode;
                    environment = {
                      id = t.team;
                      executor = "local";
                      host = host.name;
                      project = repo;
                      profile = profileId t;
                      backend.multiplexer.adapter = t.adapter;
                    };
                    profile = {
                      mode = "safe";
                      owner_selection_required = false;
                      protections = {
                        hard_denials = tmuxUnqualified;
                        approval_checkpoints = tmuxUnqualified;
                      };
                    };
                    qualification = {
                      pin_id = p.pin;
                      adapter_version = p.adapterVersion;
                      runtime_version = p.runtimeVersion;
                      protocol_version = 1;
                      profile = "safe";
                      native_mode = p.nativeMode;
                      review_mode = "approval_channel_only";
                      protocol_schema = "acp-v1";
                      inherit (p) model;
                      effective_config_digest = builtins.concatStringsSep "" (builtins.genList (_: "0") 64);
                    };
                    workspace = {
                      repo_identity = repo;
                      base_revision = null;
                      destination_selector = "owned";
                      context_refs = [ ];
                      patch_ref = null;
                    };
                    required_capabilities = [ ];
                    budget = {
                      worker_slots = t.slots;
                      reviewer_slots = 0;
                      max_wall_ms = s.maxWallMs;
                      max_content_bytes = 1048576;
                      max_prompt_turns = 16;
                    };
                  };
                }
              ) muxTeams;
            # SAFE, human-only: every approval goes to the operator through the approval channel.
            approval = {
              approvers = [ { kind = "operator"; } ];
              notify = [ ];
            };
          };
          programs = map (
            h:
            let
              p = programs.${h};
            in
            {
              pin_id = p.pin;
              adapter = null;
              native = null;
              arguments = [ ];
              native_mode = p.nativeMode;
              inherit (p) model;
              native_model_id = p.nativeModelId;
            }
            // lib.optionalAttrs (h == tmuxTeam.harness) {
              modes.${tmuxTeam.mode} = {
                native_mode = p.nativeMode;
                profile = "safe";
                terminal = {
                  arguments = tmuxTeam.terminal;
                  quit_keys = [
                    "C-c"
                    "C-c"
                  ];
                  # Codex registers on the bus only after its first turn.
                  starter = true;
                };
              };
            }
          ) programOrder;
          workspaces = [
            {
              repo_id = repo;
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
            # The pilot sessions reach the pilot bus, never the main one (the unit sets these).
            pass_env = [
              "LANG"
              "XDG_RUNTIME_DIR"
              "XMSG_AGENT_SOCK"
              "XMSG_HTTP_SOCK"
              "XMSG_REGISTER_SOCK"
            ];
          };
          paths = {
            journal = "${state}/journal";
            runtime_root = "${state}/runtime";
            owner_credential_file = "${state}/owner-proof";
            approval_credential_file = "${state}/approval-proof";
          };
        };
        programOrder = [
          "claude"
          "codex"
        ];

        # The executable pins, hashed at build time from the resolved store files.
        template =
          pkgs.runCommand "xmsg-executor-pilot-config-template.json"
            {
              nativeBuildInputs = [ pkgs.jq ];
              static = builtins.toJSON static;
              passAsFile = [ "static" ];
            }
            ''
              pin() { p=$(readlink -f "$1"); jq -n --arg p "$p" --arg h "$(sha256sum "$p" | cut -c1-64)" '{path: $p, sha256: $h}'; }
              cp "$staticPath" cfg.json
              i=0
              ${lib.concatMapStrings (h: ''
                jq --argjson a "$(pin ${programs.${h}.adapter})" --argjson n "$(pin ${programs.${h}.native})" --argjson i $i \
                  '.programs[$i].adapter = $a | .programs[$i].native = $n' cfg.json > next.json
                mv next.json cfg.json
                i=$((i + 1))
              '') programOrder}
              jq --argjson tmux "$(pin ${pkgs.tmux}/bin/tmux)" \
                 --argjson herdr "$(pin ${inputs'.llm-agents.packages.herdr}/bin/herdr)" \
                 --argjson run "$(pin ${osConfig.systemd.package}/bin/systemd-run)" \
                '.multiplexers = [{ adapter: "tmux", executable: $tmux, socket: "${execRt}/tmux.sock", session_prefix: "xmsg-pilot", systemd_run: $run, observe_pane: true }, { adapter: "herdr", executable: $herdr, session: "xmsg-pilot", systemd_run: $run, observe_pane: false }]' \
                cfg.json > $out
            '';

        prepare = pkgs.writeShellScript "xmsg-executor-pilot-prepare" ''
          set -eu
          umask 077
          PATH=${
            lib.makeBinPath [
              pkgs.coreutils
              pkgs.git
              pkgs.jq
            ]
          }
          st=${state}
          mkdir -p "$st/runtime" ${execRt} ${approvedRoot}
          chmod 700 "$st" "$st/runtime" ${execRt} ${approvedRoot}
          for f in owner-proof approval-proof; do
            [ -s "$st/$f" ] || head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$st/$f"
          done
          # The scratch repository: made once with one empty commit, never fetched.
          if [ ! -d ${repository}/.git ]; then
            mkdir -p ${repository}
            git -C ${repository} init --quiet --initial-branch=main
            GIT_CONFIG_GLOBAL=/dev/null git -C ${repository} \
              -c user.name=lywe-pilot -c user.email=lywe-pilot@localhost \
              commit --quiet --allow-empty -m "lywe pilot: scratch repository"
          fi
          [ -s "$st/base-revision" ] || git -C ${repository} rev-parse --verify main > "$st/base-revision"
          base=$(cat "$st/base-revision")
          case "$base" in
            *[!0-9a-f]* | "") echo "xmsg-executor-pilot: $st/base-revision is not a commit id" >&2; exit 1 ;;
          esac
          if [ ! -S ${sockets.agent} ] || [ ! -S ${sockets.register} ] || [ ! -S ${sockets.http} ]; then
            echo "xmsg-executor-pilot: the pilot daemon's sockets were not found" >&2
            exit 1
          fi
          jq --arg rt ${execRt} --arg base "$base" '
            .paths += {
              lifecycle_socket: ($rt + "/lifecycle.sock"),
              owner_socket: ($rt + "/owner.sock"),
              approval_socket: ($rt + "/approval.sock"),
              attribution_socket: ($rt + "/attribution.sock")
            }
            | .workspaces[0].base_revision = $base
            | .control.defaults[].resolved.workspace.base_revision = $base
            | .bus = { node: "${node}", register_socket: "${sockets.register}", agent_socket: "${sockets.agent}", list_socket: "${sockets.http}", auto_input: false }
          ' ${template} > "$st/config.json.new"
          chmod 600 "$st/config.json.new"
          mv -f "$st/config.json.new" "$st/config.json"
          ${executor}/bin/xmsg-executor check-config --config "$st/config.json"
        '';

        # A scratch CA, used only for the pilot's identities and never the fleet's or the
        # cluster's: minted once at first start, its key deleted as soon as the leaf is signed.
        daemonPrepare = pkgs.writeShellScript "xmsg-pilot-prepare" ''
          set -eu
          umask 077
          PATH=${
            lib.makeBinPath [
              pkgs.coreutils
              pkgs.openssl
            ]
          }
          mkdir -p ${daemonState}/sessions ${pki} ${busDir}/xdg
          chmod 700 ${daemonState} ${daemonState}/sessions ${pki} ${busDir} ${busDir}/xdg
          if [ ! -s ${pki}/node.crt ]; then
            tmp=$(mktemp -d)
            trap 'rm -rf "$tmp"' EXIT
            openssl ecparam -name prime256v1 -genkey -noout -out "$tmp/ca.key"
            openssl req -x509 -new -key "$tmp/ca.key" -sha256 -days 3650 \
              -subj "/CN=lywe pilot scratch CA" \
              -addext "basicConstraints=critical,CA:true" \
              -addext "keyUsage=critical,keyCertSign,cRLSign" \
              -out "$tmp/ca.crt"
            # leaf NAME SAN: a P-256 PKCS#8 key and a certificate the scratch CA signs.
            leaf() {
              openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt -out "$tmp/$1.key"
              openssl req -new -key "$tmp/$1.key" -subj "/CN=$1" -out "$tmp/$1.csr"
              printf '%s\n' \
                "basicConstraints=critical,CA:false" \
                "keyUsage=critical,digitalSignature" \
                "extendedKeyUsage=serverAuth,clientAuth" \
                "subjectAltName=$2" > "$tmp/$1.ext"
              openssl x509 -req -in "$tmp/$1.csr" -CA "$tmp/ca.crt" -CAkey "$tmp/ca.key" \
                -CAcreateserial -days 365 -sha256 -extfile "$tmp/$1.ext" -out "$tmp/$1.crt"
            }
            leaf node "URI:${trustDomain}/${pilotUser},IP:127.0.0.1"
            # The test Mission Control's federation identity and its web certificate, minted now
            # because the CA key does not outlive this block.
            leaf mc-pilot "URI:${trustDomain}/mc-pilot,IP:127.0.0.1"
            leaf web "DNS:localhost,IP:127.0.0.1"
            # Only the CA certificate is kept; its key goes with the temporary directory.
            install -m 600 "$tmp/ca.crt" ${pki}/ca.crt
            for f in node mc-pilot web; do
              install -m 600 "$tmp/$f.key" ${pki}/$f.key
              install -m 600 "$tmp/$f.crt" ${pki}/$f.crt
            done
          fi
        '';
      in
      {
        systemd.user.services.xmsg-pilot = {
          Unit.Description = "xmsg (pilot bus): the teams pilot's isolated daemon";
          Service = {
            # serve refuses to start beside a live daemon in $XDG_RUNTIME_DIR/xmsg (its legacy
            # listener probe), which is the main bus; the pilot gets a runtime dir of its own.
            Environment = [ "XDG_RUNTIME_DIR=${busDir}/xdg" ];
            ExecStartPre = "${daemonPrepare}";
            ExecStart = lib.escapeShellArgs (
              [
                "${xmsg}/bin/xmsg"
                "serve"
                "--fed-cert"
                "${pki}/node.crt"
                "--fed-key"
                "${pki}/node.key"
                "--db-path"
                "${daemonState}/xmsg.db"
                "--sessions-dir"
                "${daemonState}/sessions"
                "--register-sock"
                sockets.register
                "--agent-sock"
                sockets.agent
                "--http-sock"
                sockets.http
                "--codex-exe"
                "${held.codex}/bin/codex"
                "--svc-exe"
                "team_*=${executor}/bin/xmsg-executor"
                # The executor's stall-notice service (xmsg reference/executor-contracts.mdx).
                "--svc-exe"
                "executor-stall-notices=${executor}/bin/xmsg-executor"
                "--executor-forward-socket"
                "${execRt}/lifecycle.sock"
                "--approval-socket"
                "${execRt}/approval.sock"
                "--approval-credential-file"
                "${state}/approval-proof"
              ]
              # The test Mission Control's federation door: loopback only, one scratch-CA peer.
              ++ lib.optionals mcOn [
                "--fed-listen"
                "127.0.0.1:${fedPort}"
                "--peers-file"
                "${peersFile}"
              ]
            );
            Restart = "on-failure";
            RestartSec = 5;
          };
          Install.WantedBy = [ "default.target" ];
        };

        systemd.user.services.xmsg-executor-pilot = {
          Unit = {
            Description = "xmsg-executor (pilot bus): SAFE lifecycle broker for the teams pilot";
            After = [ "xmsg-pilot.service" ];
            Requires = [ "xmsg-pilot.service" ];
            # A restart of the pilot daemon restarts this too (Requires= alone only stops it).
            PartOf = [ "xmsg-pilot.service" ];
            StartLimitIntervalSec = 300;
            StartLimitBurst = 5;
          };
          Service = {
            Environment = [
              "XMSG_AGENT_SOCK=${sockets.agent}"
              "XMSG_REGISTER_SOCK=${sockets.register}"
              "XMSG_HTTP_SOCK=${sockets.http}"
            ];
            ExecStartPre = "${prepare}";
            ExecStart = "${executor}/bin/xmsg-executor serve --config ${state}/config.json";
            KillMode = "process";
            Restart = "on-failure";
            RestartSec = 5;
          };
          # Wanted by the daemon too: PartOf stops this when the daemon stops, but a later
          # start of the daemon alone (a switch does stop + start) never brought it back.
          Install.WantedBy = [
            "default.target"
            "xmsg-pilot.service"
          ];
        };

        systemd.user.services.xmsg-mc-pilot = lib.mkIf mcOn {
          Unit = {
            Description = "Mission Control (the teams pilot's test instance, loopback only)";
            After = [ "xmsg-pilot.service" ];
            Requires = [ "xmsg-pilot.service" ];
            PartOf = [ "xmsg-pilot.service" ];
            StartLimitIntervalSec = 300;
            StartLimitBurst = 5;
          };
          Service = {
            ExecStartPre = "${pkgs.coreutils}/bin/install -d -m 700 ${mcState} ${mcState}/state";
            ExecStart = lib.escapeShellArgs [
              "${xmsg}/bin/xmsg"
              "observe-collector"
              "--config"
              "${mcConfig}"
              "--state-dir"
              "${mcState}/state"
              "--listen"
              "127.0.0.1:${mcPort}"
            ];
            Restart = "on-failure";
            RestartSec = 10;
          };
          # As the executor above: a start of the daemon brings this back.
          Install.WantedBy = [
            "default.target"
            "xmsg-pilot.service"
          ];
        };
      };
  };

  # The host side, included by the host (age secrets are a host's): the test Mission Control's
  # Kanidm client secret and the live Mission Control's allowlist, readable by sini.
  den.aspects.applications.dev.ai.agents.xmsg-pilot-host = {
    age-secrets =
      { host, ... }:
      lib.optionalAttrs host.settings.applications.dev.ai.agents.xmsg-pilot.testMissionControl {
        age.secrets = {
          # The same secret kanidm holds for the client (kanidm.nix mkOidcSecret).
          mission-control-pilot-oidc-client-secret = {
            rekeyFile = prod.secretPath + "/oidc/mission-control-pilot-oidc-client-secret.age";
            owner = "sini";
            generator = {
              tags = [ "oidc" ];
              script = "rfc3986-secret";
            };
          };
          # The pilot's own allowlist: the owner's login person (json) only, not the live
          # Mission Control's (which also admits shuo). The pilot approval covers Jason alone.
          mission-control-pilot-allowlist = {
            rekeyFile = prod.secretPath + "/mission-control/pilot-allowlist.age";
            owner = "sini";
            generator.script = { ... }: "printf '%s\\n' ${lib.escapeShellArg ownerMail}";
          };
        };
      };

  };
}
