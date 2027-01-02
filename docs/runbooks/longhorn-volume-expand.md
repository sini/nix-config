# Longhorn: make a volume bigger

Use this when `KubePersistentVolumeFillingUp` fires for a Longhorn volume and
the data in it is worth keeping. The resize happens online: the pod keeps
running and nothing is unmounted.

**A volume can't be shrunk afterwards.** Going back means a new, smaller volume
and a copy, so choose the size once.

The commands use `syncthing-hub` (namespace `syncthing`, 20Gi to 50Gi) as the
example.

```sh
export KUBECONFIG=$HOME/.config/kube/config
NS=syncthing PVC=syncthing-hub
PV=$(kubectl -n "$NS" get pvc "$PVC" -o jsonpath='{.spec.volumeName}')
```

## 1. Decide: grow it or clean it up

The alert extrapolates from a few hours of samples, so its "four days" is not a
measurement. Look at several days of use in Prometheus or Grafana:

```promql
kubelet_volume_stats_used_bytes{persistentvolumeclaim="syncthing-hub"}
```

- **Steady growth, or a level line close to full:** grow it.
- **A jump:** find what was written first. A bigger volume only delays the
  alert.
- **Free space in the filesystem but a large Longhorn "actual size":** that is
  snapshots and untrimmed blocks. The nightly `filesystem-trim` job handles it,
  and a resize doesn't help.

An NFS claim (`*-nfs`) reports the NAS's free space. This runbook doesn't apply
to it.

## 2. Check that it can grow

```sh
# Bound, and the class allows expansion (must print true)
SC=$(kubectl -n "$NS" get pvc "$PVC" -o jsonpath='{.spec.storageClassName}')
kubectl get sc "$SC" -o jsonpath='{.allowVolumeExpansion}{"\n"}'

# Must be: attached healthy blockdev. The last number is the replica count.
kubectl -n longhorn-system get volumes.longhorn.io "$PV" \
  -o jsonpath='{.status.state} {.status.robustness} {.spec.frontend} {.spec.numberOfReplicas}{"\n"}'

# Headroom per node, in GB: size, available, scheduled
kubectl -n longhorn-system get nodes.longhorn.io -o json | jq -r '
  .items[] | .metadata.name as $n | .status.diskStatus[]
  | [$n, .storageMaximum/1e9, .storageAvailable/1e9, .storageScheduled/1e9] | map(tostring) | join("  ")'
```

Every replica grows, so the increase is charged once on each node that holds
one. On those nodes, `scheduled` plus the increase must stay below the disk size
(over-provisioning is 100%), and `available` must stay above 25% of it.

If the volume is `degraded`, let it finish rebuilding first. If it is stuck, see
[longhorn-stale-engine.md](longhorn-stale-engine.md).

## 3. Change the size in Git

Argo CD self-heals, so the size has to change in the aspect. Don't use the
Longhorn UI: the size in Git would then be wrong.

For `syncthing-hub`, in
`modules/den/aspects/kubernetes/services/network/syncthing-hub.nix`:

```nix
resources.requests.storage = "50Gi";
```

Render, and check that the PVC's size is the only change:

```sh
nix develop --command nixidy-sync --skip-secrets
git diff --stat
git diff generated/
```

Commit both files and push to `main`. Argo CD applies it.

### Not a plain PVC?

- **CloudNativePG (`*-pg`)**: change the cluster's `storage.size` and let the
  operator resize its PVCs. Don't edit those PVCs yourself. All our clusters
  have `resizeInUseVolumes: true`.
- **StatefulSet with `volumeClaimTemplates`** (`loki`, `mission-control`,
  `llama-cpp-gpt-oss`): the template is immutable, so this Git change alone
  makes the sync fail. The usual way is to resize the existing PVC, then delete
  the StatefulSet with `--cascade=orphan` so Argo CD recreates it around the
  running pod. We haven't done this here, so plan it separately.

## 4. Verify

All three layers must show the new size: the claim, the Longhorn volume and the
filesystem.

```sh
kubectl -n "$NS" get pvc "$PVC" -o jsonpath='{.spec.resources.requests.storage} {.status.capacity.storage}{"\n"}'
kubectl -n "$NS" get pvc "$PVC" -o jsonpath='{.status.conditions}{"\n"}'   # empty when finished
kubectl -n longhorn-system get volumes.longhorn.io "$PV" -o jsonpath='{.spec.size} {.status.robustness}{"\n"}'
kubectl -n "$NS" get pods                                                  # same pod, no new restart
```

For the filesystem, query Prometheus. It can lag by a minute or two:

```promql
kubelet_volume_stats_capacity_bytes{persistentvolumeclaim="syncthing-hub"}
```

The alert then clears by itself.

## If it doesn't finish

Start with the events; `kubectl -n "$NS" describe pvc "$PVC"` shows them.

- **The claim still has the old capacity, and Longhorn reports an error:**
  usually not enough schedulable space. Recheck step 2.
- **Condition `FileSystemResizePending`:** the block device has grown and the
  filesystem hasn't. The kubelet does this part while the volume is mounted, so
  check that the pod is running. If it stays pending, restart the pod.
- **Argo CD reports `field can not be less than status.capacity`:** Git asks for
  less than the volume has. Put the larger size back. Reverting the commit after
  a resize causes exactly this.

Restoring a snapshot taken before the resize brings back the smaller filesystem
inside the larger device. It then has to be grown by hand, as described under
"Handling Volume Revert" in
[Longhorn's expansion docs](https://longhorn.io/docs/1.13.0/nodes-and-volumes/volumes/expansion/).

## Sizing note: syncthing-hub

Measured 2027-01-02, with the 20Gi volume 93% full:

| What                                                     | Size    |
| -------------------------------------------------------- | ------- |
| Live files (nearly all Claude session logs)              | 8.0 GB  |
| `.stversions`: copies of files since replaced or deleted | 11.0 GB |

The copies are kept for 30 days, set by `cleanoutDays` in
`modules/den/aspects/core/network/syncthing/hub.nix`. A 14-day limit would have
freed 4.7 GB that day, and a 7-day limit 8.3 GB. That buys time, but 4.8 GB of
the live files had been written in the previous two weeks, so the live set needs
room too. 50Gi leaves both of them space to more than double.
