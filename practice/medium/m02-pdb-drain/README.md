# M 02: The Drain That Never Finishes

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** PodDisruptionBudget, voluntary disruptions, `kubectl drain`, cordon/uncordon

> **Signature:** `kubectl drain` loops forever on `error when evicting pods/"..." (will retry after 5s): Cannot evict pod as it would violate the pod's disruption budget.` The node sits at `Ready,SchedulingDisabled`. `kubectl get pdb` shows `ALLOWED DISRUPTIONS 0`, even though every pod is healthy.

## The story

Saturday, 2am: the maintenance window for node OS patching. The runbook says "drain, patch, reboot, uncordon," and the drain has been printing the same two lines for 40 minutes. The on-call engineer is about to add `--disable-eviction` to force it through.

Months ago, after a bad outage, someone gave the meter-ingest gateway a PodDisruptionBudget with `minAvailable: 2`. It has 2 replicas. The budget is technically satisfied: 2 of 2 are up. It's also a promise that Kubernetes will never voluntarily take **any** of them down.

## WARNING: read this before you start

This exercise cordons **`k3d-hardparts-agent-0`**, the only node that runs ordinary workloads. While it's cordoned, **no new pod anywhere in your cluster can schedule there.** We drain only this exercise's pods (`--pod-selector=exercise=m02`), and a timeout stops the drain, but **a drain that times out leaves the node cordoned.**

**After every drain in this exercise, run:**

```bash
kubectl uncordon k3d-hardparts-agent-0
```

## Break it

```bash
kubectl apply -f practice/medium/m02-pdb-drain/broken.yaml
kubectl -n practice-m02 rollout status deploy/meter-ingest
kubectl -n practice-m02 get pods -o wide              # both on agent-0
```

Now try the maintenance drain (it gives up after 45 seconds):

```bash
kubectl drain k3d-hardparts-agent-0 --pod-selector=exercise=m02 --ignore-daemonsets --delete-emptydir-data --timeout=45s
kubectl get nodes                                  # look at agent-0's STATUS
kubectl uncordon k3d-hardparts-agent-0             # WARNING: DO NOT SKIP
```

## Investigate

```bash
kubectl -n practice-m02 get pdb
kubectl -n practice-m02 describe pdb meter-ingest
kubectl -n practice-m02 get deploy meter-ingest        # replicas vs minAvailable
kubectl get pdb -A                                  # in real life: find every PDB with 0 allowed disruptions
```

<details>
<summary>What you should find</summary>

The drain:

```
node/k3d-hardparts-agent-0 cordoned
evicting pod practice-m02/meter-ingest-5c79c5dc9b-vn56f
evicting pod practice-m02/meter-ingest-5c79c5dc9b-jpj5s
error when evicting pods/"meter-ingest-5c79c5dc9b-vn56f" -n "practice-m02" (will retry after 5s): Cannot evict pod as it would violate the pod's disruption budget.
error when evicting pods/"meter-ingest-5c79c5dc9b-jpj5s" -n "practice-m02" (will retry after 5s): Cannot evict pod as it would violate the pod's disruption budget.
... (repeats every 5s) ...
There are pending nodes to be drained:
 k3d-hardparts-agent-0
error when evicting pods/"meter-ingest-5c79c5dc9b-jpj5s" -n "practice-m02": global timeout reached: 45s
```

Without `--timeout`, that loop runs **forever**. And the node stays cordoned after the timeout:

```
NAME                     STATUS                     ROLES           AGE   VERSION
k3d-hardparts-agent-0    Ready,SchedulingDisabled   <none>          65m   v1.34.1+k3s1
```

The budget:

```
NAME           MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
meter-ingest   2               N/A               0                     68s
```

```
Min available:  2
Status:
    Allowed disruptions:  0
    Current:              2
    Desired:              2
    Total:                2
```

`drain` doesn't delete pods. It asks the **Eviction API**, and the Eviction API checks every PDB that selects the pod. `Allowed disruptions = current healthy - minAvailable = 2 - 2 = 0`. Every eviction is refused, politely, every 5 seconds, forever.

The two objects are each fine on their own. A Deployment with 2 replicas is fine. A PDB with `minAvailable: 2` is fine for a Deployment with 3. Together they make the node impossible to drain.
</details>

## Fix it

```bash
kubectl apply -f practice/medium/m02-pdb-drain/fixed.yaml
kubectl -n practice-m02 get pdb                        # ALLOWED DISRUPTIONS: 1
kubectl drain k3d-hardparts-agent-0 --pod-selector=exercise=m02 --ignore-daemonsets --delete-emptydir-data --timeout=90s
kubectl uncordon k3d-hardparts-agent-0             # WARNING: DO NOT SKIP
kubectl get nodes                                   # agent-0: Ready (no SchedulingDisabled)
kubectl -n practice-m02 get pods -o wide              # where did they go?
```

<details>
<summary>What you should see</summary>

```
NAME           MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
meter-ingest   N/A             1                 1                     75s
```

```
node/k3d-hardparts-agent-0 cordoned
evicting pod practice-m02/meter-ingest-5c79c5dc9b-vn56f
evicting pod practice-m02/meter-ingest-5c79c5dc9b-jpj5s
error when evicting pods/"meter-ingest-5c79c5dc9b-jpj5s" -n "practice-m02" (will retry after 5s): Cannot evict pod as it would violate the pod's disruption budget.
pod/meter-ingest-5c79c5dc9b-vn56f evicted
evicting pod practice-m02/meter-ingest-5c79c5dc9b-jpj5s
pod/meter-ingest-5c79c5dc9b-jpj5s evicted
node/k3d-hardparts-agent-0 drained
```

One refusal is still there, and that's the PDB **working**. It let one pod go, refused the second until the replacement was Ready on another node, then let the second go.

```
NAME                            READY   STATUS    RESTARTS   AGE   IP          NODE
meter-ingest-5c79c5dc9b-g6vtb   1/1     Running   0          9s    10.42.1.3   k3d-hardparts-agent-1
meter-ingest-5c79c5dc9b-h8552   1/1     Running   0          4s    10.42.1.4   k3d-hardparts-agent-1
```

The replacements landed on agent-1, because the Deployment tolerates the `dedicated=batch` taint for exactly this reason. They **stay** there after you uncordon agent-0. Kubernetes doesn't rebalance running pods.
</details>

> **No room, no drain.** If the replacement pods had nowhere to schedule (no toleration, no spare capacity), even `maxUnavailable: 1` would stall after the first eviction: the evicted pod's replacement sits Pending, so the budget stays used up. A PDB only works if the cluster has somewhere to put the pods.

## Takeaways

- `minAvailable` equal to replicas (or `maxUnavailable: 0`) = **zero allowed disruptions**. Node drains, cluster upgrades, and autoscaler scale-downs all block on it.
- Prefer `maxUnavailable: 1` (or a percentage). It stays correct when replicas change. `minAvailable: 2` silently becomes "never" the day someone scales to 2.
- PDBs only govern **voluntary** evictions (drain, the Eviction API). They don't protect against node crashes, OOM kills, or `kubectl delete pod`.
- **A timed-out drain leaves the node cordoned.** Always check `kubectl get nodes` for `SchedulingDisabled` after maintenance, and `uncordon`.
- `kubectl get pdb -A` with `ALLOWED DISRUPTIONS 0` is a pre-maintenance checklist item. Find them **before** the 2am window.

## Clean up

```bash
kubectl uncordon k3d-hardparts-agent-0             # harmless if it's already uncordoned
kubectl delete namespace practice-m02
```
