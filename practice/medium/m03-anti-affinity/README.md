# M 03: High Availability, Zero Availability

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** pod anti-affinity (required vs preferred), topologySpreadConstraints, scheduler symmetry

> **Signature:** one replica `Running`, the rest `Pending` forever with `FailedScheduling: ... didn't match pod anti-affinity rules`. Then, when you fix the Deployment, the **new** pods are `Pending` too, now with `didn't satisfy existing pods anti-affinity rules`.

## The story

The meter-gateway receives readings from 40,000 smart meters. After a node failure took out all three replicas at once, someone added an anti-affinity rule: "never put two gateways on the same node." It worked great in production, which has six nodes.

Then the same chart went to the new staging cluster, which has one node that accepts ordinary workloads. The deploy "succeeded," and `kubectl get deploy` shows `1/3` and has shown it all afternoon.

## Break it

```bash
kubectl apply -f practice/medium/m03-anti-affinity/broken.yaml
kubectl -n practice-m03 get pods -o wide        # one Running, two Pending
```

## Investigate

```bash
kubectl -n practice-m03 get deploy meter-gateway
kubectl -n practice-m03 describe pod <a-pending-pod>              # read the FailedScheduling event word by word
kubectl get nodes -L tier                                       # how many nodes are there, really?
kubectl describe node k3d-hardparts-agent-1                     # Taints:
kubectl -n practice-m03 get pod <a-pending-pod> -o jsonpath='{.spec.affinity}'
```

<details>
<summary>What you should find</summary>

```
NAME            READY   UP-TO-DATE   AVAILABLE   AGE
meter-gateway   1/3     3            1           30s
```

```
Warning  FailedScheduling  default-scheduler  0/3 nodes are available:
  1 node(s) didn't match pod anti-affinity rules,
  1 node(s) had untolerated taint {dedicated: batch},
  1 node(s) had untolerated taint {node-role.kubernetes.io/control-plane: }.
  ... preemption: 0/3 nodes are available: 1 No preemption victims found for incoming pod,
  2 Preemption is not helpful for scheduling.
```

Read it as a per-node checklist. All 3 nodes are accounted for:

| Node | Why not |
|---|---|
| agent-0 (general) | already has a meter-gateway, and the rule says one per node |
| agent-1 (batch) | tainted, and the pod has no toleration |
| server-0 | control plane, tainted |

```
{"podAntiAffinity":{"requiredDuringSchedulingIgnoredDuringExecution":[{"labelSelector":{"matchLabels":{"app":"meter-gateway"}},"topologyKey":"kubernetes.io/hostname"}]}}
```

`required...` is a hard constraint. With `topologyKey: kubernetes.io/hostname`, each node is its own domain, so **you can never run more replicas than you have eligible nodes.** The scheduler would rather leave the pod Pending than break the rule.

> **Medium-level detail:** this message names a combination of causes. Removing the taint alone wouldn't fix it either: you'd get 2 of 3.
</details>

## Fix it

The obvious move is `kubectl apply -f fixed.yaml`. Try it, and watch what happens:

```bash
kubectl apply -f practice/medium/m03-anti-affinity/fixed.yaml
kubectl -n practice-m03 get pods -o wide
kubectl -n practice-m03 describe pod <the-new-pending-pod>
```

<details>
<summary>What you should find</summary>

The new pod (no anti-affinity at all!) is **also** Pending:

```
Warning  FailedScheduling  default-scheduler  0/3 nodes are available:
  1 node(s) didn't satisfy existing pods anti-affinity rules, ...
```

Note the wording: **existing pods'** rules. Anti-affinity is **symmetric**. The old Running pod still says "nothing labeled `app=meter-gateway` may share my node," and the new pod has that label. The rolling update can't remove the old pod until a new one is Ready, and the new one can't schedule while the old one exists. Deadlock.

You'll see the same thing if you delete the Deployment and re-apply right away: the old pod is still `Terminating` when the new pods are scheduled. The scheduler may then wait up to 5 minutes before it retries them.
</details>

Break the deadlock by removing the old pods first, then apply the fix:

```bash
kubectl -n practice-m03 scale deploy meter-gateway --replicas=0
kubectl -n practice-m03 wait --for=delete pod -l app=meter-gateway --timeout=60s
kubectl apply -f practice/medium/m03-anti-affinity/fixed.yaml
kubectl -n practice-m03 rollout status deploy/meter-gateway
kubectl -n practice-m03 get pods -o wide          # 3/3 on agent-0: spread when possible, never blocked
```

`fixed.yaml` uses `topologySpreadConstraints` with `whenUnsatisfiable: ScheduleAnyway`. On a six-node cluster the pods still spread out. On a one-node cluster they all run.

## Takeaways

- `requiredDuringScheduling` anti-affinity on `hostname` = **replicas ≤ eligible nodes**, or the extras stay Pending. "Eligible" means after taints, nodeSelectors, and capacity.
- Prefer `topologySpreadConstraints` (with `ScheduleAnyway`) or `preferredDuringScheduling` anti-affinity for HA spreading. Reserve "required" for real hard constraints.
- Anti-affinity is symmetric: **existing** pods' rules can block **new** pods. Look for `didn't satisfy existing pods anti-affinity rules`.
- Read `FailedScheduling` as a per-node tally. The counts add up to the node count, and each reason is a separate thing to fix.
- A manifest that works in prod can fail in staging because the **cluster** is different, not the YAML.

## Clean up

```bash
kubectl delete namespace practice-m03
```
