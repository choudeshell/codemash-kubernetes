# Lab 03: The ConfigMap Change That Does Nothing

> **Signature:** `kubectl apply` says `configmap/... configured`. The pod is `Running` with **0 restarts and an old AGE**. The app still serves the old value. No error anywhere, because nothing failed.

## The story

Finance publishes the 2026-Q1 tariff. You update the ConfigMap, `kubectl apply` reports success, and you close the ticket. Three days later a customer asks why their bill uses last quarter's rates.

Nothing failed here. Kubernetes stored the new ConfigMap just as you asked, but it doesn't restart your app when a ConfigMap changes.

## Set up

```bash
kubectl apply -f labs/03-configmap/app.yaml
kubectl rollout status deploy/pricing-api
./labs/03-configmap/check.sh          # Windows: .\labs\03-configmap\check.ps1
```

All three read `2025-Q4`.

## Break it

```bash
kubectl apply -f labs/03-configmap/change.yaml
kubectl get pods -l app=pricing-api      # note RESTARTS and AGE
./labs/03-configmap/check.sh
```

Now wait 60 to 90 seconds and run `check.sh` again. Before you look, guess which of the three will change.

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
| `env` / `envFrom` | Never. The value is copied once, when the container starts. |
| Volume mount (whole ConfigMap) | Yes, eventually (kubelet sync, typically up to ~60-90s). Your app still has to re-read the file. |
| Volume mount with `subPath` | Never. It's a bind mount of a single file, made at start time. |

Even the volume mount doesn't help most apps, because they only read their config at startup.

The rule behind all of this is that **a Deployment only rolls out when its pod template changes**. Editing a ConfigMap doesn't touch the pod template, so the Deployment has no reason to do anything.
</details>

## Fix it

The quick fix, and the one you'd reach for at 2am, is to restart the pods:

```bash
kubectl rollout restart deploy/pricing-api
kubectl rollout status deploy/pricing-api
./labs/03-configmap/check.sh
```

The longer-term fix is to put a version in the ConfigMap's name, so that changing the config also changes the pod template.

```bash
kubectl apply -f labs/03-configmap/fixed.yaml
kubectl rollout status deploy/pricing-api
./labs/03-configmap/check.sh
```

## Takeaways

- A successful `apply` means the API server stored your object. It doesn't tell you whether running pods picked up the change.
- Secrets behave exactly the same way. If you rotate a DB password through a Secret, running pods still have the old one in their env.
- There are several ways to make config changes trigger a rollout: versioned/immutable ConfigMaps, Kustomize `configMapGenerator` (adds a hash suffix), Helm `checksum/config` annotation, or a reloader controller.
- When an app's behavior doesn't match its config, compare the pod's start time with the time the config changed.

## Clean up

```bash
kubectl delete deploy pricing-api
kubectl delete configmap pricing-config pricing-config-2026-q1 --ignore-not-found
```
