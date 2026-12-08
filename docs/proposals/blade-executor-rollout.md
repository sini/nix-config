# Proposal: a den lane executor on blade

Status: DRAFT, preparation only. Nothing here is wired into a host. No grant, no deploy
and no main commit follows from this document. Each step below waits on its own release.

Model: bitstream's lane, as deployed from branch `bitstream-lane-narrow`
(d2d5435a, then c1c62aa3): xmsg `xmsg-lane` input at 1c5a4937, the lane repository
`gen-lane-bitstream`, den-ag-design f5's successor-at-close seam, xmsg-lywe.17.

## 1. xmsg pin

- New input `xmsg-lane` = `github:sini/xmsg/<POST-f9182c37 GREEN SHA>`. The placeholder
  is filled only after main's full CI, macOS included, is green on that sha, or after a
  later green sha that contains f9182c37.
- It is scoped as on bitstream: `applications.dev.ai.mcp.xmsg.laneUsers = [ "sini" ]`.
  Blade also hosts `shuo`, whose daemon stays on the fleet `xmsg` pin.
- Prerequisite: the `laneUsers` / `xmsg-lane` mechanism exists only on
  `bitstream-lane-narrow` (d2d5435a). Before blade can take it, that mechanism lands on
  nix-config main, reconciled with main's xmsg pins (main is at d78e14e4, with
  `xmsg-held` at 01ff759e). The two lane hosts may share one `xmsg-lane` input only when
  they run the same sha. Otherwise blade gets its own input. Bitstream runs 1c5a4937:
  executor `/nix/store/6xgjaixmfypvc6wxd8aaj6lsv224rjw7`, claude-agent-acp 0.108.0,
  claude-code 2.1.327.

## 2. Launch profile: the same as bitstream's

```nix
applications.dev.ai.agents.xmsg-executor = {
  harness = "claude";
  pinId = "claude-acp-v1";
  model = { provider = "anthropic"; name = "claude-opus-5-5"; };
  nativeModelId = "opus";
  nativeMode = "auto";
  repo = "den-ag-design";
  repository = "/home/sini/den-ag-design-teams/gen-lane-blade";
  approvedRoot = "den-ag-design-teams";
  controlRevision = 1;
  maxWallMs = 8 * 3600 * 1000;
  passEnv = [ "USER" "LANG" "XDG_RUNTIME_DIR" ];
  autoInput = true;
  admitTeammates = true;
};
```

- Profile: an owner-unsafe profile under owner_trust (same UID), like bitstream's
  `bitstream-headless`; blade's would be `blade-headless`.
- No tmux templates in the first cut. bitstream runs none.
- Capacity: 32 CPUs and 93 G RAM.
- The pilot's own limits: one executor-managed session, and one writer per unit.
- Heavy runs take slots from blade's existing heavy admission pool. That pool is
  separate from the pilot's limits: Jason's six blade heavy slots and its cap policy
  are unchanged, and the pilot does not reduce them.

## 3. Workspace and base

- Workspace: a dedicated lane repository, `/home/sini/den-ag-design-teams/gen-lane-blade`.
  Today it does not exist: blade has no `~/den-ag-design-teams`.
- den-ag-design creates it the same way it created `gen-lane-bitstream`, as its own
  clone or worktree. Never the shared checkout `~/Documents/repos/sini/den-ag-design`
  (HEAD 737eb1a7c8, which H262 and den-ag-design-96 use).
- The recipe, from f5:
  - The lane repository is a local-only git repository with no remote, and it is never
    pushed.
  - Bitstream's lane was seeded by root commit 3ed59ff89a640407a31ffe5e30d7f67e8cad2f2c,
    which adds only `STATUS/HANDOFF.md`. That sha is also its
    `workspaces.0.base_revision`.
- Blade cannot reuse that seed, because bitstream's runbooks name bitstream paths and
  tags. Blade needs either its own seed commit, or a scoped copy of `tools/` with a
  re-written `CLOSE.md`.
- `baseRevision` is set to blade's seed sha.
- **DECISION D2:** blade's base: its own seed, or a copy of `tools/` and `CLOSE.md`.

## 4. Permitted caller and successor template

- Caller: the same-UID owner only (sini on blade, via owner_trust), plus the successor
  launched at close through the den-ag-design f5 seam.
- No Mission Control remote grant. The executor stays out of MC dispatch until a
  separate release adds one.
- No executor-side successor template exists. Bitstream's configuration has no
  templates key, only an owner-unsafe profile (`bitstream-headless`).
- The successor's brief is a prompt file passed to the close tool:
  `tools/close.py close … --prompt-file <file> --successor-close-default shutdown`.
  Bitstream's prompt file lives outside the repository, at
  `~/.local/state/den-close-pilot/bin/successor-prompt-lane.md`. Blade needs its own
  prompt file, naming blade paths and blade's tag.
- `close.py` still uses a shortcut until the lywe.17 seam is installed (`close.py:180`).
- Tag: bitstream uses `orchestrator.den-ag-design-bitstream`. It must never be the bare
  `orchestrator.den-ag-design`.
- **DECISION D1:** blade's tag. f5 suggests `orchestrator.den-ag-design-blade-lane`.

## 5. Sole-writer and no-duplicate fence

- Writer scope: the executor writes only inside `gen-lane-blade`. Its approved root is
  `den-ag-design-teams`, so it cannot reach the shared checkout that den-ag-design-96
  and H262 use.
- One live lane per tag. A successor launches only at its predecessor's close (the f5
  seam), never beside it. A launch while a lane with the same tag is live is refused,
  and the proof below shows that refusal.
- Against Jason's manual H262 fallback, the rule is one writer per unit. The lane's
  unit list is unknown today: the bitstream lane is at shutdown, with NEXT none.
- **DECISION D3:** the lane's first unit.
  - Prefer a single unit that is truly disjoint from H262's and 96's and is not
    critical, chosen from a fresh read of the lock at rollout.
  - If no such unit exists, wait for 96 to close naturally.
  - Do not reserve an idle lane, and do not stop 96.
- While the lane is live, H262 does
  not take those units, and the lane does not take H262's units. A unit moves only
  through close, with its outbox acked (as `h262-537cdb6f06` was).
- Against the live den-ag-design-96 on blade (Jason's manual session, the verified sole tracker WRITER c5972217): it keeps its own checkout and its own
  units. The lane's first launch waits until 96 has closed, or takes the single
  disjoint unit chosen under D3.
- Heavy runs go through den-ag-design's `STATUS/heavy-lock.zsh` on blade, as for every
  den session. Blade's host-wide heavy pool and its cap policy are unchanged.

## 6. Proof plan: boot, close, launch

Run on blade after deployment. Every step is a readback, with no hand edits.

1. **Boot.**
   - The executor unit is active, and `xmsg doctor` reports the `xmsg-lane` sha for sini.
   - check-config passes on the deployed RuntimeConfig. Pinned sockets come from
     `sockets.dir`; this is the stale-socket fix, 345c24f5.
   - shuo's daemon still reports the fleet pin.
2. **First launch.** The owner launches one teammate with the blade lane tag in
   `gen-lane-blade`.
   - Its cwd is the lane repository.
   - A write outside the approved root is refused.
   - A second launch with the same tag while the first is live is refused. This is the
     fence's positive control.
3. **Close.** The teammate closes, and its outbox is acked. The executor records the
   close, and the lane repository has no uncommitted state left behind.
4. **Successor launch.** The close tool launches the successor from blade's prompt file
   (`--successor-close-default shutdown`).
   - It has the same tag, the same repository and one live instance.
   - The lane's local head only moves forward. The lane repository is never pushed.
5. **Report.** One readback with unit states, shas and the refusal lines goes to 2a.

## 7. Rollback

- Fast rollback: stop the executor (`systemctl --user stop` the unit), then revert the
  blade settings to no executor and redeploy blade. This keeps sini's daemon on the
  lane pin.
- Full rollback: also drop `laneUsers` on blade, so sini's daemon returns to the fleet
  pin, and redeploy.
- Either way, the lane repository is left as it is (local only, nothing deleted), and
  its head stays as evidence. Units the lane owned go back to H262 by close, or by
  2a's explicit handover if the lane was stopped mid-unit.
- Hub order (#533): blade is a leaf, so it can roll back on its own.

## Decisions for the owner

These go to the owner with the deploy-green.

- **D1:** blade's lane tag. f5 suggests `orchestrator.den-ag-design-blade-lane`; it is
  never the bare `orchestrator.den-ag-design`.
- **D2:** blade's base: its own seed commit, or a scoped copy of `tools/` with a
  re-written `CLOSE.md`.
- **D3:** the lane's first unit.
  - Prefer one unit that is truly disjoint from H262's and 96's, not critical, and
    chosen from a fresh lock read at rollout.
  - If none exists, wait for 96 to close naturally.
  - Do not reserve an idle lane, and do not stop 96.
- **D4:** blade's xmsg-lane sha, which must be a green sha containing f9182c37. Blade
  shares bitstream's input only if the shas match.
