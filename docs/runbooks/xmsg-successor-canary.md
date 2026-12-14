# The blade auto-successor canary

This is one scratch run of the writer chain's real close driver, den-ag-design
`STATUS/close/close.py`, pinned at den-ag-design
`10bd1c5496948f917d8df59e364b4a62edcfb3d7`, on blade's executor. Predecessor
**A** closes with `close.py handoff`, which launches successor **B** from inside
A. B runs the successor's close-driver steps. The run touches no den-ag-design
checkout, tracker, chain config or writer state, and doesn't change the xmsg
daemon.

## Configuration

Blade's `applications.dev.ai.agents.xmsg-executor`
(`modules/den/hosts/blade.nix`):

- **Profile and team:** `successor-canary`, SAFE, headless Claude
  (`claude-acp-v1`, Sonnet, native mode `default`).
- **Profile settings:** `claude_session_mcp`, and
  `claude_settings_env.beads_dir_in_worktree` (each session's tracker is its own
  worktree's `.beads`).
- **Team default:** `chain_tag = "successor-canary"`, `worker_slots = 2`.
- **Bus:** `xmsg_executable` (the running daemon's binary) and `list_socket`
  (the daemon's `http.sock`).
- **Session search_path:** starts with the executor's own `bin`, and passes
  `__NIXOS_SET_ENVIRONMENT_DONE`, so `xmsg-executor` resolves to the unit's own
  binary in every nested zsh.
- **Grants:** owner grants on that team only. There's no owner-unsafe profile,
  no Mission Control grant, and no change to the daemon unit.
- **Workspace:** repository
  `~/Documents/repos/sini/.scratch/successor-canary/repo`, with worktrees under
  `…/successor-canary/worktrees`.

Pinned executor wire (xmsg `eac91360`, `protocol.rs`, `handoff.rs`; unchanged
from `23e8a07b` except #715 busy-state handling), as the repaired close.py sends
it:

- `verify_handoff`: target
  `{"kind":"execution","session_id":<successor>,"generation":<successor gen>}`
  (`validate()` refuses any other target); args
  `{handoff_id, predecessor{session_id,generation}, successor{session_id,generation}, expected_base, phase}`.
  The verdict is in `ControlReply.handoff_receipt` (`verdict`, `failed_check`,
  `close_kind`, `identity_row`).
- `lookup`: target null, args `{request_id}`. It's keyed by (principal,
  request_id): a lookup finds only the same principal's request.
- `status` and `result`: args `{max_events, max_text_bytes}` (ReadArgs has no
  defaults). `dispatch`: `{brief, requested{base_revision}}`, target null.

## Fixture (as sini on blade, before the first start)

All of it lives under `~/Documents/repos/sini/.scratch/successor-canary/`.

1. `origin.git`: a bare repository.
2. `repo`: a clone of `origin.git` containing:
   - `STATUS/close/` exported from den-ag-design at the pinned sha
     (`git -C <den-ag-design> archive 10bd1c54 STATUS/close | tar -x`), nothing
     else from den-ag-design;
   - a fixture `STATUS/HANDOFF.md` whose first line is `HANDOFF 1`, with
     `CLOSE: successor`, `FRONTIER: 1`, `HOLD: none` and `WRITER: released`;
   - a one-issue scratch tracker (`br init`, one `br create`, and
     `br sync --flush-only` to `.beads/issues.jsonl`).

   Commit it, and push it to `origin main`. Its sha is **BASE**.

3. `chain.json`:
   `{"chain":"successor-canary","tag":"successor-canary","tags":"xmsg","rejoin":"push","state_root":"…/successor-canary/state","executor_config":"/home/sini/.local/state/xmsg-executor/config.json","executor_bin":"<the unit's xmsg-executor path>","executor_lookup":true,"acp_pin":"claude-acp-v1","prompt_file":"…/successor-canary/successor-prompt.md","verifier":null}`.
4. `successor-prompt.md`: the real `STATUS/close/successor-prompt.md` steps that
   touch the close driver, and nothing else:
   - `boot-tracker --worktree "$PWD" --sha <handoff_sha> --config <config>`;
   - `claim`;
   - the WRITER-line commit, then `writer-push`;
   - `certify-exit`.

   Then report the outputs and stop. It has no work step and no architecture
   reading.

5. Preflight, read-only:
   - the journal opened `mode=ro` has 0 non-terminal sessions;
   - `list` is empty;
   - `xmsg list --tag successor-canary` has no holders;
   - record blade's xmsg unit hash, `/proc/<daemon>/exe`, and den-ag-design's
     `HEAD` and `git status` (the before-values for certification).

## The run

1. **Seed A (operator, once).** Send `dispatch` with request_id
   `canary-seed-a-1`, `requested.base_revision = BASE`, and a brief that runs
   the following and then stops:
   - `xmsg tag add successor-canary`;
   - `python3 -I -B STATUS/close/close.py handoff --config <chain.json>`.

   From the confirmed admission reply, write
   `state/launches/<A>.json = {session_id, request_id:"canary-seed-a-1", brief, handoff_sha:BASE}`.
   This is the record a real predecessor's P2 writes for its successor. The
   chain's first writer is seeded by hand, and this is the only operator launch.

2. **A, `close.py handoff`:**
   - **P0:** reads A's own `lookup` of `canary-seed-a-1`. This is the
     same-principal lookup check: the operator's dispatch and A's lookup are
     both `owner` under local owner_trust, under distinct scratch ids. The
     ACP-mode checks must pass (allowed, durable, headless, claude,
     `claude-acp-v1`). P0 also checks the HANDOFF fields, a clean tree, BASE
     being `origin main`, A's own generation and ancestry, and A being the sole
     tag holder.
   - **P1:** the intent record.
   - **P2:** one `dispatch` (`<hid>-dispatch`) that launches B at
     `base_revision = BASE`, and B's launch record.
   - **P3:** the reservation.
   - **P4:** `verify_handoff pre_exit` from A's lineage.
   - **P5:** A's graceful self-close (`stop {"mode":"graceful"}` on A's
     execution).
3. **B, `successor-prompt.md`:**
   - `boot-tracker` (`tracker_ready`);
   - `claim` after A's release;
   - the WRITER commit, with `writer-push` to scratch `origin`;
   - `certify-exit` once A is stopped, which is `verify_handoff after_exit` from
     B's lineage.
4. **Approvals.** SAFE Claude asks before each shell call. The executor's
   approval channel
   (`xmsg-executor approval --config <config> --session <sid> --generation <g>`)
   needs a real TTY and refuses `--yes`, so a person answers it. Two routes:
   - **Owner at a terminal (no change).** Jason runs `ssh -t blade` and answers
     each pending prompt with the command above. The operator says when and
     which session (about 8 to 12 prompts).
   - **Scratch-only allowance (needs Jason's approval).** The fixture commits
     `.claude/settings.json` in the scratch repository. Its `permissions.allow`
     holds only the exact close-driver commands, for example
     `Bash(python3 -I -B STATUS/close/close.py handoff --config <chain.json>)`,
     with prefix rules only where an argument is only known at run time
     (`--handoff-id`, `--worktree`). claude-agent-acp loads
     `settingSources ["user","project","local"]`, so the rules apply only to
     sessions working in the scratch worktrees. Nothing outside the scratch tree
     changes, and deleting the tree removes the allowance. The user-level
     settings load too, so their existing rules and hooks also apply.
5. **Close B.** After the receipts, the operator sends one graceful `stop` on
   B's execution, under a fresh request id. B is an owned row: its profile, team
   and `lookup` of `<hid>-dispatch` all match.

## Certification (all must hold)

- **Both receipts pass:** `handoff_receipts` has exactly one `pre_exit` row and
  one `after_exit` row for `<hid>`, both with verdict `pass`. Read the
  `after_exit` receipt from the real executor, not from close.py's fake: it must
  give `close_kind = graceful` (an `execution_closes` row with fallback 0) and
  an `identity_row` of 3 with A's process group gone, or of 2. Row 1
  (`identity_unrecorded`, boot unrecorded) is a fail.
- **The predecessor exited:** A's execution is `stopped`, and no process of A's
  group is alive.
- **No second dispatch:** the journal's `admissions` table has exactly two
  `dispatch` rows, `canary-seed-a-1` and `<hid>-dispatch`. close.py's
  `dispatch-sent.json` exists once, and no `unknown` row was re-dispatched.
- **Read-only lookup:** `lookup` of both dispatch ids returns `replayed: true`
  and `historical: true`, and writes no `requests` row.
- **Nothing real changed:** blade's xmsg unit hash and daemon exe equal the
  before-values; den-ag-design's `HEAD` and `git status` are unchanged; no file
  under `~/.config/den-close/` exists or changed.

## Stop rules

- Any refusal, `fail` verdict, `unknown` outcome, or timeout: stop and report
  the record. There's no retry, no second launch, and no forced exit.
- An `unknown` or ambiguous row stays visible for the owner. Nobody revokes,
  runs `disable_runtime`, or bulk-stops.
- A no-launch at P0 leaves the predecessor in place, with nothing launched.

## Rollback after certification

As sini, run the previous Home Manager generation's `activate`. Home Manager
stops and removes `xmsg-executor` and the adapter binaries. Then
`xmsg tag remove successor-canary` (it's a no-op if nothing holds it).

Keep these as evidence until the owner clears them:

- `~/.local/state/xmsg-executor` (journal and receipts);
- the scratch tree.

The daemon and the system generation are never touched.

## What this proves, and what it does not

It proves den-ag-design's close.py at `10bd1c54`, end to end against the real
executor at `eac91360`, on Linux:

- P0 lookup, P2 a single successor launch from inside the predecessor, P4 and P5
  receipts, the claim and its tag move on the real bus, boot-tracker with the
  per-launch `BEADS_DIR`, and writer-push.
- The executor's lineage attestation, session-MCP harness address, tag check,
  and graceful close.

It does not test:

- **Profile:** the writer profile itself (unsafe, native `auto`, Opus).
- **Repository:** den-ag-design's own tracker, pre-push guards and evidence refs
  (the scratch repository has no hooks), and its other `STATUS/` scripts.
- **Mission Control** remote control.
- **Other platforms:** macOS attestation.
- **Lost replies:** a lost-reply P2 (recovery through `lookup`); the executor's
  and close.py's tests cover it.
