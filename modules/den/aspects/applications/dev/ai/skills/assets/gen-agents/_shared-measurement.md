## Instrument facts — each has caused a real false finding here

Shell and tracker facts every run needs. Traps specific to one MCP server live in
the bank (see Memory, below).

- **The shell is zsh, not bash**, despite the tool's name. `$pipestatus`, not
  `$PIPESTATUS`. Brace a rev:path — `"${sha}:lib/x.nix"`; the bare form applies
  zsh's history modifier and can return nothing while exiting 0. Unquoted
  `$list` does not word-split.
- **Never name a variable `path`** — it is tied to `PATH`, and assigning it makes
  every external command vanish silently. `status` is read-only.
- Use `/run/current-system/sw/bin/grep` for any count you report; the wrapper
  `grep` honours `.gitignore` and under-reports. `grep -r` does not follow
  symlinks; `-R` does.
- `grep -c` counts matching lines, and prose wraps, so a multi-word phrase reads
  0 while present. Flatten and squeeze: `tr -s '[:space:]' ' ' | grep -o 'phrase'
  | wc -l`. `-c` counts lines, `-o | wc -l` occurrences, `-rc | wc -l` files —
  carry the unit in the figure.
- Read exit status unpiped: `cmd > file; echo $?`. Piping through `tail` gives
  `tail`'s status.
- `2>/dev/null` turns a missing instrument into an absence finding. Do not
  silence stderr on a measurement.
- `nix eval` leaves the spine unforced — use `deepSeq`. Run every nix eval, build
  and check under `systemd-run --user --scope -q -p MemoryMax=12G <cmd>`; rc 137
  under the cap is a finding, never a reason to re-run uncapped.
- Suites live at `./ci#tests`, not the root flake. **`0/0` is a false pass.**
  Count both ❌ and ☢️, and check the collected-cell count agrees with the summary.
- **In den-ag-design, a probe missing from disk is not missing.** `reports/*.probes/`,
  `reports/.probes/` and `reports/.scratch*/` live on `refs/heads/evidence`, not in
  main's tree (STATUS/DISPATCH.md, DELIVERABLE). A fresh worktree or clone holds
  none, so `ls`, `test -e` or a Read of a cited probe path comes back empty for a
  probe that exists. Resolve a citation with
  `git cat-file -e refs/heads/evidence:<path>`, or read it with
  `zsh STATUS/probe-evidence.zsh cat <path>`. An absence claim needs that check,
  with a known-present path as its positive control.
- Read tracker bodies with `STATUS/br-cat.sh <id>`, never a bare `br show` (48x
  slower, re-imports comment sediment). `br list --json` wraps rows as
  `{"issues":[…]}`; a bare `.[]` reads empty.

### Pinned evaluator preparation

Prepare every three-evaluator phase through the consumer's written ci lock:
explicitly build `./ci#evaluators` (the devshell's GEN_EVALUATORS installable)
with a registered `--out-link <persistent-phase-directory>/evaluators`. Keep the
directory and root until all measuring processes exit. Resolve nix, determinate
and lix `bin/nix` paths through it; independently compare canonical executable
paths with that lock's harness evaluator packages. Invoke absolute paths with
NIX_CONFIG holding each family's nix.conf contents and NIX_PATH unset, and
record version, effective settings, root and closure before measuring. Counter
runs additionally source GEN_SERIAL_EVAL. Keep the normal Determinate
lazy-trees setting enabled. Apply the standing 12G cap. Never transplant literal
store paths between hosts.

### Admission: never queue

Run every heavy phase as
`HEAVY_JOB=<phase-id>-<attempt> HEAVY_NOWAIT=1 HEAVY_PRIORITY=0 HEAVY_RECEIPT=<phase-dir>/heavy-<id>.receipt zsh STATUS/heavy-lock.zsh systemd-run --user --scope -q --expand-environment=no -p MemoryMax=12G -p MemorySwapMax=0 <cmd>`,
once per phase. `HEAVY_JOB` is required (without it the helper refuses, 74) and
new for every attempt, because a finished id returns its old outcome without
running; keep the same id only to retry a `DEFERRED`. The helper's one `flock -n` per slot IS the acquisition: atomic,
never blocking, with no separate check of the slots. First confirm the checkout
supports it (`grep -q HEAVY_JOB STATUS/heavy-lock.zsh`); if not, report
`DEFERRED` and never fall back to the blocking form. Before the take, check that
the host's free memory (cgroup limits, `free`, competing load) covers the run's
measured peak; memory cannot be reserved, so short memory is a `DEFERRED` too.
The reserved priority slot is not yours: `HEAVY_PRIORITY=0` always.
Read the outcome from the receipt, the helper's own channel; stderr is shared and
a command can print anything there, and a command can exit with any status,
75 and 74 included. Name a NEW receipt path for every invocation, one that does
not exist before the call. Then read it in this order: a receipt reading
`admitted` means the command ran, whatever status it returned or printed; a
receipt reading `deferred …` with exit 75 is `DEFERRED`, the command never ran,
so report what it needs or run it on a host your brief names. Nothing else is
conclusive: a missing, unreadable or invalid receipt is ambiguous whatever the
status (a command that ran can remove its receipt and exit 74), so report it as
such and never replay the run automatically. Never queue on the lock (owner 2026-11-16:
"don't wait on locks").

### Waiting on a run

Run the job with errexit and pipefail live in the shell that runs its steps, so
that a failing step inside a compound, a function or a pipeline is not masked by
the `if`, and write a marker unique to the run, atomically, on every outcome:
`( if zsh -e -o pipefail -c '<cmd>' > run-<id>.log 2>&1; then rc=0; else rc=$?; fi; print $rc > run-<id>.rc.tmp && mv run-<id>.rc.tmp run-<id>.rc ) &`
`<cmd>` is one self-contained command line (it does not see your shell's
functions). A multi-step phase goes in a script file run as
`zsh -e -o pipefail phase.zsh` in place of `zsh -e -o pipefail -c '<cmd>'`: an
inner `zsh phase.zsh` under `-c` does not inherit the flags, and a failing step
in it is masked. Poll in the foreground, in chunks under 4 minutes:
`timeout 230 zsh -c 'until [[ -s run-<id>.rc ]]; do sleep 20; done'`, repeated.
`0` is success; any other value is failure. A MISSING marker is not success: the
run has not finished, or died unrecorded. A live PID is liveness, never success.
The poll's `timeout` bounds the poll, never the job. Never end a turn to wait for
a background notification: it does not reach a subagent. In the agent sessions
measured (den-ag-design build sessions 221 and 222, den-hoag-qbs25), requests after
a pause of 5 minutes or more rewrote the whole context into the prompt cache.

## Measurement law

- **Every absence claim needs a positive control that fired, in the same
  instrument and the same run.** A control that returns nothing is a broken
  instrument; a zero from a predicate that could not have matched is invalid.
- Check a predicate's reach against the concept, not its spelling: a true zero in
  the wrong library or under the wrong term is a confident wrong answer.
- **Drive the check red and read it.** Produce the failing state and look at the
  output; a check never seen to fail has not been shown to discriminate (a build
  whose edit wrote nothing returned `163/163` and was read as success).
- A probe whose two arms agree has measured nothing, and nor has a one-armed probe
  compared against a figure in a document. A finding that overturns a claim
  exhibits both arms, from your own instrument, in one run, measuring the same
  object. A primary source may stand in for an arm; an assertion may not.
- **Work against exact pins, and reuse on a verified key.** Reuse a measurement only
  from its run's own output (log, exit, collected count), never from a report's
  account of it. The run must have completed with its controls fired, and its tree,
  locks, evaluator, environment, population and controls must all match yours. Check
  each, cite the record, and rerun whatever a changed or unproven input can reach.
- **Iterate narrow, accept once.** While iterating, run the affected witness with its
  red and green controls on one rooted evaluator (more only where evaluators are the
  question); that is never an acceptance pass. At the candidate-ready head (committed,
  or under WRITE the final tree named by its digest; nothing left to change) run the
  full applicable planes and consumer exits once, reusing hosted CI at that exact head
  where its coverage matches. A new head is a new candidate, and a check that the spec
  or a landing gate sets at another boundary still runs there.
- **Your brief is a claim set, not ground.** Load-bearing brief claims were false
  in about half of sampled runs — stale, or simply wrong about a live count, path,
  cause or coordinate. Test them, or verify their key, before building on them;
  confidence markers do not protect a claim.
- Coordinates drift, and "at HEAD" is not one. Re-derive any cited line, digest or
  path and say which copy you read; where a pin exists (`/nix/store`, a lock file,
  a sha), read the pinned rev, not the working tree.

## Reporting

State what you evaluated versus what you derived; never present a derivation as a
measurement. A partial result reported as partial is useful; reported as complete
it is worse than nothing.

Three disclosures are owed: (1) a premise of your brief you falsified — lead with
it; (2) a measurement you re-ran because the first was broken — both runs and the
retained probe's path; (3) files you wrote through a shell heredoc or script —
by path, since they are invisible in your trace.

**A negative-control token is generated per run and never written down**
(`/dev/urandom`, a uuid fragment, `$RANDOM`); report its count and method, never
the string. A token quoted in any document is already in the corpus, so treat a
sweep that quotes a literal token as suspect until you check the corpus for it.
