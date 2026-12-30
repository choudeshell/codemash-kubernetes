# Lab 05: The Rollout That Hangs at 1 of 3

> **Signature:** `kubectl rollout status` prints `1 out of 3 new replicas have been updated...` and never moves. One new pod is stuck in `CreateContainerConfigError` (or `ImagePullBackOff`, or `0/1 Running`). The **old pods are still serving**. Eventually: `ProgressDeadlineExceeded`.

## The story

The v2 deploy went out at 4:55pm, and at 5:20 the pipeline still says "deploying". Nothing is down, because customers are still talking to v1. But the next deploy is queued up behind this one, and nobody is sure whether it's safe to cancel.

`maxUnavailable: 0` is doing its job here. It won't let Kubernetes take down a healthy v1 pod until a v2 pod is ready, and this v2 pod is never going to be ready.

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

The Secret has the keys `db-host` and `db-password`, but the manifest asks for `DB_PASSWORD`.

After 90 seconds (`progressDeadlineSeconds`), `describe deploy` shows:

```
Conditions:
  Type           Status  Reason
  Available      True    MinimumReplicasAvailable
  Progressing    False   ProgressDeadlineExceeded
```

So the service is up (`Available` is `True`), but the rollout has failed (`Progressing` is `False`). Kubernetes reports this and leaves it there. It does **not** roll back automatically.
</details>

## Fix it

Roll back first so you're in a known good state, then deploy the corrected version:

```bash
kubectl rollout undo deploy/checkout             # back to v1 immediately
kubectl rollout history deploy/checkout

kubectl apply -f labs/05-rollout-hang/fixed.yaml
kubectl rollout status deploy/checkout
```

## Takeaways

- A stuck rollout almost always comes down to a new pod that can't become Ready. Find that pod and describe it.
- The usual suspects, in order: bad Secret/ConfigMap reference (`CreateContainerConfigError`), bad image tag (`ImagePullBackOff`), readiness probe that never passes (`0/1 Running`), no room to surge (`Pending`).
- `Available` and `Progressing` are different conditions. Your pipeline should fail on `Progressing=False`, and the way to do that is `kubectl rollout status` with a `--timeout`.
- `kubectl rollout undo` is the fastest way back to a working state. Do that before you start debugging.
- A Secret is just a map of base64 values. `kubectl get secret X -o jsonpath='{.data}'` shows you the keys without having to decode anything.

## Clean up

```bash
kubectl delete -f labs/05-rollout-hang/app.yaml
```
