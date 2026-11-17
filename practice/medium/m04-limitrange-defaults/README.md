# M 04: The Limit Nobody Set

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** LimitRange, admission-time defaults, OOMKilled, "where did this value come from?"

> **Signature:** `OOMKilled`, exit `137`, `Limits: memory: 64Mi` in `describe pod`, but the Deployment manifest has **no `resources:` at all**. The pod carries the annotation `kubernetes.io/limit-ranger: LimitRanger plugin set: ... limit for container ...`.

## The story

The tariff-loader keeps every utility's rate tables in memory so invoice calculation never waits on the database. It ran for a year in the old shared namespace. The team moved it to its own namespace, created from the platform team's new namespace template. Same image, same manifest, unchanged.

Now it crash-loops, and the post-mortem draft says "we don't set memory limits, so it can't be a memory limit." `describe` says otherwise.

## Break it

```bash
kubectl apply -f practice/medium/m04-limitrange-defaults/broken.yaml
kubectl -n practice-m04 get pods -w              # OOMKilled -> CrashLoopBackOff; Ctrl-C after 2 restarts
```

## Investigate

```bash
kubectl -n practice-m04 describe pod -l app=tariff-loader      # Last State, Limits, Annotations
kubectl -n practice-m04 logs deploy/tariff-loader --previous
kubectl -n practice-m04 get deploy tariff-loader -o jsonpath='{.spec.template.spec.containers[0].resources}'
kubectl -n practice-m04 get pod -l app=tariff-loader -o jsonpath='{.items[0].spec.containers[0].resources}'
kubectl -n practice-m04 get limitrange
kubectl -n practice-m04 describe limitrange
```

The key move: **compare what you asked for (the Deployment) with what you got (the Pod).** When they differ, something in between changed it.

<details>
<summary>What you should find</summary>

`describe pod`:

```
Annotations:      kubernetes.io/limit-ranger: LimitRanger plugin set: cpu, memory request for container loader; cpu, memory limit for container loader
...
    Last State:     Terminated
      Reason:       OOMKilled
      Exit Code:    137
    Limits:
      cpu:     500m
      memory:  64Mi
    Requests:
      cpu:        25m
      memory:     32Mi
```

`--previous` logs stop between 60 and 70MB:

```
tariff-loader starting
loaded tariff region 1/11 (10MB)
...
loaded tariff region 5/11 (50MB)
loaded tariff region 6/11 (60MB)
```

> If you get `unable to retrieve container logs`, the current container just died too. Wait a few seconds and try again.

What you asked for vs what you got:

```
$ kubectl -n practice-m04 get deploy tariff-loader -o jsonpath='{...resources}'
{}
$ kubectl -n practice-m04 get pod -l app=tariff-loader -o jsonpath='{...resources}'
{"limits":{"cpu":"500m","memory":"64Mi"},"requests":{"cpu":"25m","memory":"32Mi"}}
```

The source:

```
Name:       tenant-defaults
Namespace:  practice-m04
Type        Resource  Min  Max  Default Request  Default Limit  Max Limit/Request Ratio
----        --------  ---  ---  ---------------  -------------  -----------------------
Container   cpu       -    -    25m              500m           -
Container   memory    -    -    32Mi             64Mi           -
```

A **LimitRange** is enforced by an admission controller. When a pod is created, any container missing requests or limits gets the namespace defaults written **into the pod spec**. The Deployment never changes, so reading the manifest or `git blame` will never show you this value.
</details>

## Fix it

Declare what the app needs. Explicit values always win over LimitRange defaults.

```bash
kubectl apply -f practice/medium/m04-limitrange-defaults/fixed.yaml
kubectl -n practice-m04 rollout status deploy/tariff-loader
kubectl -n practice-m04 logs deploy/tariff-loader --tail=2
kubectl -n practice-m04 top pod
kubectl -n practice-m04 get pod -l app=tariff-loader -o jsonpath='{.items[0].metadata.annotations}'
```

<details>
<summary>What you should see</summary>

```
loaded tariff region 11/11 (110MB)
all tariffs loaded, serving lookups

NAME                             CPU(cores)   MEMORY(bytes)
tariff-loader-5fb856bbbd-5t5db   5m           113Mi
```

And one more surprise in the annotation:

```
{"kubernetes.io/limit-ranger":"LimitRanger plugin set: cpu limit for container loader"}
```

`fixed.yaml` set memory requests and limits and a CPU request, but **no CPU limit**, so the LimitRange filled in its 500m default. Defaults are applied **per field**, not per container. If you truly want no CPU limit in this namespace, the LimitRange has to change.
</details>

## Takeaways

- "We don't set limits" is never a guarantee. **The pod spec is the truth, not your manifest.** Check `kubectl get pod -o yaml`, not the Deployment.
- When a value appears that nobody wrote, look for admission: `kubectl get limitrange,resourcequota -n <ns>` and annotations like `kubernetes.io/limit-ranger`. (Policy engines like Kyverno and Gatekeeper and service-mesh injectors also mutate pods.)
- LimitRange defaults apply **at pod creation** only. Changing a LimitRange doesn't touch running pods. They pick it up on their next restart or rollout, which makes the cause look unrelated to the change.
- Defaults fill in **each missing field** separately. Setting memory doesn't stop a default CPU limit from being injected.

## Clean up

```bash
kubectl delete namespace practice-m04
```
