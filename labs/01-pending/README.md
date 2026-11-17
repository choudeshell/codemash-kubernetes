# Lab 01: Pending Forever

> **Signature:** `STATUS: Pending`, no node assigned, a `FailedScheduling` event from `default-scheduler`.

## The story

A new report job ships Friday afternoon. The pod sits at `Pending`. Nothing in the logs, because there are no logs. The container never started. Someone suggests deleting the pod. Someone else suggests restarting the node.

Neither of those helps. The scheduler already told you exactly why. You just have to read it.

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

Read it as a tally: **every node is accounted for, and each one has a reason.** The control plane is tainted, the batch node is tainted, and the one general node doesn't have 16 CPUs.

`kubectl logs` returns **nothing at all**, not even an error, because there is no container yet. **Pending means it's a scheduling problem. Look at events, not logs.**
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

`untolerated taint {dedicated: batch}` on the one node that matches the `nodeSelector`. The other two nodes `didn't match Pod's node affinity/selector`.

A `nodeSelector` lets the pod **pick** a node. A toleration lets the pod **be accepted** by a tainted node. Dedicated nodes need both.
</details>

## Fix it

```bash
kubectl apply -f labs/01-pending/fixed.yaml
kubectl get pods -o wide -l 'app in (report-generator,batch-worker)'
```

`batch-worker` should now be running on `k3d-hardparts-agent-1`.

## Takeaways

- `Pending` with no node means **the scheduler said no**. The reason is in `FailedScheduling` events.
- The message accounts for every node. Read it one node at a time.
- Requests are what the scheduler uses, not actual usage. A pod that requests 16 cores needs 16 free cores *on paper*.
- Other reasons you will see in this event: `didn't match pod anti-affinity`, `volume node affinity conflict`, `Too many pods`, PVC `unbound`.

## Clean up

```bash
kubectl delete -f labs/01-pending/fixed.yaml
```
