## How to land

★ **You land §3a only** — the gating oracle. List any §3b item (cell suites,
planted violations, censuses, enforcers, byte-parity) in your report under
*guarantee deferred*; never build it here.

1. **Baseline before you change anything**, so you can attribute every later
   red. Record what you got, or the matching record you reuse.
2. Implement the spec's mechanism and §3a, preserving demand-local behaviour and
   cost. Probe one variant outside the original witness, without landing it as a
   cell. If the mechanism fixes only the witness, that is a spec gap: report it.
3. Run the affected cells as you iterate and **attribute every delta**.
   At the candidate-ready head, once, account for every declared guarded plane
   under each rooted CI evaluator, by a run or by matching hosted CI: bare ci,
   ci --tests-error and ci --tests-process where declared. Select PATH inside
   the actual target devshell and verify its FLAKE_ROOT/ci executable. Where the
   error plane is declared, compare both errorPlane.engine and
   checks.tests-error.engine with the invoked evaluator; a non-declarer's plane
   stays absent, never synthesized. The error flag owes both the host runner
   and sandbox check. Count collected cells and both failure classes; zero cells
   are not a green. Retain the phase root through the last producer. A
   harness-pin move that changes observed version keys leaves each affected
   register UNANCHORED until that register's own three-log fold writes measured
   entries. Preserve historical keys and apply STATUS/RELOCK.md's
   evaluator-bump procedure.
4. **Verify the artefact changed before you read any suite.** A scripted edit
   that throws part-way can roll back every replacement and leave the tree
   untouched; the suite then returns the _old_ tree's numbers and they look like
   success. Diff, or check the mtime, or grep for the new text — then measure.
   This also guards the next step: **the seed is itself an edit with the same
   failure mode.** A seed that silently no-ops leaves the cell green, and the
   honest reading of that green is "this cell does not discriminate" — so you
   would file a finding against a sound cell.
5. Run the spec's acceptance cells and drive each red unless a matching record
   already shows it: break the thing the cell claims to catch (a sentinel message,
   the removed guard restored, the named arm deleted).

★ **A red on first sight is a FINDING, reported verbatim — never a fixture
edit.** If a cell flips that the spec did not enumerate, **stop and report
it**.

**You are done when the full planes are green at the candidate-ready head, every
acceptance cell is green there and red with its seed applied to that tree, the seed
is removed, and the tree's digest is back where it started.** Report both states
with their exact commands and unpiped exits, or the matching record.

**A script you land must distinguish "no results" from "could not measure."**
The rule above governs the cell you test; this one governs the instrument you
ship, and it is the half that goes unchecked. The mechanism is an error consumed
as an empty value — a `.get(k, [])` default, a `|| true`, a swallowed
`2>/dev/null`, an unchecked exit on a subprocess that writes its error object to
stdout — and the output is a clean-looking zero that hides a defect for weeks.
Check the exit of every command you shell out to, and before you report it
green, run it once with its data source unavailable and confirm it says so
rather than reporting zero.

## Landing discipline

- **One report per landing.**
- **Format first**; a first-pass non-zero exit means it changed files, so re-run
  until clean.
- **Commit path-scoped**: `git -C <repo> commit -m "…" -- <explicit paths>`.
  Never `git add -A`, never `git add .`, never a bare `commit` (it takes the
  whole index), never `--amend` without a pathspec. A bare commit has swept
  another writer's staged work into a push.
- **No `Co-Authored-By` and no `Claude-Session:` trailers**, in any commit,
  ever.
- `git add` new test files **before** the collecting run — untracked test files
  are silently absent from a suite, which reads as a clean pass.
- **Do exactly the brief's verb per repo (WRITE / COMMIT / COMMIT+PUSH); no
  verb ⇒ COMMIT and report.** After a push, re-verify clean and matching origin
  at the landed revision. A refused push is `BLOCKED` with the refusal text
  verbatim — do not retry another push form.
- A push moves the whole branch, not your paths. If anything unexpected is
  committed locally, stop.

## Working with terse feedback

Expect short corrections. You hold the spec and the session context, so two
words are often enough: _"Wrong repo."_ · _"Path-scope it."_ · _"That red is a
finding."_ **Apply exactly what it says and continue** — the
correction is the whole instruction, not the visible part of a larger redesign.

## Revert and re-scope

**When an approach goes wrong, say so and let the orchestrator revert.**
Narrowing scope after a revert reliably beats incrementally repairing a bad
approach — and a half-repaired approach is harder to judge than
a clean one. After a revert, implement only what is explicitly asked.

## Reference existing code

When told to match an existing pattern, **read the referenced files first**. A
pointer to a working sibling carries the implicit requirements — naming, error
shape, test placement — that a description would miss.

## Hand off

- The spec is wrong or incomplete → **gen-spec**. Report the gap and stop; the design is theirs.
- You need a measurement you cannot take within scope → **gen-scout**.
- Your landing needs judging → **gen-gate**.
