# E07: Zero Pods, Zero Errors (Where You're Looking)

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** ResourceQuota, ReplicaSet events, `FailedCreate`, requests/limits, rollout strategy

> **Signature:** Deployment `READY 0/3` (or `2/3`) and **the missing pods don't exist at all**. Not Pending, not crashing: absent. `kubectl get pods` shows nothing (or too few). The answer is on the **ReplicaSet**: `FailedCreate … forbidden: failed quota: … must specify limits.memory` or `exceeded quota: …, requested: …, used: …, limited: …`.

## The story

The platform team rolled out per-team ResourceQuotas over the weekend. On Monday morning the invoice PDF renderer deploys "successfully" (`deployment.apps/invoice-render created`), and month-end invoices stop going out. There's no CrashLoopBackOff to chase and no Pending pod to describe, because there are no pods.

## Break it

```bash
kubectl apply -f practice/easy/e07-resourcequota/broken.yaml
kubectl get deploy,rs,pods -n practice-e07
```

## Investigate

```bash
kubectl get pods -n practice-e07                       # describe what, exactly?
kubectl describe deploy invoice-render -n practice-e07 # Conditions
kubectl describe rs -n practice-e07                    # the ReplicaSet creates pods, so ITS events matter
kubectl describe quota -n practice-e07                 # used vs hard
kubectl get events -n practice-e07 --field-selector reason=FailedCreate
```

<details>
<summary>What you should find</summary>

```
NAME                             READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/invoice-render   0/3     0            0           8s

NAME                                        DESIRED   CURRENT   READY   AGE
replicaset.apps/invoice-render-578b8bd7c9   3         0         0       8s
```

With `DESIRED 3, CURRENT 0`, the ReplicaSet wants pods and can't make any. `kubectl get pods` → `No resources found in practice-e07 namespace.`

The chain is Deployment → ReplicaSet → Pods, and the ReplicaSet is the one calling the API to create pods. So **when pod creation is rejected, the error lands on the ReplicaSet**. It can't land on a pod, since there isn't one, and it doesn't show up in the Deployment's events:

```
Events:
  Warning  FailedCreate  15s               replicaset-controller  Error creating: pods "invoice-render-578b8bd7c9-4nxqw" is forbidden: failed quota: team-billing-quota: must specify limits.memory for: render; requests.memory for: render
  …
  Warning  FailedCreate  4s (x3 over 12s)  replicaset-controller  (combined from similar events): Error creating: pods "invoice-render-578b8bd7c9-46q2v" is forbidden: failed quota: team-billing-quota: must specify limits.memory for: render; requests.memory for: render
```

The Deployment does hint at it, if you read its conditions (`kubectl get deploy invoice-render -n practice-e07 -o yaml`, under `status.conditions`):

```
Available=False MinimumReplicasUnavailable: Deployment does not have minimum availability.
ReplicaFailure=True FailedCreate: pods "invoice-render-578b8bd7c9-4nxqw" is forbidden: failed quota: team-billing-quota: must specify limits.memory for: render; requests.memory for: render
```

```
Name:            team-billing-quota
Namespace:       practice-e07
Resource         Used  Hard
--------         ----  ----
limits.memory    0     512Mi
pods             0     6
requests.memory  0     256Mi
```

A quota on `requests.X` or `limits.X` makes that field mandatory for every pod in the namespace. The quota can't count what a pod doesn't declare, so it rejects the pod. (A LimitRange with defaults is the usual companion that fills these in for you. See exercise M04.)
</details>

## Investigate: stage 2

"Fine, I'll add limits." Apply the developer's next attempt, which uses 256Mi per pod:

```bash
kubectl apply -f practice/easy/e07-resourcequota/too-big.yaml
kubectl get deploy,rs,pods -n practice-e07
kubectl describe quota -n practice-e07
kubectl get events -n practice-e07 --field-selector reason=FailedCreate
```

<details>
<summary>What you should find</summary>

```
NAME                             READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/invoice-render   2/3     2            2           35s

NAME                                        DESIRED   CURRENT   READY   AGE
replicaset.apps/invoice-render-578b8bd7c9   1         0         0       35s
replicaset.apps/invoice-render-6b8f94559b   3         2         2       15s
```

```
Resource         Used   Hard
--------         ----   ----
limits.memory    512Mi  512Mi
pods             2      6
requests.memory  128Mi  256Mi
```

```
Warning   FailedCreate   replicaset/invoice-render-6b8f94559b   Error creating: pods "invoice-render-6b8f94559b-nhcpd" is forbidden: exceeded quota: team-billing-quota, requested: limits.memory=256Mi, used: limits.memory=512Mi, limited: limits.memory=512Mi
```

3 × 256Mi = 768Mi, and the quota allows 512Mi in total, so two pods fit and the third is refused. The `requested / used / limited` part of the message has the numbers you need.

Quota counts **declared requests and limits, not actual usage.** These pods only use a few MiB each, but that makes no difference here.
</details>

## Fix it

```bash
kubectl apply -f practice/easy/e07-resourcequota/fixed.yaml
kubectl rollout status deploy/invoice-render -n practice-e07
kubectl describe quota -n practice-e07
```

```
deployment "invoice-render" successfully rolled out

limits.memory    384Mi  512Mi
pods             3      6
requests.memory  96Mi   256Mi
```

3 × 128Mi = 384Mi fits. You'll also see `strategy: Recreate` in `fixed.yaml`. It's there because the first version of this fix didn't work. With the default RollingUpdate, the rollout hung at `0 out of 3 new replicas have been updated` forever. The quota was full (512/512Mi), and a rolling update creates a new pod *before* it removes an old one, so the new pod hit the same `exceeded quota`. Even `maxSurge: 0` didn't help, because only 2 of 3 old pods existed, which already used up the allowed unavailability. `Recreate` stops the old pods first and frees the quota. That brief gap is acceptable for a batch renderer. For a user-facing service, leave headroom in the quota for one surge pod instead.

## Takeaways

- If a Deployment says 0/N and there are no pods, describe the ReplicaSet. Admission rejections (quota, LimitRange, Pod Security, webhooks) land there as `FailedCreate` events.
- A ResourceQuota on `requests.*`/`limits.*` makes those fields **required** for every pod in the namespace.
- Quota counts declared values, not real usage. `kubectl describe quota` shows used vs hard.
- Rolling updates need quota headroom for the surge pod, so a namespace at 100% quota can't roll out anything.
- `exceeded quota … requested / used / limited` gives you all three numbers, so you can do the math.

## Clean up

```bash
kubectl delete namespace practice-e07
```
