# Mission Control on axon: cut-over plan

Status: switched on, fresh (owner, 2026-12-10).
`settings.kubernetes.services.ai.mission-control.collector.enable` is `true` in
`modules/den/clusters/axon.nix`.

## Summary

Mission Control (`mc.json64.dev`, the fleet node `sini.collector`) moves from
cortex's host collector to a pod on axon (namespace `collector`, xmsg's Helm
chart in collector mode, pinned at sini/xmsg
`9735ced789bbb97b230940081ef02ddd08d6e8ca` through the `xmsg-collector-chart`
input). The pod replaces the host collector outright: there is no shadow phase
in which both serve or both observe.

## What the switch changes

One option, `collector.enable` on axon, drives every side. Measured by building
`nixidyEnvs.x86_64-linux.axon.environmentPackage` at `mc-k8s-v2` (0d247c5b) with
the option off and on and comparing the trees (`diff -rq`):

| Argo CD application     | Off                                                                                                                                                                                    | On                                                                                                                                                                                                                                                                                                                                                                                     |
| ----------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `apps`                  | -                                                                                                                                                                                      | `Application-mission-control` (automated sync, prune, self-heal)                                                                                                                                                                                                                                                                                                                       |
| `bootstrap`             | -                                                                                                                                                                                      | `Namespace-collector`                                                                                                                                                                                                                                                                                                                                                                  |
| `mission-control` (new) | -                                                                                                                                                                                      | StatefulSet, Service, `HTTPRoute-mission-control`, `Backend-mission-control`, two Certificates (`-federation`: `spiffe://json64.dev/ns/collector/sa/sini`; `-web-tls`: `mc.json64.dev`), three SopsSecrets (`-config`, `-ca`, `-secrets`), NetworkPolicy, `CiliumClusterwideNetworkPolicy-allow-mission-control-egress`, restart CronJob with its ServiceAccount, Role and RoleBinding |
| `envoy-gateway-proxy`   | `HTTPRoute-cortex-mission-control`, `Backend-cortex-mission-control`, `BackendTrafficPolicy-cortex-mission-control`, `CiliumNetworkPolicy-allow-gateway-cortex-mission-control-egress` | - (pruned)                                                                                                                                                                                                                                                                                                                                                                             |

DNS does not move: `coredns` and `blocky` are byte-identical off and on, because
the record is the cluster's (`served-domains`) in both states.

On the hosts the same option, through `mcCluster` in `xmsg-fleet.nix`,
`applications/dev/ai/mcp/xmsg.nix`, `agents/xmsg-executor.nix` and
`services/ai/mission-control.nix`:

- `sini.collector` becomes the pod's cluster-CA SPIFFE ID with
  `networks = [ "lan" ]`, and the host-collector entries are dropped.
- cortex's host collector unit, its `mc.json64.dev` ACME certificate, the agenix
  secrets behind it, and its `gateway-upstreams` record (`environment = null`)
  all turn off.
- cortex grants `sini.collector` `executor_observe`, `execute`, `approve`,
  `live_view` and `pane`, and sets `programs.xmsg.server.executorForward` (xmsg
  #528), so remote list, launch, stop and Approve/Deny reach its executor.
- each node that lists `sini.collector` in `observedBy` opens its xmsg port to
  the axon control-plane CIDR in nftables (Cilium masquerades pod egress to the
  node IP).

Host toplevels, by `drvPath`, with the switch off and on at 0d247c5b. Every
evaluation was capped at 12G.

| Host                             | Switch on changes it |
| -------------------------------- | -------------------- |
| axon-01, axon-02, axon-03        | no                   |
| bitstream, blade, cortex, uplink | yes                  |
| patch (darwin)                   | yes                  |

The hosts that change are the ones that run an xmsg node `sini.collector`
observes. Their xmsg grants change with the switch, and so do the nftables rules
on the NixOS hosts and, on cortex, the collector and `executorForward`. All five
deploy in step 2.3.

## Order

### 1. Image unit lands first

Branch `xmsg-image-9735ced` (89af3ccf) moves `images/sini/xmsg` to `sha-9735ced`
(`sha256:308b9f305a05004e09fad6ee3280ef0b12d80f1d1045c6f6b81eafe7bebfafc9`) with
`oci-image-updater update sini/xmsg --tag sha-9735ced`. Its consumers on main
are genie-guard and xmsg-gateway, and the pod picks up the same pin once the
switch is on. The image runs the collector mode that the chart at 9735ced7
expects, with unauthenticated `/healthz` for the probes. After it lands, rebase
this branch so that `images/sini/xmsg` is the new pin. Otherwise the StatefulSet
would render `sha256:a0a907a8…` (sha-52f3b49), which predates the chart.

The image unit has to land first because of xmsg's rollout rule. Any pin at or
after 6d050b5b carries xmsg #533, so xmsg rolls out leaves first and hubs after
them. The image unit moves only the leaves: xmsg-gateway's leaf, which uses
cortex as its hub, and the genie-guard pod. On main the hosts, which include the
hub, stay on d78e14e4, before #533. They move to 9735ced7 when this branch's
`xmsg` input lands, and that happens with the branch merge, while the switch is
still off.

### DECISION (owner): copy the state, or start fresh

**State:** fresh (owner, 2026-12-10). The pod starts on an empty volume; no
export and no `stateImport`.

- **Copy** (recommended): cortex's two stores move into the pod's volume through
  the import Job in step 2. `authority.sqlite` carries the browser and owner
  records, reviewer invites, Artemis's reviewer principals, community
  principals, tombstones and the audit history. `collector.sqlite` carries the
  observation history.
- **Fresh**: the pod starts on an empty volume. Every record above is gone,
  including the audit history and every revocation and tombstone. A principal
  that was revoked on cortex has nothing on the pod to stop it signing in again
  if it still passes kanidm and the allowlist. Owner sign-in rebuilds the owner
  record, and reviewer invites and Artemis's principals have to be issued again.

With fresh, skip the export (2.2) and leave out `stateImport` in 2.3. The commit
then starts the pod at once, and steps 2.4-2.6 do not apply.

### 2. Switch the pod on, and the route with it

The pod and mc.json64.dev's route move in one Argo CD sync. This is accepted,
and the rollback is the reverse sync. The five host toplevels the switch changes
(bitstream, blade, cortex, uplink and patch, table above) deploy in this step as
well. With copy, the import runs before the pod ever serves: the application
declares the volume claim itself, so the import Job can fill it while the
StatefulSet is at 0 replicas.

1. **Stop cortex's collector.** As sini on cortex, run
   `systemctl --user stop xmsg-observe-collector`, then check that
   `systemctl --user is-active xmsg-observe-collector` prints `inactive`.
   Mission Control is down from here on. Do not deploy cortex again before step
   2.3, because a home-manager activation could start the unit again.
2. **Export on cortex.** The state directory is the unit's `--state-dir`,
   `/home/sini/.local/state/xmsg/observe-collector`. It holds
   `authority.sqlite`, `collector.sqlite`, `authority.lock` and `admin.sock`.
   Only the two `.sqlite` files move. Both stores use rollback journals
   (`authority.sqlite` is `journal_mode=DELETE`), so a cleanly stopped store has
   no `-journal` file beside it.

   `xmsg backup` skips `authority.sqlite` (xmsg-dcnm), so this manual export of
   the two files stays until that fix lands.

   ```sh
   src=/home/sini/.local/state/xmsg/observe-collector
   exp=$(mktemp -d)   # 0700, outside git and the Nix store
   ls "$src"/*-journal "$src"/*-wal 2>/dev/null && echo 'hot journal: start and stop the collector again' && exit 1
   cp "$src/authority.sqlite" "$src/collector.sqlite" "$exp/"
   for f in authority.sqlite collector.sqlite; do
     nix shell nixpkgs#sqlite -c sqlite3 "file:$exp/$f?mode=ro" 'PRAGMA integrity_check;'   # expect: ok
   done
   (cd "$exp" && sha256sum authority.sqlite collector.sqlite > SHA256SUMS && cat SHA256SUMS)
   ```

3. **One commit: switch on, with the import.** In
   `modules/den/clusters/axon.nix`, set `collector.enable = true;` and
   `collector.stateImport = true;`. Run `nixidy-sync` with keys, so that the
   three new SopsSecrets are encrypted, and land the commit on main. Deploy
   bitstream, blade, cortex, uplink and patch with colmena. In the
   `mission-control` application, Argo CD then works in sync-wave order:
   - Wave -1: PVC `state-mission-control-0` (2Gi, `longhorn`, ReadWriteOnce).
     Longhorn binds it at once, because its binding mode is `Immediate`.
   - Wave 0: the StatefulSet at `replicas: 0`, ConfigMap
     `mission-control-state-import`, Job `mission-control-state-import`, and the
     rest of the application.

   The Job pod binds the claim and waits up to an hour for `/staging/READY`. The
   route moves in the same sync (see below). It has no ready backend yet, so
   `mc.json64.dev` answers with an error until step 2.6.

4. **Transfer** with kubectl, from the operator's machine. The data goes into
   the Job pod's staging `emptyDir` and nowhere else:

   ```sh
   pod=$(kubectl -n collector get pod -l job-name=mission-control-state-import -o jsonpath='{.items[0].metadata.name}')
   for f in authority.sqlite collector.sqlite SHA256SUMS; do
     kubectl -n collector cp "$exp/$f" "$pod:/staging/$f" -c import
   done
   kubectl -n collector exec "$pod" -c import -- touch /staging/READY
   ```

5. **Verify.** Run
   `kubectl -n collector logs -f job/mission-control-state-import`. The log is
   one JSON line per event:
   - `source ok`: the store's sha256 matches `SHA256SUMS` and its
     `integrity_check` is `ok`.
   - `copied`, once per store: `source_sha256` equals `copy_sha256`, and the
     copy's `integrity_check` is `ok`.
   - `done`.

   Both sha256 values must match the `SHA256SUMS` printed in step 2.2, and the
   Job must show `Complete`. Any `refused` line ends the Job with exit 1, before
   anything has been copied. To run it again, delete the Job
   (`kubectl -n collector delete job mission-control-state-import`); Argo CD's
   self-heal recreates it. Do not toggle `stateImport` off to retry, because
   that starts the pod. A `moved aside` line appears only on such a re-run, when
   an earlier attempt already wrote stores. Those stores go to
   `/var/lib/xmsg/pre-import-<epoch>` and are not deleted.

6. **First start.** Set `stateImport = false` (or delete the line) and land it.
   The StatefulSet goes to `replicas: 1` and adopts the declared claim, whose
   name is the one its `state` template would produce:
   `<template>-<statefulset>-<ordinal>`, so `state-mission-control-0`. Argo CD
   prunes the Job and its ConfigMap. The PVC is still declared, so it is not a
   prune candidate. The pod starts on the imported stores. The chart's `prepare`
   init container sets files to 0600 and the directory to 00700 again.
7. **Delete the export.** It holds the authority store. Run `rm -r "$exp"` on
   cortex.

Then run the readbacks in step 4.

How the route moves: in the same render that adds `HTTPRoute-mission-control`,
`envoy-gateway-proxy` loses `HTTPRoute-cortex-mission-control` together with its
Backend, BackendTrafficPolicy and egress policy, and Argo CD prunes them. The
new route attaches to `default-gateway`, section `json64-dev-https`, and
forwards to the Backend `mission-control.collector.svc.cluster.local:9428`. It
re-encrypts with SNI `mc.json64.dev` against the pod's publicly trusted
certificate. DNS does not change.

#### Named risk: two HTTPRoutes for mc.json64.dev during the sync

`mission-control` and `envoy-gateway-proxy` are separate applications, and each
syncs on its own schedule. For a while both `HTTPRoute-mission-control` and
`HTTPRoute-cortex-mission-control` may claim `mc.json64.dev` on the same
listener.

- **Expected behaviour.** Gateway API's conflict rules should let the older
  route, cortex's, win. Its backend has been down since step 2.1, so requests
  fail until `envoy-gateway-proxy` prunes it. This was not tested against Envoy
  Gateway.
- **Detect.**
  `kubectl -n envoy-gateway-proxy get httproute cortex-mission-control` still
  exists after `mission-control` is Synced, or `https://mc.json64.dev` answers
  503 once the pod is Ready.
- **Remedy.** Sync `envoy-gateway-proxy` by hand in Argo CD, which prunes the
  old route. This is a sync of committed state, not a new change.
- **Rollback.** If the pod's route misbehaves, follow the rollback below. The
  reverse sync restores cortex's route and prunes the pod's. In that direction
  the pod's route is the older one, so it keeps winning until `mission-control`
  is pruned. During that window the pod still serves, and once it is pruned
  cortex's collector serves.

#### Named risk: the first start against the liveness probe

agy read this back on xmsg main 20e2db0b, against this plan's collector.json
(sha256 7bfe3b29…):

- `/healthz` is unauthenticated, returns an empty body over `web_tls`, and
  answers before the issuer check.
- The collector binds `:9428` last. Before that it runs OIDC discovery (up to
  ~20 s against a slow Kanidm), opens the authority, runs `recover_commands`,
  opens the store, and replays 200 entries.
- A failed discovery exits at once with rc=1, so the pod goes into
  CrashLoopBackOff rather than hanging unready.

K1's liveness probe runs first at 30 s, every 20 s, and restarts the pod after
three failures, about 70 s in. With the imported 15.6 MB store that leaves
roughly 50 s of margin on the first start, when `stateImport = false`.

- **Detect.** Liveness restarts in the first minute after the state import:
  `kubectl -n collector get pod mission-control-0` shows restarts, and
  `kubectl -n collector describe pod mission-control-0` shows liveness probe
  failures.
- **Remedy.** Raise the liveness `initialDelaySeconds` or add a `startupProbe`.
  K1's chart at 9735ced7 hard-codes both probes in
  `charts/xmsg/templates/collector.yaml` and has no values for them. So the
  remedy is a nixidy `lib.mkForce` override of the rendered StatefulSet's
  container probes. An xmsg chart change that exposes probe values is filed only
  if a cut-over actually shows liveness restarts; today there is a margin, not
  an observed failure.
- **Rollback.** Nothing to roll back. The store is not modified by a restart, so
  the pod retries until it starts or the override lands.

### 3. Retire cortex's host collector

The switch already gates cortex's collector off (`collectorOn` requires
`mcCluster == null`, and the host aspect is wrapped in `lib.mkIf (!inCluster)`).
This step removes the host-side declarations, so that turning the pod off later
cannot bring the host collector back silently. It is one commit in
`modules/den/hosts/cortex.nix`:

- In `den.hosts.x86_64-linux.cortex.settings`: set
  `applications.dev.ai.mcp.xmsg.federation.collector.enable = false;`, or remove
  the `federation.collector` block (`enable`, `subject`, `kanidmDomain`).
- In `den.aspects.cortex.includes`: remove `services.ai.mission-control`.
- Keep
  `applications.dev.ai.mcp.xmsg.federation.observedBy = [ "sini.collector" ];`.
  The pod still observes cortex, and cortex is its remote executor.
- Do not set `networks` on cortex's collector. Host-collector entries are
  dropped while the pod is on, and the field would have no effect there.

Measured with the switch on in a scratch worktree, applying these two edits
(`enable = false` and the dropped include): only cortex's toplevel changes, and
every other host and the axon environment are byte-identical. `nix-diff` traces
cortex's change to the `services.security.acme` aspect, which
`services.ai.mission-control` includes. Its impermanence mount
`unit-var-lib-acme.mount` and the persistence manifest drop out, because nothing
else on cortex uses ACME. The collector itself was already off. Step 4 therefore
needs a cortex deploy of its own, and the old certificate's files stay on
cortex's persistent storage, no longer mounted.

### 4. Proof readbacks

Check each of these after step 2.6. Except where an item says otherwise, check
it through `https://mc.json64.dev` with the owner's account.

1. **Kanidm OIDC discovery from the pod.** The pod started at all, which already
   implies discovery: the collector refuses to start when discovery fails
   (`mission_control.issuer: OIDC discovery failed`). Confirm it directly:
   `kubectl -n collector logs mission-control-0 -c collector` carries no
   discovery error, and the pod is Ready. A failure here points at the
   `allow-mission-control-egress` `world:443` rule or at the gateway's
   `idm.json64.dev` route.
2. **Sources up.** `/healthz` is ready, and every source in the rendered config
   reports fresh. Direct: `matrix-xmsg.bitstream`, `sini.bitstream`,
   `sini.cortex` and `sini.uplink-dev`. Relayed through `sini.cortex`:
   `sini.blade` and `sini.patch`.
3. **Sign-in.** The kanidm `mission-control` client completes `/login/callback`.
   With copy, a browser session from cortex still works.
4. **Sign-out.** The session ends, and a reload asks for sign-in again.
5. **Remote executor list.** `sini.cortex`'s executor appears with its sessions.
6. **Approve/Decide.** A pending approval on cortex is decided from Mission
   Control and reaches cortex's executor through `executorForward`, over the
   node-local approval channel.
7. **Imported records (copy only).** The reviewer and community principals and
   the tombstones are present. Run the image's
   `xmsg observe-collector admin --state-dir /var/lib/xmsg/collector list`, and
   then `audit`, through
   `kubectl -n collector exec mission-control-0 -c collector`. Both show
   cortex's records, and the audit history continues from before the cut-over.

## Deploy order for the package (xmsg pin at or after the green sha)

Every unit moves to the same green xmsg sha: the hosts' `xmsg` lock, the
`xmsg-collector-chart` input, and the image tag (`images/sini/xmsg`). Three xmsg
changes set the order:

- #533 (first in 6d050b5b): leaves before hubs.
- #564 (first in ffb11809): the collector refuses `auth` beside
  `mission_control`.
- #570 (first in 0f022b57): executor Status and Result carry a SAFE/UNSAFE
  trust-profile label that strict collector readers must understand, so
  collectors move before the executors they read.

1. **collector-drop-auth on cortex** (branch `collector-drop-auth`). It may ride
   in the same cortex deploy as the pin, never after it.
2. **Leaves:** the image unit (xmsg-gateway leaf pods and genie-guard), then
   blade, patch and uplink-dev.
3. **Hubs and collectors:** cortex, whose MC collector and executor restart
   together in one deploy. A poll during that restart can at worst give a
   transient decode error, so no held executor is needed. Then the K2 pod, when
   it is cut over.
4. **Other executors:** bitstream's lane. It goes last, or stays on its own
   `xmsg-lane` pin until that lane is re-pinned.

**Cross-host rule.** The K2 pod is a collector that reads cortex's executor
remotely. While the pod is live, its image tag must be at or after cortex's xmsg
pin. Otherwise its strict reader fails on every cortex executor poll from #570
on. The image unit is therefore re-pinned to the same green sha as the hosts,
not left at `sha-9735ced`. Rollback goes in reverse: roll back executors and
hubs before rolling the pod's image back below them.

## Rollback

Undo the steps in reverse order:

1. Re-enable cortex's collector: revert step 3's commit, so that
   `federation.collector.enable = true` and `services.ai.mission-control` is
   back in cortex's includes.
2. Reverse sync, which points the route back and switches the pod off in one
   commit. Set `collector.enable = false`, run `nixidy-sync`, and land the
   commit. Argo CD renders `HTTPRoute-cortex-mission-control` in
   `envoy-gateway-proxy` again and prunes the `mission-control` application.
   Deploy bitstream, blade, cortex, uplink and patch. Before cortex's collector
   starts, copy the pod's stores back to cortex's state directory if anything
   recorded after the cut-over should survive. Use the same tools in reverse:
   `kubectl cp` out of a pod that mounts the claim, then integrity_check and
   sha256.

The volume survives the rollback. The application declares PVC
`state-mission-control-0` with
`argocd.argoproj.io/sync-options: Prune=false,Delete=false`, so Argo CD neither
prunes it nor deletes it with the application. The chart also sets
`persistentVolumeClaimRetentionPolicy` to `Retain` on both delete and
scale-down. Confirm that `collector/state-mission-control-0` is still there
before relying on it. If the switch goes on again later, the application
declares the same claim and picks it up. A new import then moves the existing
stores aside, and nothing is overwritten.

## Notes

- **New source.** With the switch on, the pod is a routed collector. Its sources
  come from lib.fleet's `collectorSourcesFor` over `networks = [ "lan" ]`, so
  `matrix-xmsg.bitstream` becomes a source. Cortex's collector never had it. The
  source is metadata-only.
- **Service account.** In collector mode the chart sets no `serviceAccountName`,
  so the pod runs as `default` in `collector`. The boundary is the namespace
  check in xmsg-ca, which admits only `ns/<ns>/sa/<sa>`, and the federation
  certificate names `sa/sini` in `ns/collector`. The necessity pass found no
  chart change is needed, so no chart ticket is filed. The import Job also runs
  as `default`, with no token mounted.
- **Rollout order.** Pins at or after xmsg 6d050b5b include #533, and 9735ced7
  is one of them. Leaves roll out first and hubs after them, as described in
  step 1.
- **No `auth` block.** `collectorJson` no longer renders `auth`. With
  `mission_control` set, the collector builds no introspection verifier, so the
  block parsed and went unused. xmsg-ufv4 tracks making config load refuse
  `auth` alongside `mission_control`. Once that fix lands, a configuration with
  both stops loading.
- **Declared claim.** Whenever the switch is on, the application declares PVC
  `state-mission-control-0`. Its spec copies the chart's `state`
  volumeClaimTemplate (ReadWriteOnce, 2Gi, `longhorn`; the size and class come
  from the same `let` values as the chart's `persistence`). It is annotated
  `Prune=false,Delete=false` and sync-wave `-1`. The StatefulSet controller
  names a template claim `<template>-<statefulset>-<ordinal>`, so it adopts this
  claim rather than creating another.
- **State import Job.** `settings.collector.stateImport` (default `false`) adds
  only three things: `replicas: 0` on the StatefulSet (a `mkForce` over the
  chart's fixed `1`), ConfigMap `mission-control-state-import` (the script
  `_mission-control-state-import.py`), and Job `mission-control-state-import`.
  - **Job spec.** `python:3-alpine` pinned by digest; uid, gid and fsGroup 10001
    (the chart's); read-only root filesystem; all capabilities dropped; no
    service account token. `backoffLimit: 0` and `activeDeadlineSeconds: 4200`.
  - **Volumes.** The claim `state-mission-control-0` at `/var/lib/xmsg`, a 1Gi
    `emptyDir` at `/staging`, and the script.
  - **Where the data goes.** The stores never enter git, the Nix store or a
    Secret. They exist only in the operator's temporary directory on cortex, the
    Job's `emptyDir`, and the volume.
  - **Tested** locally against throwaway SQLite files:
    - a good import (rc 0, both sha256 values equal, an existing store moved
      aside);
    - a tampered transfer (`transfer checksum mismatch`, rc 1);
    - a source that is corrupt but whose checksum matches
      (`source integrity_check failed`, rc 1);
    - a missing READY (`no READY in staging before the deadline`, rc 1).

- **Switch off is unchanged.** Against `mc-k8s-v3` and again against
  `mc-k8s-v4`, all eight host `drvPath`s (axon-01, axon-02, axon-03, bitstream,
  blade, cortex, uplink and darwin patch) and the axon environment's drv are
  byte-identical.
- **Switch on, compared with v3.** The manifest changes are `collector.json`
  losing `auth` and the declared PVC.
- **Switch on with `stateImport = true`.** On top of that, the only additions
  are the ConfigMap, the Job and `replicas: 0`. The PVC is byte-identical with
  `stateImport` on and off.

## Validation of the rendered collector.json (9735ced7)

There is no `check-config` for the collector at 9735ced7. Only `xmsg-executor`
has one. `xmsg observe-collector` takes a single subcommand, `admin`. The two
closest checks were run on the switch-on `collector.json` without `auth`.

**Input.** It was evaluated from a scratch worktree of this branch with
`enable = true` that was never committed:
`nix eval --raw .#nixidyEnvs.x86_64-linux.axon.config.applications.mission-control.resources.secrets.mission-control-config.stringData."collector.json"`.

- Its sha256 is
  `7bfe3b2943558ad713162a026a0bb0c5f380fcae9b7bf8eabb051d9f54f84dce`.
- It is byte-identical to `collector.json` in the built environment's
  `SopsSecret-mission-control-config.yaml`.
- Compared with the previous render (sha256 `7a110e8f…`), it is the same JSON
  minus `auth` (`jq -S 'del(.auth)'`).

**Binary.**
`nix build github:sini/xmsg/9735ced789bbb97b230940081ef02ddd08d6e8ca#packages.x86_64-linux.default`.

**Throwaway secrets.**

- a P-256 CA;
- a client certificate for `spiffe://json64.dev/ns/collector/sa/sini`;
- a web certificate for `mc.json64.dev`;
- a 32-byte upstream token key;
- a random OIDC client secret;
- a one-line allowlist.

The keys are PKCS#8 and every file is mode 0600.

**Path rewrite.** One rewrite was made: the prefix `/etc/xmsg-collector/` became
the temp directory, 13 occurrences. The collector opens every file, so it fails
without the rewrite (see the controls below). The rewrite touches:

- `client_cert`, `client_key`, `web_tls.cert` and `web_tls.key`;
- every source's and relay's `ca`;
- `mission_control.client_secret_file`, `allowlist_file` and
  `upstream_token_key_file`.

1. **Offline administrative load.** `Config::load`, `mission_control.validate()`
   and `authority_config` run, with no network access:

   ```
   xmsg observe-collector admin --state-dir <empty 0700 dir> --config <rewritten collector.json> list
   []
   Administrative action ran offline. Changes take effect at the next start.
   rc=0
   ```

2. **Startup dry run** in a namespace without a network, listening on the
   chart's address:

   ```
   unshare -rn xmsg observe-collector --config <rewritten collector.json> --state-dir <empty 0700 dir> --listen 0.0.0.0:9428
   Error: Configuration("mission_control.issuer: OIDC discovery failed: Unavailable")
   rc=1
   ```

   The run reaches OIDC discovery, which is the first step that needs the
   network. Before it, these all pass:
   - the config parse;
   - the per-source rules, including that a relay hub is a SPIFFE ID if and only
     if the relay has a `ca`;
   - the remote-executor check (`sini.cortex` must be a direct source);
   - web TLS;
   - the client credentials and every CA;
   - `mission_control.validate()`;
   - the upstream token key.

   The run was not taken past discovery. That would make it poll the live fleet
   with a throwaway certificate.

**Controls.**

| Control                                                                       | Output                                               | rc  |
| ----------------------------------------------------------------------------- | ---------------------------------------------------- | --- |
| un-rewritten file, startup                                                    | `Configuration("web_tls: invalid cert or key file")` | 1   |
| un-rewritten file, admin load                                                 | `Admin(Configuration)`                               | 1   |
| one direct source turned into a relay whose hub is not a SPIFFE ID, `ca` kept | `invalid collector configuration`                    | 1   |

## Open questions

1. **Envoy Gateway route conflict.** The order described under the named risk
   follows Gateway API's rules, and it was not tested on this cluster.
2. **Discovery and polling not exercised locally.** The local checks stop at
   OIDC discovery. Kanidm discovery from the pod, the egress policy, and source
   admission of the new SPIFFE identity are proved only by step 4's readbacks.
3. **Adoption untested.** That the StatefulSet adopts a claim declared before
   its first start, and that Argo CD reports the claim Synced afterwards,
   follows Kubernetes' claim naming. It was not exercised on the cluster.
