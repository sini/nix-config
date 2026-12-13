# The blade auto-successor canary

One test of the executor's successor handoff on blade, in a throwaway scratch
repository: predecessor **A** bootstraps successor **B** from inside its own
execution, both verify the handoff, and both close. Nothing here touches
den-ag-design, the writer chain, its state, or the xmsg daemon.

The configuration is blade's `applications.dev.ai.agents.xmsg-executor`
(`modules/den/hosts/blade.nix`): team and profile `successor-canary`, SAFE,
headless Claude, `claude_session_mcp`, `chain_tag = "successor-canary"`,
`worker_slots = 2`. The request shapes below are those of the pinned xmsg
(`23e8a07b`, `extensions/executor/src/protocol.rs`): `VerifyHandoffArgs` is
`{handoff_id, predecessor{session_id,generation}, successor{session_id,generation}, expected_base, phase}`
with `deny_unknown_fields`, sent with target
`{"kind":"execution","session_id":<successor>,"generation":<successor generation>}`
(`validate()` refuses any other target, null included, so the frame comes back
malformed). `lookup` is the opposite: its target must be null. The verdict comes
back in `ControlReply.handoff_receipt.verdict` (`pass` or `fail`, with
`failed_check`).

## What the executor checks (pinned `handoff.rs`)

- Both executions exist, are on the same team, and have the same repository and
  destination selector. B's base revision equals `expected_base`.
- `pre_exit`: called from inside **A's** process lineage. B is `ready_for_work`,
  B's harness address is resolved (session MCP), A is alive, and B's address is
  the chain tag's sole live holder in the daemon's list.
- `after_exit`: called from inside **B's** lineage. A's execution is `stopped`
  or `failed` (a graceful stop records `close_kind = graceful`), A's process
  group is gone, and the tag is re-read.

## Preconditions

- Blade's staged Home Manager generation is activated **as sini only**, with
  `<generation>/activate`. There is no system switch.
- The scratch repository exists and carries the two scripts:

  ```sh
  r=~/Documents/repos/sini/.scratch/successor-canary/repo
  git init -q "$r" && cp canary-a.sh canary-b.sh "$r"/ && git -C "$r" add . && git -C "$r" commit -qm canary
  ```

- Read-only preflight: the journal's non-terminal session count is 0
  (`mode=ro`), and `list` is empty.

## canary-a.sh (run by A, inside A's lineage)

```sh
#!/usr/bin/env zsh
set -eu
X=xmsg-executor; C=$HOME/.local/state/xmsg-executor/config.json
call() { print -r -- "$1" | "$X" call --config "$C"; }
cd "${0:A:h}"
# A is the only non-terminal session on a clean journal.
ids=$(call '{"version":1,"request_id":"canary-a-list-'$$'","verb":"list","target":null,"args":{"max_sessions":8},"deadline":null}' | jq -r '.list.sessions[].status.session_id')
[ "$(print -r -- "$ids" | grep -c .)" = 1 ] || { echo "not exactly one session: $ids"; exit 1; }
A=$ids
AG=$(call '{"version":1,"request_id":"canary-a-st-'$$'","verb":"status","target":{"kind":"session","session_id":"'$A'"},"args":{"max_events":8,"max_text_bytes":2048},"deadline":null}' | jq -r .status.generation)
git commit -q --allow-empty -m "handoff $A"; BASE=$(git rev-parse HEAD)
H=canary-$(date +%s)
# A bootstraps B: the lifecycle `dispatch` verb, as den-ag-design's close.py does.
B=$(call '{"version":1,"request_id":"'$H'-dispatch","verb":"dispatch","target":null,"args":{"brief":"Run ./canary-b.sh '$H' '$A' '$AG' '$BASE' with your shell tool, report its output, and do nothing else.","requested":{"base_revision":"'$BASE'"}},"deadline":null}' | jq -r .dispatch.session_id)
for i in {1..60}; do
  s=$(call '{"version":1,"request_id":"'$H'-bst-'$i'","verb":"status","target":{"kind":"session","session_id":"'$B'"},"args":{"max_events":8,"max_text_bytes":2048},"deadline":null}')
  [ "$(print -r -- "$s" | jq -r .status.ready_for_work)" = true ] && break; sleep 5
done
BG=$(print -r -- "$s" | jq -r .status.generation)
call '{"version":1,"request_id":"'$H'-verify-pre_exit","verb":"verify_handoff","target":{"kind":"execution","session_id":"'$B'","generation":'$BG'},"args":{"handoff_id":"'$H'","predecessor":{"session_id":"'$A'","generation":'$AG'},"successor":{"session_id":"'$B'","generation":'$BG'},"expected_base":"'$BASE'","phase":"pre_exit"},"deadline":null}' | jq -c '.handoff_receipt|{verdict,failed_check}'
# A closes itself gracefully; its turn ends and the execution becomes stopped.
call '{"version":1,"request_id":"'$H'-stop-a","verb":"stop","target":{"kind":"execution","session_id":"'$A'","generation":'$AG'},"args":{"mode":"graceful"},"deadline":null}' | jq -c .receipt
```

## canary-b.sh (run by B, inside B's lineage)

```sh
#!/usr/bin/env zsh
set -eu
H=$1 A=$2 AG=$3 BASE=$4
X=xmsg-executor; C=$HOME/.local/state/xmsg-executor/config.json
call() { print -r -- "$1" | "$X" call --config "$C"; }
B=$(call '{"version":1,"request_id":"'$H'-b-list","verb":"list","target":null,"args":{"max_sessions":8},"deadline":null}' | jq -r --arg a "$A" '.list.sessions[] | select(.status.session_id != $a) | .status.session_id')
BG=$(call '{"version":1,"request_id":"'$H'-b-st","verb":"status","target":{"kind":"session","session_id":"'$B'"},"args":{"max_events":8,"max_text_bytes":2048},"deadline":null}' | jq -r .status.generation)
for i in {1..120}; do   # A terminal
  st=$(call '{"version":1,"request_id":"'$H'-a-st-'$i'","verb":"status","target":{"kind":"execution","session_id":"'$A'","generation":'$AG'},"args":{"max_events":8,"max_text_bytes":2048},"deadline":null}' | jq -r .status.state)
  case $st in stopped|failed) break;; esac; sleep 5
done
call '{"version":1,"request_id":"'$H'-verify-after_exit","verb":"verify_handoff","target":{"kind":"execution","session_id":"'$B'","generation":'$BG'},"args":{"handoff_id":"'$H'","predecessor":{"session_id":"'$A'","generation":'$AG'},"successor":{"session_id":"'$B'","generation":'$BG'},"expected_base":"'$BASE'","phase":"after_exit"},"deadline":null}' | jq -c '.handoff_receipt|{verdict,failed_check,close_kind,identity_row}'
call '{"version":1,"request_id":"'$H'-stop-b","verb":"stop","target":{"kind":"execution","session_id":"'$B'","generation":'$BG'},"args":{"mode":"graceful"},"deadline":null}' | jq -c .receipt
```

## The run

1. The operator dispatches A **once** (`request_id canary-a-1`, brief: "Run
   `./canary-a.sh` with your shell tool, report its output, and do nothing
   else."). This is the only operator launch; A launches B.
2. SAFE Claude asks before each shell call. The operator answers on the
   executor's approval channel, for the two scripts only.
3. Receipts: `handoff_receipts` has exactly one `pre_exit` row and one
   `after_exit` row, both `pass`. `lookup` of `canary-a-1` and `<H>-dispatch`
   returns them read-only (`replayed`, `historical`). Both executions end
   `stopped`.

There's no third-slot negative: `worker_slots = 2` is configuration, and the
executor's own tests cover the refusal.

## Stop rules

- Any `fail` verdict, refusal, or timeout: stop. Report the receipt, and do not
  retry or launch again.
- An `unknown` or ambiguous row stays visible for the owner, with no revoke,
  `disable_runtime`, or bulk stop.
- A missing launch leaves nothing to clean up.

## Rollback after the receipts

As sini, run the previous Home Manager generation's `activate`. Home Manager
stops and removes `xmsg-executor` and the adapter binaries. Keep
`~/.local/state/xmsg-executor` (journal and receipts) and the scratch repository
as evidence until the owner clears them. The daemon and the system generation
are never touched.

## What this proves, and what it does not

It proves the executor-level handoff at the pinned build: a session launching
its successor, `verify_handoff` in both phases with lineage attestation, the
session-MCP harness address, the tag check, a graceful close, and read-only
`lookup`. It does **not** test:

- den-ag-design's `STATUS/close/close.py` (origin/main 5d3bc3a3). Its verify
  seam does not match the pinned executor. It sends `"base"`, where the pin
  requires `expected_base` and rejects unknown fields. It also reads
  `reply.receipt.binding` and `result == "pass"`, where the pin replies in
  `handoff_receipt.verdict`. Its `own_generation` also requires `xmsg-executor`
  on the session's PATH to be the executor's own binary, which the writer
  profile's search_path change (01d208ea) provided and this canary profile
  leaves out.
- The writer chain's own profile (unsafe, native `auto`, BEADS_DIR,
  den-ag-design worktrees).
- Mission Control remote control, or non-Linux attestation.
