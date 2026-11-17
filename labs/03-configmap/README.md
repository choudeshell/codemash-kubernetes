# Lab 03: The ConfigMap Change That Does Nothing

> **Signature:** `kubectl apply` says `configmap/... configured`. The pod is `Running` with **0 restarts and an old AGE**. The app still serves the old value. No error anywhere, because nothing failed.

## The story

Finance publishes the 2026-Q1 tariff. You update the ConfigMap, `kubectl apply` reports success, and you close the ticket. Three days later a customer asks why their bill uses last quarter's rates.

Nobody did anything wrong. Kubernetes did exactly what it promised. It just never promised to restart your app.

## Set up

```bash
kubectl apply -f labs/03-configmap/app.yaml
kubectl rollout status deploy/pricing-api
./labs/03-configmap/check.sh          # Windows: .\breaks\03-configmap\check.ps1
```

All three read `2025-Q4`.

## Break it

```bash
kubectl apply -f labs/03-configmap/change.yaml
kubectl get pods -l app=pricing-api      # note RESTARTS and AGE
./labs/03-configmap/check.sh
```

Now wait 60 to 90 seconds and run `check.sh` again. **Predict before you look:** which of the three will change?

## Investigate

```bash
kubectl get configmap pricing-config -o yaml        # the API has the new value...
kubectl describe pod -l app=pricing-api             # ...but look at the pod's Started time
kubectl get deploy pricing-api -o jsonpath='{.metadata.generation}'   # did the Deployment change? (no)
```

<details>
<summary>What you should find</summary>

After about a minute:

```
1) env var        : 2025-Q4           <- never changes
2) volume file    : 2026-Q1           <- kubelet refreshed it (eventually)
3) subPath file   : tariff: 2025-Q4   <- never changes
   app says       : "message": "2025-Q4",
```

| How the config gets in | Updates on ConfigMap change? |
|---|---|
| `env` / `envFrom` | **Never.** Copied once when the container starts. |
| Volume mount (whole ConfigMap) | **Yes, eventually** (kubelet sync, typically up to ~60-90s). Your app still has to re-read the file. |
| Volume mount with `subPath` | **Never.** It's a bind mount of one file at start time. |

Even case 2 doesn't help most apps, because they read config once at startup.

The deeper rule: **a Deployment only rolls out when its pod template changes.** Editing a ConfigMap doesn't touch the pod template, so the Deployment has no reason to act.
</details>

## Fix it

Quick fix (what you'll actually do at 2am):

```bash
kubectl rollout restart deploy/pricing-api
./labs/03-configmap/check.sh
```

Durable fix: version the ConfigMap name so a config change **is** a pod template change.

```bash
kubectl apply -f labs/03-configmap/fixed.yaml
kubectl rollout status deploy/pricing-api
./labs/03-configmap/check.sh
```

## Takeaways

- `apply` succeeding means the API server stored your object. It says nothing about whether running pods noticed.
- Secrets behave **exactly** the same way. Rotated a DB password via a Secret? Running pods still have the old one in their env.
- Patterns that make config changes trigger rollouts: versioned/immutable ConfigMaps, Kustomize `configMapGenerator` (adds a hash suffix), Helm `checksum/config` annotation, or a reloader controller.
- When behavior doesn't match config, compare **pod start time** with **config change time**.

## Clean up

```bash
kubectl delete deploy pricing-api
kubectl delete configmap pricing-config pricing-config-2026-q1 --ignore-not-found
```
