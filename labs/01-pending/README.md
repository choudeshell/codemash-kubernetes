# Lab 01: Pending Forever

> **Signature:** `STATUS: Pending`, no node assigned, a `FailedScheduling` event from `default-scheduler`.

## The story

A new report job ships on Friday afternoon and its pod sits at `Pending`. There are no logs to look at, because the container never started. Someone suggests deleting the pod, and someone else suggests restarting the node.

Neither of those will help. The scheduler has already recorded exactly why it can't place the pod, so the first step is to go and read that.

## Break it (part A: resources)

```bash
kubectl apply -f labs/01-pending/broken-a-resources.yaml
kubectl get pods -l app=report-generator
```

## Investigate

Try these in order. Write down what each one tells you, and what it doesn't.

```bash
kubectl logs deploy/report-generator           # what do you get? why?
kubectl describe pod -l app=report-generator   # scroll to Events at the bottom
kubectl get events --sort-by=.lastTimestamp
kubectl describe node k3d-hardparts-agent-0     # scroll to "Allocated resources"
```

<details>
<summary>What you should find</summary>

```
Warning  FailedScheduling  default-scheduler  0/3 nodes are available:
  1 Insufficient cpu, 1 Insufficient memory,
  1 node(s) had untolerated taint {dedicated: batch},
  1 node(s) had untolerated taint {node-role.kubernetes.io/control-plane: }.
  preemption: 0/3 nodes are available: 3 Preemption is not helpful for scheduling.
```

The message works like a tally, with a reason for every node in the cluster. The control plane is tainted, the batch node is tainted, and the one general node doesn't have 16 CPUs.

`kubectl logs` returns nothing at all, not even an error, because there is no container yet. When a pod is `Pending`, you have a scheduling problem, and the **events** will tell you more than the logs.
</details>

## Break it (part B: taints)

```bash
kubectl apply -f labs/01-pending/broken-b-taint.yaml
kubectl describe pod -l app=batch-worker | tail -5
kubectl describe node k3d-hardparts-agent-1     # look for the Taints: line
```

<details>
<summary>What you should find</summary>

```
0/3 nodes are available: 1 node(s) didn't match Pod's node affinity/selector,
  1 node(s) had untolerated taint {dedicated: batch},
  1 node(s) had untolerated taint {node-role.kubernetes.io/control-plane: }.
```

The scheduler is reporting `untolerated taint {dedicated: batch}` for the one node that matches the `nodeSelector`. The other two nodes are ruled out by the selector (`didn't match Pod's node affinity/selector`) or by their own taint.

A `nodeSelector` controls which nodes the pod asks for. A toleration lets a tainted node accept it. To run on a dedicated node, the pod needs both.
</details>

## Fix it

```bash
kubectl apply -f labs/01-pending/fixed.yaml
kubectl get pods -o wide -l 'app in (report-generator,batch-worker)'
```

`batch-worker` should now be running on `k3d-hardparts-agent-1`.

## Takeaways

- `Pending` with no node means the scheduler couldn't place the pod. The reason is in the `FailedScheduling` events.
- That message covers every node, so go through it one node at a time.
- The scheduler works from requests, not actual usage. A pod that requests 16 cores needs a node with 16 *unreserved* cores, even if the node is idle.
- Other reasons you may see in this event: `didn't match pod anti-affinity`, `volume node affinity conflict`, `Too many pods`, PVC `unbound`.

## Clean up

```bash
kubectl delete -f labs/01-pending/fixed.yaml
```
