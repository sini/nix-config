# Longhorn: a pod stuck in Init on a stale engine binding

After a node or network blip, Longhorn can leave a volume's engine running in
the **old** node's instance manager while the replacement pod lands on another
node. The volume never detaches from the old node, so it can't attach to the new
one, and the pod waits in `Init` indefinitely. xmsg-gateway was down for 2.5
hours from this on 2026-12-16 (21:39Z to 00:19Z).

The `longhorn-stale-engine-heal` CronJob (every 5 minutes, in `longhorn-system`)
fixes this automatically for opted-in workloads. Use this runbook when it
doesn't, or for a workload that isn't opted in.

## Symptoms

- The pod is `Init:0/N` (or `ContainerCreating`), with the event
  `FailedAttachVolume … rpc error: code = DeadlineExceeded … failed to attach to node <new>`.
- The Longhorn volume is `attaching`, and its engine is `stopped` or `error`.
- longhorn-manager on the new node logs:
  `instance <vol>-e-0 NodeID <new> is not the same as the instance manager <im> NodeID <old>`.
- The old node's instance manager still lists the engine:

  ```sh
  kubectl -n longhorn-system get instancemanagers.longhorn.io -o json \
    | jq -r '.items[] | "\(.spec.nodeID) \((.status.instanceEngines // {}) | keys | join(","))"'
  ```

- Alerts: `KubePodNotReady` and `KubeDeploymentReplicasMismatch` fire after
  about 15 minutes.

## Fix

The fix is to let the volume detach completely. You don't need to delete an
engine or a replica.

1. **Stop Argo from undoing the scale-down.** For a workload that isn't opted
   in, pause auto-sync on both the parent app-of-apps and the child Application.
   With only the child paused, `apps` re-syncs the child's spec within seconds,
   and self-heal brings the replica back.

   ```sh
   kubectl -n argocd patch application apps --type json -p '[{"op":"remove","path":"/spec/syncPolicy/automated"}]'
   kubectl -n argocd patch application <app> --type json -p '[{"op":"remove","path":"/spec/syncPolicy/automated"}]'
   ```

   Opted-in workloads (below) have `/spec/replicas` in their Application's
   `ignoreDifferences`, so skip this step for them.

2. **Scale the workload to 0, and wait** until the volume is `detached`, the old
   instance manager no longer lists the engine, and no VolumeAttachment remains.
   On 2026-12-16 this took under a minute.

   ```sh
   kubectl -n <ns> scale deploy/<name> --replicas=0   # or sts/<name>
   kubectl -n longhorn-system get volumes.longhorn.io <pvc-…> -o jsonpath='{.status.state}'
   ```

3. **Scale back** to the original count. The volume attaches on the scheduled
   node, and a failed replica rebuilds from the healthy one.

4. **Restore Argo auto-sync** if you paused it in step 1:

   ```sh
   kubectl -n argocd patch application apps --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
   kubectl -n argocd patch application <app> --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
   ```

If the volume doesn't detach after a few minutes at 0 replicas, use a normal
Longhorn volume detach. Deleting the engine instance or a replica is the
irreversible step, so get a second look first.

## CloudNativePG instances

A CNPG instance pod has no Deployment or StatefulSet to scale, and the operator recreates
a deleted pod within seconds, so the volume never detaches. Pause the operator for that
cluster instead (2026-12-21, media-pg-2 after a k3s restart on the axon nodes):

```sh
kubectl -n <ns> annotate cluster <cluster> cnpg.io/reconciliationLoop=disabled --overwrite
kubectl -n <ns> delete pod <cluster>-<n>        # a replica; the primary keeps serving
# wait until the volume is `detached` and no instance manager lists its engine (~1 min)
kubectl -n <ns> annotate cluster <cluster> cnpg.io/reconciliationLoop-
```

The operator then recreates the same instance on its PVC, and the volume attaches on the
scheduled node. Deleting the pod alone, without the pause, does not clear it.

## The watchdog

`modules/den/aspects/kubernetes/services/storage/longhorn/stale-engine-heal.py`
runs steps 2 and 3 when all of these hold:

- an engine's instance manager is on a different node from the engine;
- its volume is `attaching`;
- the engine isn't running;
- a pod using the volume's PVC has been not-Ready for 10 minutes;
- that pod's Deployment or StatefulSet carries
  `longhorn.json64.dev/stale-engine-heal=true`.

It records the replica count in the
`longhorn.json64.dev/stale-engine-heal-replicas` annotation before scaling to 0.
If a run dies partway through, the next run restores the count from that
annotation.

Opted in: `xmsg-gateway` (Deployment) and `mission-control` (StatefulSet). To
opt in another workload, add the label to it, and add `ignoreDifferences` on
`/spec/replicas` to its Argo Application (see `xmsg-gateway.nix`).

Check its runs:

```sh
kubectl -n longhorn-system logs job/$(kubectl -n longhorn-system get jobs --sort-by=.metadata.creationTimestamp -o name | grep stale-engine | tail -1 | cut -d/ -f2)
```
