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
  they run the same sha. Otherwise blade gets its own input.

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

- Profile: owner-unsafe, under owner_trust (same UID), as on bitstream.
- No tmux templates in the first cut. bitstream runs none.
- Capacity: 32 CPUs and 93 G RAM. The standing cap of 2 heavy den runs per host applies,
  and the executor's own runs count towards it.

## 3. Workspace and base

- Workspace: a dedicated lane repository, `/home/sini/den-ag-design-teams/gen-lane-blade`.
  Today it does not exist: blade has no `~/den-ag-design-teams`.
- den-ag-design creates it the same way it created `gen-lane-bitstream`, as its own
  clone or worktree. Never the shared checkout `~/Documents/repos/sini/den-ag-design`
  (HEAD 737eb1a7c8, which H262 and den-ag-design-44 use).
- Base: `baseRevision` unset, as on bitstream. The lane's own checkout determines the
  base. The commit it starts from is named by f5 at creation time.
- Open for f5: confirm gen-lane-bitstream's creation recipe and the base sha for blade.

## 4. Permitted caller and successor template

- Caller: the same-UID owner only (sini on blade, via owner_trust), plus the successor
  launched at close through the den-ag-design f5 seam.
- No Mission Control remote grant. The executor stays out of MC dispatch until a
  separate release adds one.
- Successor template: the xmsg-lywe.17 template that bitstream uses, with a lane tag
  for blade (e.g. `gen-lane-blade`), distinct from bitstream's and never the bare writer
  tag.
- Open for 2a / f5: the exact template name and tag spelling from xmsg-lywe.17.

## 5. Sole-writer and no-duplicate fence

- Writer scope: the executor writes only inside `gen-lane-blade`. Its approved root is
  `den-ag-design-teams`, so it cannot reach the shared checkout that den-ag-design-44
  and H262 use.
- One live lane per tag. A successor launches only at its predecessor's close (the f5
  seam), never beside it. A launch while a lane with the same tag is live is refused,
  and the proof below shows that refusal.
- Against Jason's manual H262 fallback, the rule is one writer per unit. Before first
  launch, 2a and f5 name the units the blade lane owns. While the lane is live, H262 does
  not take those units, and the lane does not take H262's units. A unit moves only
  through close, with its outbox acked (as `h262-537cdb6f06` was).
- Against the live den-ag-design-44 on blade: it keeps its own checkout and its own
  units. The lane's first launch waits until 44 has either closed or been given a
  disjoint unit list, as 2a records.
- Heavy runs go through den-ag-design's `STATUS/heavy-lock.zsh` on blade, as for every
  den session. That gives the lane and 44 two slots at most.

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
4. **Successor launch.** The f5 seam launches the successor from the xmsg-lywe.17
   template.
   - It has the same tag, the same repository and one live instance.
   - The lane's head moves forward only, and is pushed.
5. **Report.** One readback with unit states, shas and the refusal lines goes to 2a.

## 7. Rollback

- Fast rollback: stop the executor (`systemctl --user stop` the unit), then revert the
  blade settings to no executor and redeploy blade. This keeps sini's daemon on the
  lane pin.
- Full rollback: also drop `laneUsers` on blade, so sini's daemon returns to the fleet
  pin, and redeploy.
- Either way, the lane repository is left as it is, with nothing deleted, and its
  pushed head stays as evidence. Units the lane owned go back to H262 by close, or by
  2a's explicit handover if the lane was stopped mid-unit.
- Hub order (#533): blade is a leaf, so it can roll back on its own.
