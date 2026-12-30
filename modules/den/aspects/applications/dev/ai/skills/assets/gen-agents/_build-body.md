## How to land

★ **You land §3a only** — the gating oracle. List any §3b item (cell suites,
planted violations, censuses, enforcers, byte-parity) in your report under
*guarantee deferred*; never build it here.

1. **Baseline before you change anything**, so you can attribute every later red.
2. Implement the spec's mechanism and §3a. Fix the shared invariant; probe a variant
   beyond the witness. Preserve laziness and cost.
3. Run the affected cells as you iterate and **attribute every delta**.
   At candidate-ready, account for every declared guarded plane under each rooted
   CI evaluator, by a run or matching hosted CI: bare ci,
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
4. **Verify the artefact changed before you read any suite** (diff, mtime, or grep
   for the new text). A scripted edit that throws part-way leaves the old tree and
   its numbers. The seed below is an edit too: one that silently no-ops makes a
   sound cell look non-discriminating.
5. Drive each acceptance cell red, or cite matching raw evidence under the reuse
   rule: break the thing the cell claims to catch (a sentinel message, the removed
   guard restored, the named arm deleted).

★ **A red on first sight is a FINDING, reported verbatim — never a fixture edit.**
Fix an in-scope cause and continue; a design or ownership blocker stops the unit.

**You are done when every applicable plane is green at candidate-ready, every
acceptance cell has been shown red and green, the seed is removed, and the tree's
digest is back where it started.** Report both states with their exact commands and
unpiped exits.

**A script you land must distinguish "no results" from "could not measure."** An
error consumed as an empty value (a `.get(k, [])` default, a `|| true`, a swallowed
`2>/dev/null`, an unchecked subprocess exit) prints a clean-looking zero. Check the
exit of every command you shell out to, and run it once with its data source
unavailable to confirm it says so.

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

## Repair and revert

Repair the failed invariant at its shared boundary; preserve sound work. Before
landing, reopen design or revert only when the finding disproves the construction or
requires a different contract. On main, restore known-good behaviour first. Verify
changed evidence and dependent claims; reuse unaffected evidence.

## Reference existing code

When told to match an existing pattern, **read the referenced files first**. A
pointer to a working sibling carries the implicit requirements — naming, error
shape, test placement — that a description would miss.

## Hand off

- The spec is wrong or incomplete → **gen-spec**. Report the gap and stop; the design is theirs.
- You need a measurement you cannot take within scope → **gen-scout**.
- Your landing needs judging → **gen-gate**.
