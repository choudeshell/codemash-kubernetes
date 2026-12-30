# Lab 02: The Probe That Kills a Healthy Service

> **Signature:** `RESTARTS` climbing, `CrashLoopBackOff`, events saying `Liveness probe failed ... connection refused` followed by `failed liveness probe, will be restarted`. The previous container's logs end mid-sentence with **no error**.

## The story

The inventory API worked fine on everyone's laptop, but in the cluster it restarts every 25 seconds. Between restarts, `kubectl get pods` even shows it as `1/1 Running`. The developer says there's nothing wrong with the code, and they're right. The app takes 45 seconds to start, nobody told Kubernetes that, and so Kubernetes keeps killing it before it's ready.

## Break it

```bash
kubectl apply -f labs/02-liveness/app.yaml -f labs/02-liveness/broken.yaml
kubectl get pods -l app=inventory-api -w     # watch RESTARTS climb, Ctrl-C after ~2 restarts
```

## Investigate

```bash
kubectl logs deploy/inventory-api               # the CURRENT container: it's still warming
kubectl logs deploy/inventory-api --previous    # the one that got killed: how far did it get?
kubectl describe pod -l app=inventory-api       # look at Last State, Exit Code, and Events
kubectl get events --field-selector involvedObject.kind=Pod --sort-by=.lastTimestamp
```

<details>
<summary>What you should find</summary>

`--previous` logs:

```
inventory-api starting, warming cache (45s)
cache warm 0%
cache warm 11%
cache warm 22%
cache warm 33%
cache warm 44%
```

There's no stack trace or error; the log just stops. When a log cuts off like that, it usually means something outside the process killed it, either the kubelet (because of a probe) or the kernel (OOM, see Lab 04).

`describe` shows:

```
Last State:     Terminated
  Reason:       Error
  Exit Code:    137
Events:
  Warning  Unhealthy  Liveness probe failed: Get "http://10.42.0.x:8080/healthz": dial tcp ... connect: connection refused
  Normal   Killing    Container api failed liveness probe, will be restarted
```

Exit code 137 is 128 + 9, which is SIGKILL. You might expect a clean SIGTERM exit instead, and the kubelet does send SIGTERM first. But Python is PID 1 in this container, and PID 1 gets no default signal handlers, so the SIGTERM is ignored. After `terminationGracePeriodSeconds` (5 here, 30 by default), the kubelet sends SIGKILL. The `Killing` event confirms it was the kubelet, and why.

> This is also a common reason for pods taking 30 seconds to stop during a deploy. You can fix it by adding a SIGTERM handler or using an init like `tini`.

> `connection refused` means nothing is listening yet. `context deadline exceeded` / `timeout` means something is listening but responding too slowly. Those two problems have different causes.
</details>

## Fix it

```bash
kubectl apply -f labs/02-liveness/fixed.yaml
kubectl get pods -l app=inventory-api -w        # 0/1 Running for ~45s, then 1/1, 0 restarts
```

## Takeaways

- A liveness probe answers "should I kill this container?", not "is it ready?". If it gets that wrong, a healthy app gets killed.
- Give slow-starting apps a `startupProbe`. Liveness and readiness don't run until it passes.
- Never point liveness at an endpoint that checks dependencies like a database or a downstream API. One database blip would restart every pod at once.
- `timeoutSeconds` defaults to 1 second. A GC pause or a busy event loop can miss that under load, which gives you a wave of restarts right when traffic peaks.
- Use `logs --previous` to see what the container logged before it was killed. Plain `logs` only shows the current one.

## Clean up

```bash
kubectl delete -f labs/02-liveness/fixed.yaml -f labs/02-liveness/app.yaml
```
