"""Heal workloads stuck on a Longhorn volume whose engine is bound to the wrong node.

After a node or network blip, Longhorn can leave a volume's engine running in the
OLD node's instance manager while the replacement pod is scheduled on another node:
the volume stays `attaching`, longhorn-manager loops on "instance <vol>-e-0 NodeID
<new> is not the same as the instance manager <im> NodeID <old>", and the pod waits
in Init forever. Scaling the owning workload to 0 lets the volume detach cleanly (the
stale engine goes with it); scaling back up attaches it on the scheduled node
(docs/runbooks/longhorn-stale-engine.md; xmsg-gateway, 2026-12-16).

Only workloads labelled OPT_IN=true are touched. The replica count is recorded in an
annotation before scaling to 0, so a run that dies midway is finished by the next one.

    python3 stale-engine-heal.py --self-test
"""

import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.request
from datetime import UTC, datetime

OPT_IN = "longhorn.json64.dev/stale-engine-heal"
SAVED = "longhorn.json64.dev/stale-engine-heal-replicas"
LH = "/apis/longhorn.io/v1beta2/namespaces/longhorn-system"
STUCK_SECONDS = int(os.environ.get("STUCK_SECONDS", "600"))
DETACH_TIMEOUT = int(os.environ.get("DETACH_TIMEOUT", "300"))
RETRYABLE = {429, 500, 502, 503, 504}
ATTEMPTS = 6


def age(ts, now):
    t = datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=UTC)
    return (now - t).total_seconds()


def stale_volumes(engines, ims, volumes):
    """Volume names whose engine's instance manager is on another node than the
    engine itself, while the volume is stuck attaching and the engine is not running."""
    im_node = {i["metadata"]["name"]: i["spec"].get("nodeID") for i in ims}
    vol_state = {
        v["metadata"]["name"]: v.get("status", {}).get("state") for v in volumes
    }
    out = set()
    for e in engines:
        node = e["spec"].get("nodeID")
        im = e.get("status", {}).get("instanceManagerName")
        vol = e["spec"].get("volumeName")
        if not (node and im and vol) or im not in im_node:
            continue
        if im_node[im] == node:
            continue
        if vol_state.get(vol) != "attaching":
            continue
        if e.get("status", {}).get("currentState") == "running":
            continue
        out.add(vol)
    return sorted(out)


def stuck_pods(pods, claim, now):
    """Pods mounting `claim` that are not Ready and older than STUCK_SECONDS."""
    out = []
    for p in pods:
        claims = [
            v.get("persistentVolumeClaim", {}).get("claimName")
            for v in p["spec"].get("volumes", [])
        ]
        if claim not in claims:
            continue
        ready = any(
            c["type"] == "Ready" and c["status"] == "True"
            for c in p.get("status", {}).get("conditions", [])
        )
        if not ready and age(p["metadata"]["creationTimestamp"], now) > STUCK_SECONDS:
            out.append(p)
    return out


def self_test():
    now = datetime(2026, 12, 17, 0, 30, tzinfo=UTC)
    ims = [
        {"metadata": {"name": "im-a1"}, "spec": {"nodeID": "axon-01"}},
        {"metadata": {"name": "im-a2"}, "spec": {"nodeID": "axon-02"}},
    ]

    def eng(vol, node, im, state="stopped"):
        return {
            "spec": {"nodeID": node, "volumeName": vol},
            "status": {"instanceManagerName": im, "currentState": state},
        }

    def vol(name, state):
        return {"metadata": {"name": name}, "status": {"state": state}}

    engines = [
        eng("stale", "axon-02", "im-a1"),  # the 2026-12-16 case
        eng("healthy", "axon-02", "im-a2", "running"),
        eng("moving", "axon-02", "im-a1"),  # mismatch, but already attached: leave it
        eng("running", "axon-02", "im-a1", "running"),
        eng("unknown-im", "axon-02", "im-gone"),
    ]
    volumes = [
        vol("stale", "attaching"),
        vol("healthy", "attached"),
        vol("moving", "attached"),
        vol("running", "attaching"),
        vol("unknown-im", "attaching"),
    ]
    assert stale_volumes(engines, ims, volumes) == ["stale"], stale_volumes(
        engines, ims, volumes
    )

    def pod(name, claim, created, ready):
        return {
            "metadata": {"name": name, "creationTimestamp": created},
            "spec": {"volumes": [{"persistentVolumeClaim": {"claimName": claim}}]},
            "status": {
                "conditions": [
                    {"type": "Ready", "status": "True" if ready else "False"}
                ]
            },
        }

    pods = [
        pod("old-stuck", "data", "2026-12-17T00:00:00Z", False),
        pod("young-stuck", "data", "2026-12-17T00:25:00Z", False),
        pod("old-ready", "data", "2026-12-17T00:00:00Z", True),
        pod("other-claim", "logs", "2026-12-17T00:00:00Z", False),
    ]
    got = [p["metadata"]["name"] for p in stuck_pods(pods, "data", now)]
    assert got == ["old-stuck"], got
    print("ok")


class Api:
    SA = "/var/run/secrets/kubernetes.io/serviceaccount"

    def __init__(self):
        host = os.environ["KUBERNETES_SERVICE_HOST"]
        port = os.environ["KUBERNETES_SERVICE_PORT"]
        self.base = f"https://{host}:{port}"
        with open(f"{self.SA}/token") as f:
            self.token = f.read().strip()
        self.ctx = ssl.create_default_context(cafile=f"{self.SA}/ca.crt")

    def call(self, method, path, body=None, ctype="application/json"):
        data = json.dumps(body).encode() if body is not None else None
        headers = {"Authorization": f"Bearer {self.token}"}
        if data is not None:
            headers["Content-Type"] = ctype
        for attempt in range(1, ATTEMPTS + 1):
            req = urllib.request.Request(
                self.base + path, data=data, method=method, headers=headers
            )
            try:
                with urllib.request.urlopen(req, context=self.ctx) as resp:
                    return json.load(resp)
            except urllib.error.HTTPError as e:
                if e.code not in RETRYABLE or attempt == ATTEMPTS:
                    raise
                time.sleep(min(2**attempt, 60))

    def items(self, path):
        return self.call("GET", path)["items"]


def owner(api, pod):
    """The pod's Deployment or StatefulSet as (kind, namespace, name), else None."""
    ns = pod["metadata"]["namespace"]
    for ref in pod["metadata"].get("ownerReferences", []):
        if ref["kind"] == "StatefulSet":
            return ("statefulsets", ns, ref["name"])
        if ref["kind"] == "ReplicaSet":
            rs = api.call(
                "GET", f"/apis/apps/v1/namespaces/{ns}/replicasets/{ref['name']}"
            )
            for r in rs["metadata"].get("ownerReferences", []):
                if r["kind"] == "Deployment":
                    return ("deployments", ns, r["name"])
    return None


def scale(api, kind, ns, name, replicas, saved):
    """Set replicas and the saved-count annotation (None removes it) in one patch."""
    patch = {
        "metadata": {"annotations": {SAVED: saved}},
        "spec": {"replicas": replicas},
    }
    api.call(
        "PATCH",
        f"/apis/apps/v1/namespaces/{ns}/{kind}/{name}",
        patch,
        ctype="application/merge-patch+json",
    )


def finish_restores(api):
    """Restore any opted-in workload a previous run left scaled to 0."""
    for kind in ("deployments", "statefulsets"):
        for w in api.items(f"/apis/apps/v1/{kind}?labelSelector={OPT_IN}%3Dtrue"):
            saved = w["metadata"].get("annotations", {}).get(SAVED)
            if saved is not None:
                ns, name = w["metadata"]["namespace"], w["metadata"]["name"]
                print(
                    f"restoring {kind}/{ns}/{name} to {saved} (left by an earlier run)"
                )
                scale(api, kind, ns, name, int(saved), None)


def heal(api, volume):
    v = api.call("GET", f"{LH}/volumes/{volume}")
    ks = v.get("status", {}).get("kubernetesStatus", {})
    ns, claim = ks.get("namespace"), ks.get("pvcName")
    if not (ns and claim):
        print(f"{volume}: no bound PVC; left alone")
        return
    now = datetime.now(UTC)
    pods = stuck_pods(api.items(f"/api/v1/namespaces/{ns}/pods"), claim, now)
    if not pods:
        print(f"{volume}: {ns}/{claim} has no pod stuck over {STUCK_SECONDS}s; waiting")
        return
    pods[0]["metadata"].setdefault("namespace", ns)
    target = owner(api, pods[0])
    if target is None:
        print(
            f"{volume}: pod {pods[0]['metadata']['name']} has no Deployment/StatefulSet owner; left alone"
        )
        return
    kind, ns, name = target
    w = api.call("GET", f"/apis/apps/v1/namespaces/{ns}/{kind}/{name}")
    if w["metadata"].get("labels", {}).get(OPT_IN) != "true":
        print(
            f"{volume}: {kind}/{ns}/{name} is not opted in ({OPT_IN}=true); left alone"
        )
        return
    replicas = w["spec"].get("replicas", 1)
    print(
        f"{volume}: healing {kind}/{ns}/{name}: scale 0, wait for detach, scale {replicas}"
    )
    scale(api, kind, ns, name, 0, str(replicas))
    deadline = time.monotonic() + DETACH_TIMEOUT
    while time.monotonic() < deadline:
        state = api.call("GET", f"{LH}/volumes/{volume}").get("status", {}).get("state")
        if state == "detached":
            break
        time.sleep(10)
    else:
        print(
            f"{volume}: not detached after {DETACH_TIMEOUT}s; restoring anyway",
            file=sys.stderr,
        )
    scale(api, kind, ns, name, replicas, None)
    print(f"{volume}: {kind}/{ns}/{name} scaled back to {replicas}")


def main():
    api = Api()
    finish_restores(api)
    stale = stale_volumes(
        api.items(f"{LH}/engines"),
        api.items(f"{LH}/instancemanagers"),
        api.items(f"{LH}/volumes"),
    )
    if not stale:
        print("no stale engine bindings")
    for volume in stale:
        heal(api, volume)


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        self_test()
    else:
        main()
