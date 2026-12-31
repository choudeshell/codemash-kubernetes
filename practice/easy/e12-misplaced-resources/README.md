# E12: The Limits That Weren't There

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** strict field validation, `--validate`, unknown fields being dropped, `jsonpath`, QoS class

> **Signature:** Default `kubectl apply` fails with `strict decoding error: unknown field "spec.template.spec.containers[0].env[1].resources"`. Applied with `--validate=false`, it says `created`, the pod runs `1/1`... and `kubectl get pod -o jsonpath='{.spec.containers[0].resources}'` prints `{}`. QoS class `BestEffort`. No limits at all.

## The story

After a noisy-neighbor incident, the platform team made CPU and memory limits mandatory in code review. The usage API (it serves monthly kWh and therm totals to the customer portal) gets a `resources:` block in its PR. The reviewer sees `limits: memory: 128Mi` in the diff and approves. The deploy fails with an error nobody understands, so someone adds `--validate=false` to the pipeline "to get past it." A week later the usage API eats 3 GiB on a node during a month-end report and gets three other teams' pods evicted, and everyone is confused because "we set limits!"

## Break it

The pipeline first tries a normal apply:

```bash
kubectl apply -f practice/easy/e12-misplaced-resources/broken.yaml
```

Then someone "fixes" the pipeline:

```bash
kubectl apply -f practice/easy/e12-misplaced-resources/broken.yaml --validate=false
kubectl get pods -n practice-e12
```

## Investigate

```bash
kubectl get pod -n practice-e12 -l app=usage-api -o jsonpath='{.items[0].spec.containers[0].resources}'
kubectl get pod -n practice-e12 -l app=usage-api -o custom-columns='NAME:.metadata.name,QOS:.status.qosClass,LIMITS:.spec.containers[0].resources.limits'
kubectl apply -f practice/easy/e12-misplaced-resources/broken.yaml --validate=warn --dry-run=server
```

Then open `broken.yaml` and look at the indentation of `resources:` compared with `env:` and `image:`.

<details>
<summary>What you should find</summary>

The first, normal apply:

```
namespace/practice-e12 created
Error from server (BadRequest): error when creating "practice/easy/e12-misplaced-resources/broken.yaml": Deployment in version "v1" cannot be handled as a Deployment: strict decoding error: unknown field "spec.template.spec.containers[0].env[1].resources"
```

The error tells you exactly what's wrong: **`resources` is sitting inside `env[1]`** (the second env entry, `USAGE_CACHE_MB`). An env entry has `name`, `value` and `valueFrom`. It has no `resources`, so the field is unknown.

With `--validate=false`, kubectl stops asking the server to check field names, and the API server **silently drops** fields it doesn't recognize:

```
namespace/practice-e12 unchanged
deployment.apps/usage-api created
```

```
NAME                         READY   STATUS    RESTARTS   AGE
usage-api-7677c8668b-f59v4   1/1     Running   0          28s
```

Everything looks healthy until you ask for the resources:

```
{}
```

```
NAME                         QOS          LIMITS
usage-api-7677c8668b-f59v4   BestEffort   <none>
```

`BestEffort` is the QoS class for a pod with no requests and no limits at all. It's first in line for eviction, and nothing stops it from using all of a node's memory.

`--validate=warn` sits in between. It applies anyway but tells you what it dropped:

```
namespace/practice-e12 unchanged (server dry run)
Warning: unknown field "spec.template.spec.containers[0].env[1].resources"
deployment.apps/usage-api configured (server dry run)
```

A `Warning:` line from the API server here means part of your YAML was ignored, so don't scroll past it.

The evidence is also stored on the Deployment. Client-side `kubectl apply` saves what you sent in the `kubectl.kubernetes.io/last-applied-configuration` annotation, and you can see `resources` there inside the env entry. It isn't in the real `spec`, so what you sent and what the cluster kept are different.
</details>

## Fix it

Move `resources:` out two spaces so it lines up with `env:`, `image:` and `ports:`, and apply **without** `--validate=false`:

```bash
kubectl apply -f practice/easy/e12-misplaced-resources/fixed.yaml
kubectl rollout status deploy/usage-api -n practice-e12
kubectl get pod -n practice-e12 -l app=usage-api -o custom-columns='NAME:.metadata.name,QOS:.status.qosClass,LIMITS:.spec.containers[0].resources.limits'
```

```
deployment "usage-api" successfully rolled out
NAME                         QOS          LIMITS
usage-api-649fc75b5b-gxsb6   Burstable    map[cpu:200m memory:128Mi]
```

(You may briefly see the old `BestEffort` pod in the list while it terminates.)

### What about `resources:` at the pod level?

In older clusters, putting `resources:` under `spec.template.spec` (next to `containers:`) was another way to get an `unknown field` error. **On this v1.34 cluster it's valid.** Pod-level resources (the `PodLevelResources` feature, beta and on by default in 1.34) set one budget for the whole pod. We tested it: the container shows `resources: {}`, the pod's `spec.resources` has the limits, and QoS is `Guaranteed`. So the same YAML can be an error on one cluster and a real feature on a newer one. Check `kubectl explain pod.spec.resources` on your own cluster to be sure.

## Seen in the wild

Mis-indented YAML is the most common way limits, probes and volume mounts quietly go missing, and it gets past review because the diff looks correct. It turns into an outage when a pipeline or tool doesn't check strictly (`--validate=false` copied from an old forum answer, older tooling, or `kubectl` versions before strict validation became the default) and nobody reads the warnings in the deploy log. Teams usually find out during an incident, when someone asks why the limit didn't kick in.

## Takeaways

- Unknown fields are rejected by a default `kubectl apply`, warned about with `--validate=warn`, and silently dropped with `--validate=false`. Don't turn validation off to get past an error. Read the field path instead.
- The path in `unknown field "…"` tells you exactly where your YAML landed, for example `env[1].resources`.
- Check what the cluster actually stored, which may not be what you sent: `kubectl get pod -o jsonpath='{.spec.containers[0].resources}'`.
- If something you think has limits shows `QoS: BestEffort`, look closer.

## Clean up

```bash
kubectl delete namespace practice-e12
```
