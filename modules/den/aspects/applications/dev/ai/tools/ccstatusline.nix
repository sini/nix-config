# ccstatusline (github:sirmalloc/ccstatusline): the Claude Code status line, taken
# from the numtide collection we already ship as an input rather than from npx at
# runtime. Its own aspect in the beads.nix/rtk.nix mold — the binary, the config and
# the Claude Code wiring all live here.
#
# ★ THE CONFIG IS A READ-ONLY STORE SYMLINK, like ~/.claude/settings.json. Its own
# TUI (`ccstatusline` with no args) is still the right way to BROWSE widgets and
# preview colours, but its save will fail — change the layout HERE, not in the TUI.
# That is deliberate for a second reason: on save the TUI ALSO rewrites
# ~/.claude/settings.json to sync widget hooks, and that file is generated too.
{
  den.aspects.applications.dev.ai.tools.ccstatusline = {
    homeManager =
      {
        lib,
        pkgs,
        inputs',
        ...
      }:
      let
        # `id` is required on every widget by ccstatusline's schema and carries no
        # meaning for a generated config, so it is derived from position rather than
        # hand-maintained. The TUI mints UUIDs; nothing reads them across saves that
        # we do not regenerate anyway.
        withIds = lib.imap0 (i: line: lib.imap0 (j: w: w // { id = "l${toString i}-${toString j}"; }) line);

        sep = {
          type = "separator";
          character = " · ";
          color = "brightBlack";
        };

        # Every open session reports, an idle one repeats what it saw last, and either window
        # may be missing. Usage only grows inside a window, so for each one the later window
        # or the higher figure is the newer; after 15 minutes any unexpired reading replaces it.
        keepUsage = pkgs.writeShellScript "claude-usage-keep" ''
          f="$HOME/.cache/claude-usage.json"
          mkdir -p "$HOME/.cache" && exec 9> "$f.lock" || exit 0
          # Read, merge and replace as one step, or a writer drops the window another just wrote.
          # Not got within a second: skip, the next redraw reports again.
          ${lib.getExe pkgs.flock} -w 1 9 || exit 0
          old=$(cat "$f" 2>/dev/null) || old=
          new=$(${lib.getExe pkgs.jq} -ce --arg old "$old" '
            (now | floor) as $n
            | def live: if (.resets_at? // 0) > $n then . else null end;
            def newest($o):
              if . == null then $o
              elif $o == null or $n - ($o.read_at // 0) > 900
                or [.resets_at, .used_percentage] > [$o.resets_at, $o.used_percentage]
              then {used_percentage, resets_at, read_at: $n}
              else $o end;
            (.rate_limits // {}) as $r | ($old | fromjson? // {}) as $o
            | {five_hour: ($r.five_hour | live | newest($o.five_hour | live)),
               seven_day: ($r.seven_day | live | newest($o.seven_day | live))}
            | select(. != $o and . != {five_hour: null, seven_day: null})') || exit 0
          t=$(mktemp "$f.XXXXXX") && printf '%s\n' "$new" > "$t" && mv -f "$t" "$f"
        '';

        settings = {
          # Must equal the binary's CURRENT_VERSION. On a lower number ccstatusline
          # migrates the config and WRITES THE RESULT BACK — into the store symlink's
          # target, which is read-only, so the write throws, the whole load is
          # abandoned and the bar renders "⚠ invalid config" off the defaults. A
          # generated config has to arrive pre-migrated; bump this and the shape
          # below together whenever the ccstatusline input moves.
          version = 4;

          lines = withIds [
            # Line 1 — WHERE YOU ARE and WHAT IS UNLANDED. Every widget here is one
            # the close protocol asks about: which worktree holds the writer, what
            # is uncommitted, what is committed but unpushed.
            [
              {
                type = "current-working-dir";
                color = "cyan";
                # Drops the "cwd: " label; a path does not need naming.
                rawValue = true;
                # metadata is record(string,string) in the schema — booleans are
                # compared against the STRING "true", so `true` would read as unset.
                metadata.abbreviateHome = "true";
              }
              sep
              {
                type = "git-branch";
                color = "magenta";
                metadata.hide = "no-git";
              }
              {
                type = "git-changes";
                color = "yellow";
                metadata.hide = "no-git";
              }
              {
                # ↑n↓m against upstream: the "unpushed commits" half of the close
                # protocol, and the one a clean `git status` hides completely.
                # `hide` is deliberately NOT set here, unlike its neighbours:
                # in sync the widget returns null on its own, so the flag only ever
                # gates "(no git)" and "(no upstream)" — and a branch with no
                # upstream is the exact shape a fresh .worktrees/<task> takes, which
                # is where unpushed work strands.
                type = "git-ahead-behind";
                color = "brightRed";
              }
              {
                # Renders nothing outside a worktree, so it is a positive signal:
                # visible ⇒ you are in .worktrees/<task> and are its single writer.
                type = "worktree-name";
                color = "yellow";
              }
            ]

            # Line 2 — WHAT IT COSTS. The agent cap is quota-driven and model-tiered,
            # so the weekly Opus figure is a scheduling input, not trivia.
            [
              {
                type = "model";
                color = "cyan";
                rawValue = true;
              }
              {
                type = "thinking-effort";
                color = "brightBlack";
              }
              sep
              {
                type = "context-percentage";
                color = "green";
              }
              sep
              {
                type = "session-cost";
                color = "brightYellow";
              }
              {
                type = "session-usage";
                color = "brightBlue";
              }
              {
                # ★ `weekly-usage`, NOT `weekly-opus-usage`. Measured 2026-08-28 against
                # the live account: weekly-usage 70.0%, weekly-opus-usage 0.0%,
                # weekly-sonnet-usage 0.0%. There is no per-model weekly cap for this
                # account, so both per-model widgets report a limit that does not exist
                # and read a permanent, plausible-looking zero. The original choice was
                # reasoning from OUR agent cap being model-tiered — but that is a quota
                # policy we invented, not a limit the API reports.
                type = "weekly-usage";
                color = "brightMagenta";
                # `slider` is the only display mode that earns its width: a 10-block bar
                # AND the number. Measured — `progress` is 46 chars, `slider-only` drops
                # the number, and full-data/icon-* are no-ops that render exactly like the
                # default. Two sliders side by side make the BINDING constraint legible
                # without reading either figure.
                metadata.display = "slider";
              }
              {
                # ★ Fable has a REAL per-model weekly cap where Opus and Sonnet do not,
                # and on 2026-08-28 it was the tighter one: Fable 88.0% against overall
                # 70.0%. Showing only the overall figure hides the limit that actually
                # binds first.
                type = "fable-weekly-usage";
                color = "brightRed";
                metadata.display = "slider";
              }
            ]
          ];

          flexMode = "full-minus-40";
          compactThreshold = 60;
          colorLevel = 2;
          defaultPadding = " ";
          inheritSeparatorColors = false;
          globalBold = false;
          gitCacheTtlSeconds = 5;
          minimalistMode = false;

          # Off on purpose: powerline separators are private-use codepoints that
          # render as tofu without a patched font, and the fallback is silent.
          powerline = {
            enabled = false;
            separators = [ "" ];
            separatorInvertBackground = [ false ];
            startCaps = [ ];
            endCaps = [ ];
            autoAlign = false;
            continueThemeAcrossLines = false;
          };
        };
      in
      {
        home.packages = [ inputs'.llm-agents.packages.ccstatusline ];

        # home.file, not xdg.configFile: ccstatusline joins homedir + ".config"
        # directly and never consults XDG_CONFIG_HOME, so this is the path it reads.
        home.file.".config/ccstatusline/settings.json".source =
          (pkgs.formats.json { }).generate "ccstatusline-settings.json"
            settings;

        # The statusLine JSON also feeds xmsg's context readings for this session
        # (`xmsg usage tap`, xmsg-tb1l.12): the tap copies stdin to stdout and reports on
        # the side. Fail-open on the call itself, not just the binary: an xmsg without
        # `usage tap` (older than a9d7a247), or any failure or empty output, falls back to
        # the original JSON, so the bar renders exactly as before.
        #
        # Its rate_limits are also the usage reading for ~/.claude/budget.sh (agents/claude.nix).
        programs.claude-code.settings.statusLine = {
          type = "command";
          command = toString (
            pkgs.writeShellScript "ccstatusline-xmsg-tap" ''
              in=$(cat)
              ${keepUsage} <<< "$in" 2>/dev/null || true
              if out=$(printf '%s' "$in" | xmsg usage tap --source claude-statusline 2>/dev/null) && [ -n "$out" ]; then
                printf '%s' "$out" | ${lib.getExe inputs'.llm-agents.packages.ccstatusline}
              else
                printf '%s' "$in" | ${lib.getExe inputs'.llm-agents.packages.ccstatusline}
              fi
            ''
          );
          padding = 0;
        };
      };
  };
}
