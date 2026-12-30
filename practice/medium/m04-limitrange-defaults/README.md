# M 04: The Limit Nobody Set

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** LimitRange, admission-time defaults, OOMKilled, "where did this value come from?"

> **Signature:** `OOMKilled`, exit `137`, `Limits: memory: 64Mi` in `describe pod`, but the Deployment manifest has **no `resources:` at all**. The pod carries the annotation `kubernetes.io/limit-ranger: LimitRanger plugin set: ... limit for container ...`.

## The story

The tariff-loader keeps every utility's rate tables in memory so invoice calculation never waits on the database. It ran for a year in the old shared namespace. Then the team moved it to its own namespace, created from the platform team's new namespace template, with the same image and an unchanged manifest.

Now it crash-loops, and the post-mortem draft says "we don't set memory limits, so it can't be a memory limit." The `describe` output disagrees.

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

The useful step here is to compare what you asked for (the Deployment) with what you got (the Pod). If they differ, something in between changed it.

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

The `--previous` logs stop between 60 and 70MB:

```
tariff-loader starting
loaded tariff region 1/11 (10MB)
...
loaded tariff region 5/11 (50MB)
loaded tariff region 6/11 (60MB)
```

> If you get `unable to retrieve container logs`, the current container has just died too. Wait a few seconds and try again.

Here's what you asked for, compared with what you got:

```
$ kubectl -n practice-m04 get deploy tariff-loader -o jsonpath='{...resources}'
{}
$ kubectl -n practice-m04 get pod -l app=tariff-loader -o jsonpath='{...resources}'
{"limits":{"cpu":"500m","memory":"64Mi"},"requests":{"cpu":"25m","memory":"32Mi"}}
```

And here's where it came from:

```
Name:       tenant-defaults
Namespace:  practice-m04
Type        Resource  Min  Max  Default Request  Default Limit  Max Limit/Request Ratio
----        --------  ---  ---  ---------------  -------------  -----------------------
Container   cpu       -    -    25m              500m           -
Container   memory    -    -    32Mi             64Mi           -
```

A LimitRange is enforced by an admission controller. When a pod is created, any container missing requests or limits gets the namespace defaults written into the pod spec. The Deployment never changes, so you won't find this value by reading the manifest or running `git blame`.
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

The annotation has one more surprise:

```
{"kubernetes.io/limit-ranger":"LimitRanger plugin set: cpu limit for container loader"}
```

`fixed.yaml` set memory requests and limits and a CPU request, but no CPU limit, so the LimitRange filled in its 500m default. Defaults are applied per field, not per container. If you really want no CPU limit in this namespace, the LimitRange has to change.
</details>

## Takeaways

- "We don't set limits" doesn't mean there aren't any. To see what's actually running, check the pod spec with `kubectl get pod -o yaml` instead of the Deployment.
- When a value shows up that nobody wrote, look at admission: `kubectl get limitrange,resourcequota -n <ns>` and annotations like `kubernetes.io/limit-ranger`. (Policy engines like Kyverno and Gatekeeper and service-mesh injectors also mutate pods.)
- LimitRange defaults only apply at pod creation. Changing a LimitRange doesn't touch running pods. They pick it up on their next restart or rollout, which can make the cause look unrelated to the change.
- Each missing field is filled in separately, so setting memory doesn't stop a default CPU limit from being injected.

## Clean up

```bash
kubectl delete namespace practice-m04
```
