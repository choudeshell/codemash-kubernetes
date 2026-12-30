# M 02: The Drain That Never Finishes

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** PodDisruptionBudget, voluntary disruptions, `kubectl drain`, cordon/uncordon

> **Signature:** `kubectl drain` loops forever on `error when evicting pods/"..." (will retry after 5s): Cannot evict pod as it would violate the pod's disruption budget.` The node sits at `Ready,SchedulingDisabled`. `kubectl get pdb` shows `ALLOWED DISRUPTIONS 0`, even though every pod is healthy.

## The story

It's 2am on Saturday, in the maintenance window for node OS patching. The runbook says "drain, patch, reboot, uncordon," and the drain has been printing the same two lines for 40 minutes. The on-call engineer is about to add `--disable-eviction` to force it through.

Months ago, after a bad outage, someone gave the meter-ingest gateway a PodDisruptionBudget with `minAvailable: 2`. The gateway has 2 replicas and both are up, so the budget is satisfied. But it also means Kubernetes can never voluntarily take either of them down.

## WARNING: read this before you start

This exercise cordons `k3d-hardparts-agent-0`, the only node that runs ordinary workloads. While it's cordoned, **no new pod anywhere in your cluster can schedule there.** We only drain this exercise's pods (`--pod-selector=exercise=m02`), and a timeout stops the drain, but a drain that times out still leaves the node cordoned.

**So after every drain in this exercise, run:**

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

Without `--timeout`, that loop would run forever. The node also stays cordoned after the timeout:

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

`drain` doesn't delete pods directly. It goes through the Eviction API, which checks every PDB that selects the pod. Here `Allowed disruptions = current healthy - minAvailable = 2 - 2 = 0`, so every eviction is refused and `drain` tries again 5 seconds later, indefinitely.

Neither object is wrong on its own. A Deployment with 2 replicas is fine, and `minAvailable: 2` is a fine PDB for a Deployment with 3. Put these two together, though, and the node can't be drained.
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

There's still one refusal, and that's the PDB doing its job. It let one pod go, refused the second until the replacement was Ready on another node, then let the second go.

```
NAME                            READY   STATUS    RESTARTS   AGE   IP          NODE
meter-ingest-5c79c5dc9b-g6vtb   1/1     Running   0          9s    10.42.1.3   k3d-hardparts-agent-1
meter-ingest-5c79c5dc9b-h8552   1/1     Running   0          4s    10.42.1.4   k3d-hardparts-agent-1
```

The replacements landed on agent-1, because the Deployment tolerates the `dedicated=batch` taint for exactly this reason. They'll stay there after you uncordon agent-0, since Kubernetes doesn't rebalance running pods.
</details>

> **The replacements need somewhere to go.** If they had nowhere to schedule (no toleration, no spare capacity), even `maxUnavailable: 1` would stall after the first eviction. The evicted pod's replacement would sit Pending, so the budget would stay used up.

## Takeaways

- Setting `minAvailable` equal to replicas (or `maxUnavailable: 0`) gives you zero allowed disruptions. Node drains, cluster upgrades, and autoscaler scale-downs will all block on it.
- Prefer `maxUnavailable: 1` (or a percentage), because it stays correct when the replica count changes. `minAvailable: 2` silently turns into "never" the day someone scales to 2.
- PDBs only govern voluntary evictions (drain, the Eviction API). They don't protect against node crashes, OOM kills, or `kubectl delete pod`.
- A timed-out drain leaves the node cordoned. After maintenance, check `kubectl get nodes` for `SchedulingDisabled`, and `uncordon` anything that's left.
- Before a maintenance window, run `kubectl get pdb -A` and look for `ALLOWED DISRUPTIONS 0`, so you don't find out at 2am.

## Clean up

```bash
kubectl uncordon k3d-hardparts-agent-0             # harmless if it's already uncordoned
kubectl delete namespace practice-m02
```
