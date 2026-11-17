# E13: The ConfigMap Change That Changed Nothing

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** `env` vs `envFrom` precedence, `kubectl exec -- printenv`, single source of truth for config

> **Signature:** Everything is `Running`, no errors, no events. The ConfigMap says `TARIFF_REGION: PJM-EAST`. The app logs `region=ERCOT`. `kubectl exec … -- printenv TARIFF_REGION` prints `ERCOT`. `kubectl describe pod` lists the ConfigMap under `Environment Variables from:` **and** `TARIFF_REGION: ERCOT` under `Environment:`.

## The story

The tariff loader pulls utility rate schedules and calculates every customer's bill. Its region and the time-of-use billing flag come from the `tariff-settings` ConfigMap. Ops switched the region to `PJM-EAST` and turned on time-of-use billing, then restarted the pods (they know env vars only update on restart). Customers in the Mid-Atlantic are still being billed on Texas ERCOT rates with flat pricing. Ops restarts it again. Nothing changes.

## Break it

```bash
kubectl apply -f practice/easy/e13-env-vs-envfrom/broken.yaml
kubectl rollout status deploy/tariff-loader -n practice-e13
kubectl logs -n practice-e13 deploy/tariff-loader
```

## Investigate

```bash
kubectl get configmap tariff-settings -n practice-e13 -o yaml          # what ops set
kubectl exec -n practice-e13 deploy/tariff-loader -- printenv TARIFF_REGION TOU_BILLING_ENABLED   # what the process got
kubectl describe pod -n practice-e13 -l app=tariff-loader             # the container's Environment sections
kubectl rollout restart deploy/tariff-loader -n practice-e13          # ops' fix. Does it help?
```

<details>
<summary>What you should find</summary>

The logs:

```
tariff-loader: loading rate schedules for region=ERCOT
tariff-loader: time-of-use billing enabled=false
```

The ConfigMap:

```
data:
  TARIFF_REGION: PJM-EAST
  TOU_BILLING_ENABLED: "true"
```

What the process really has:

```
ERCOT
false
```

`printenv` inside the container is the ground truth. It shows what the process got, whatever the YAML says. The disagreement is between the ConfigMap and the container, so look at how the container is built:

```
    Environment Variables from:
      tariff-settings  ConfigMap  Optional: false
    Environment:
      TARIFF_REGION:        ERCOT
      TOU_BILLING_ENABLED:  false
```

Both sources set the same names. **Kubernetes doesn't treat that as an error and doesn't warn you. `env:` always wins over `envFrom:`**, no matter which one comes first in the YAML. `envFrom` gives you a bulk set of defaults, and each `env:` entry overrides one of them. (If two `envFrom` sources share a key, the one listed **last** wins.)

`rollout restart` makes new pods from the same template, so they get the same override:

```
deployment.apps/tariff-loader restarted
…
ERCOT
```

Restarting is the right fix when a ConfigMap changed and the pods have stale values. Here the values aren't stale. They're overridden, and restarting can't fix that.

Handy: `kubectl set env deploy/tariff-loader -n practice-e13 --list` prints only the explicit `env:` entries (not the `envFrom` keys). Here that list is exactly the overrides:

```
# Deployment tariff-loader, container loader
TARIFF_REGION=ERCOT
TOU_BILLING_ENABLED=false
```
</details>

## Fix it

Delete the `env:` entries that shadow ConfigMap keys:

```bash
kubectl apply -f practice/easy/e13-env-vs-envfrom/fixed.yaml
kubectl rollout status deploy/tariff-loader -n practice-e13
kubectl logs -n practice-e13 deploy/tariff-loader
kubectl exec -n practice-e13 deploy/tariff-loader -- printenv TARIFF_REGION TOU_BILLING_ENABLED
```

```
tariff-loader: loading rate schedules for region=PJM-EAST
tariff-loader: time-of-use billing enabled=true
```

```
PJM-EAST
true
```

(If `kubectl logs deploy/…` says `Found 2 pods` and shows the old output, it picked the pod that's still terminating. Wait a few seconds and run it again.)

## Seen in the wild

This usually starts with a debugging session: someone hardcodes `env: - name: REGION value: …` to test locally or in staging, the override gets committed, and from then on the ConfigMap only *looks* like it's in charge. It also happens when a Helm chart sets a value under `env:` and the team manages the "same" setting in a ConfigMap, or when a feature flag gets moved from the Deployment to a ConfigMap and nobody removes the old line. It gets found weeks later, when someone changes the ConfigMap and nothing happens.

## Takeaways

- **`env:` beats `envFrom:`** silently. Among several `envFrom` sources, the last one wins.
- `kubectl exec <pod> -- printenv NAME` is the ground truth for what the process actually sees.
- `kubectl describe pod` shows both sources: `Environment Variables from:` (envFrom) and `Environment:` (env). The same name in both means an override.
- Restarting fixes **stale** env vars. It doesn't fix **overridden** ones.
- Give each variable one source of truth.

## Clean up

```bash
kubectl delete namespace practice-e13
```
