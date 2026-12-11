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
{ lib, ... }:
let
  inherit (lib) mkOption types;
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
      maxWallMs = mkOption {
        type = types.ints.positive;
        default = 1800000;
        description = "Each pilot session's wall-clock budget (30 minutes).";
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
            nativeMode = "agent";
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

        static = {
          version = 1;
          owner_trust = true;
          control = {
            revision = s.controlRevision;
            local_host = host.name;
            grants = lib.concatMap (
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
                ]
            ) teams;
            profiles = map (t: {
              id = profileId t;
              revision = "1";
              project = repo;
              inherit (t) harness;
              environment = environmentId;
              mode = "safe";
              enabled = true;
              owner_selected = false;
            }) teams;
            defaults = map (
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
                ];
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
            ) teams;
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
              cp cfg.json $out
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
          if [ ! -S ${sockets.agent} ] || [ ! -S ${sockets.register} ]; then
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
            | .bus = { node: "${node}", register_socket: "${sockets.register}", agent_socket: "${sockets.agent}", auto_input: false }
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
            openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt -out "$tmp/node.key"
            openssl req -new -key "$tmp/node.key" -subj "/CN=${node}" -out "$tmp/node.csr"
            printf '%s\n' \
              "basicConstraints=critical,CA:false" \
              "keyUsage=critical,digitalSignature" \
              "extendedKeyUsage=serverAuth,clientAuth" \
              "subjectAltName=URI:spiffe://lywe-pilot.invalid/host/${host.name}/user/${pilotUser}" > "$tmp/node.ext"
            openssl x509 -req -in "$tmp/node.csr" -CA "$tmp/ca.crt" -CAkey "$tmp/ca.key" \
              -CAcreateserial -days 3650 -sha256 -extfile "$tmp/node.ext" -out "$tmp/node.crt"
            # Only the CA certificate is kept; its key goes with the temporary directory.
            install -m 600 "$tmp/ca.crt" ${pki}/ca.crt
            install -m 600 "$tmp/node.key" ${pki}/node.key
            install -m 600 "$tmp/node.crt" ${pki}/node.crt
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
            ExecStart = lib.escapeShellArgs [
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
              "--executor-forward-socket"
              "${execRt}/lifecycle.sock"
              "--approval-socket"
              "${execRt}/approval.sock"
              "--approval-credential-file"
              "${state}/approval-proof"
            ];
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
          Install.WantedBy = [ "default.target" ];
        };
      };
  };
}
