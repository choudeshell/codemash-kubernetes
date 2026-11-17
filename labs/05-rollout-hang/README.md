# Lab 05: The Rollout That Hangs at 1 of 3

> **Signature:** `kubectl rollout status` prints `1 out of 3 new replicas have been updated...` and never moves. One new pod is stuck in `CreateContainerConfigError` (or `ImagePullBackOff`, or `0/1 Running`). The **old pods are still serving**. Eventually: `ProgressDeadlineExceeded`.

## The story

The v2 deploy went out at 4:55pm. The pipeline is still "deploying" at 5:20. Nothing is down. Customers are fine, because they are still talking to v1. But the pipeline is stuck, the next deploy is queued behind it, and nobody is sure whether it is safe to cancel.

`maxUnavailable: 0` did its job: it refused to take down a healthy v1 pod until a v2 pod was ready. The v2 pod is never going to be ready.

## Set up v1

```bash
kubectl apply -f labs/05-rollout-hang/app.yaml
kubectl rollout status deploy/checkout
```

## Break it

```bash
kubectl apply -f labs/05-rollout-hang/broken.yaml
kubectl rollout status deploy/checkout --timeout=120s
```

## Investigate

```bash
kubectl get pods -l app=checkout                 # how many old, how many new? which is unhappy?
kubectl get rs -l app=checkout                   # two ReplicaSets: old (3 ready) and new (1, 0 ready)
kubectl describe deploy checkout                 # Conditions + "NewReplicaSet" + events
kubectl describe pod <the-new-pod>               # State: Waiting, Reason: ?
kubectl get events --sort-by=.lastTimestamp | tail
kubectl get secret checkout-db -o jsonpath='{.data}'   # what keys actually exist?
```

<details>
<summary>What you should find</summary>

```
State:          Waiting
  Reason:       CreateContainerConfigError
Warning  Failed  kubelet  Error: couldn't find key DB_PASSWORD in Secret workshop/checkout-db
```

The secret's keys are `db-host` and `db-password`. The manifest asked for `DB_PASSWORD`.

After 90 seconds (`progressDeadlineSeconds`), `describe deploy` shows:

```
Conditions:
  Type           Status  Reason
  Available      True    MinimumReplicasAvailable
  Progressing    False   ProgressDeadlineExceeded
```

**Available: True. Progressing: False.** The service is up, and the deploy is dead. Kubernetes does **not** roll back automatically. It just stops and tells you.
</details>

## Fix it

Stop the bleeding first, then fix forward:

```bash
kubectl rollout undo deploy/checkout             # back to v1 immediately
kubectl rollout history deploy/checkout

kubectl apply -f labs/05-rollout-hang/fixed.yaml
kubectl rollout status deploy/checkout
```

## Takeaways

- A stuck rollout is almost always **one new pod that can't become Ready**. Find that pod, then describe it.
- The usual suspects, in order: bad Secret/ConfigMap reference (`CreateContainerConfigError`), bad image tag (`ImagePullBackOff`), readiness probe that never passes (`0/1 Running`), no room to surge (`Pending`).
- `Available` and `Progressing` are different conditions. Your pipeline should fail on `Progressing=False`, which means `kubectl rollout status` with a `--timeout`.
- `kubectl rollout undo` is your fastest "make it stop" button. Use it before you debug.
- Secrets are just base64 maps. `kubectl get secret X -o jsonpath='{.data}'` shows the keys without making you decode values.

## Clean up

```bash
kubectl delete -f labs/05-rollout-hang/app.yaml
```
