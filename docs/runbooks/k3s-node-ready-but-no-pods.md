# k3s node: Ready, but no pod can start on it

A node can report `Ready` while nothing scheduled on it can start: the host, the
kubelet and k3s are up, but the node's pod networking (Cilium) or storage
(Longhorn's per-node pods) is not. Kubernetes treats a Ready node as healthy, so
it neither reschedules the node's pods nor releases the volumes attached to it,
and the outage spreads to every workload with a pod or a volume there.

This happened on axon-01 on 2026-12-24 (07:59Z to the kernel fix): after a
reboot into kernel 7.4, Cilium could not load its datapath, and Garage (every
static site and S3), seven CNPG instances, Prometheus and the node's stateless
pods went down with it.

## Symptoms

- `kubectl get node` shows the node `Ready`, but most of its pods are
  `ContainerCreating`, `Init:0/N`, `Unknown` or `Error`.
- Pod events on that node:
  `FailedCreatePodSandBox … plugin type="cilium-cni" failed (add): unable to create endpoint … 429 putEndpointIdTooManyRequests`.
  The 429 is a symptom: the agent's datapath is not up, so endpoint creation
  backs up.
- The node's own Longhorn pods (`longhorn-manager-*`, `longhorn-csi-plugin-*`)
  are `ContainerCreating`, and volumes whose only replica lives there are
  `faulted`.
- Pods rescheduled to other nodes wait on
  `FailedAttachVolume … Volume is already exclusively attached to one node, waiting on detach`.

## Diagnose: why the node's pods can't start

```sh
node=axon-01
pod=$(kubectl -n kube-system get pods -l k8s-app=cilium --field-selector spec.nodeName=$node -o name)
kubectl -n kube-system logs $pod --since=5m | grep -E 'level=(error|warn)' | tail
```

- `Failed to initialize datapath … failed loading eBPF collection … load BTF for kmod <name>.extra: invalid module name`:
  the 2026-12-24 cause. Kernel 7.4's `CONFIG_DEBUG_INFO_BTF_INLINE` publishes
  `/sys/kernel/btf/<module>.extra`, which Cilium's vendored cilium/ebpf v0.22.0
  rejects. `services/k3s/k3s.nix` now builds the k3s nodes' kernel without that
  option; its assertion says when to drop it.
- Anything else in the agent's errors is a different datapath failure; fix that
  first, since nothing below brings the node's own pods back.

## Recover the rest of the cluster while the node is broken

Do this FIRST, as soon as the diagnosis above confirms the node is Ready but no
pod can start on it, before working on the cause. Nothing fails over on its own
meanwhile: Kubernetes' eviction and force-detach, and Longhorn's node-down
policy, all act only on NotReady nodes, and this node stays Ready (on 2026-12-24
its Cilium agent reported ready, so the CNI config was written and the kubelet
reported the network ready). The xmsg-gateway's replacement pod waited 37
minutes (07:56Z to 08:33Z) on a volume still attached to the broken node; these
two steps released it within a minute.

Restarting the Cilium agent does not help when its datapath can't load. Move the
workloads off instead, then fix the node.

1. **Cordon the node**, so nothing new lands there:

   ```sh
   kubectl cordon $node
   ```

   Cordoning moves nothing by itself.

2. **Release its volumes and pods with the non-graceful-shutdown taint.** The
   kubelet can't unmount anything while the node's Longhorn CSI plugin can't
   start, so it keeps reporting every volume in use, and Kubernetes never
   force-detaches a volume from a Ready node. The taint tells Kubernetes the
   node's workloads are gone: it force-deletes the pods there and force-detaches
   their volumes at once.

   ```sh
   kubectl taint node $node node.kubernetes.io/out-of-service=nodeshutdown:NoExecute
   ```

   Use it only when no container on the node is running against those volumes
   (its pods never started after the reboot, or the node is really down). On
   2026-12-24 it released 32 VolumeAttachments in under a minute; pods not
   running fell from 46 to 21.

3. **Expect what stays down.** These are bound to the node by design or by data,
   and come back only with the node:
   - CNPG instances on the node: each cluster fails over to its instance on
     another node (verify with the query below); the node's instance waits.
   - Volumes whose only replica is on the node (`longhorn-single`).
   - Workloads pinned to the node's local storage on purpose (sabnzbd,
     qbittorrent, unpackerr).
   - One-replica-per-node workloads (blocky, default-gateway): the node's
     replica has nowhere else to go; the others serve.

   ```sh
   kubectl get clusters.postgresql.cnpg.io -A -o json | jq -r '.items[] |
     "\(.metadata.namespace)/\(.metadata.name) primary=\(.status.currentPrimary) ready=\(.status.readyInstances)/\(.spec.instances)"'
   ```

## Bring the node back

1. Remove the taint, leaving the node cordoned:

   ```sh
   kubectl taint node $node node.kubernetes.io/out-of-service=nodeshutdown:NoExecute-
   ```

2. Reboot into the fix (on 2026-12-24: the kernel built without
   `CONFIG_DEBUG_INFO_BTF_INLINE`). node-lifecycle uncordons the node when it
   boots; the node either recovers or it doesn't, and extra gating at this point
   changes neither.
3. Confirm the node's Cilium agent is healthy (no datapath errors) and its
   `longhorn-manager` and `longhorn-csi-plugin` pods are `Running`. If not,
   start again from the top of this runbook.
4. Salvage single-replica volumes that stayed `faulted` (Longhorn marks their
   replica failed when the node goes away, and auto-salvage can miss it). Their
   data is the stopped replica on the node:

   ```sh
   kubectl -n longhorn-system get replicas.longhorn.io -o json | jq -r '.items[] |
     select(.spec.nodeID=="'$node'" and .spec.failedAt != "") | .metadata.name' |
   while read -r r; do
     kubectl -n longhorn-system patch replicas.longhorn.io "$r" --type merge -p '{"spec":{"salvageRequested":true}}'
   done
   ```

   This goes through Longhorn's admission webhook, so it needs longhorn-manager
   running (step 3).

5. Read back: no pod stuck cluster-wide, every CNPG cluster `ready=2/2`, the
   static sites (gen-framework.com, gen-status.json64.dev, den.json64.dev)
   return 200.

## Known placement defects this exposed

- Garage's three storage nodes and their six `longhorn-single` volumes were all
  on axon-01, so Garage's own replication protected nothing against a node
  outage. Each `garage-storage-N` must sit on a different axon (fix tracked
  separately).
