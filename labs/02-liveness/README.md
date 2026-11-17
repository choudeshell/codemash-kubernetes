# Lab 02: The Probe That Kills a Healthy Service

> **Signature:** `RESTARTS` climbing, `CrashLoopBackOff`, events saying `Liveness probe failed ... connection refused` followed by `failed liveness probe, will be restarted`. The previous container's logs end mid-sentence with **no error**.

## The story

The inventory API worked fine on everyone's laptop. In the cluster it restarts every 25 seconds, forever. Between restarts, `kubectl get pods` even shows it `1/1 Running`. The developer swears the code is fine, and the developer is right. The app is healthy. Kubernetes keeps killing it because nobody told Kubernetes the app takes 45 seconds to start.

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

No stack trace and no error. It just stops. **A log that ends mid-sentence means something outside the process killed it.** That's either the kubelet (probe) or the kernel (OOM, see Lab 04).

`describe` shows:

```
Last State:     Terminated
  Reason:       Error
  Exit Code:    137
Events:
  Warning  Unhealthy  Liveness probe failed: Get "http://10.42.0.x:8080/healthz": dial tcp ... connect: connection refused
  Normal   Killing    Container api failed liveness probe, will be restarted
```

Exit code **137 = 128 + 9 (SIGKILL)**. Why SIGKILL and not a clean SIGTERM exit? The kubelet *does* send SIGTERM first. But Python is **PID 1** in the container, and PID 1 gets no default signal handlers, so SIGTERM is ignored. After `terminationGracePeriodSeconds` (5 here, 30 by default) the kubelet sends SIGKILL. The `Killing` event tells you who pulled the trigger.

> Bonus finding: this is also why some of your pods take 30 seconds to stop during every deploy. Add a SIGTERM handler or use an init like `tini`.

> `connection refused` means nothing is listening yet. `context deadline exceeded` / `timeout` means something is listening but slow. Those are different problems.
</details>

## Fix it

```bash
kubectl apply -f labs/02-liveness/fixed.yaml
kubectl get pods -l app=inventory-api -w        # 0/1 Running for ~45s, then 1/1, 0 restarts
```

## Takeaways

- **Liveness answers "should I kill this?"**, not "is this ready?". A wrong answer is fatal.
- Slow starters get a **startupProbe**. Liveness and readiness don't run until it passes.
- Never point liveness at something that checks dependencies (DB, downstream APIs). If the DB blips, you restart every pod at once.
- `timeoutSeconds` defaults to **1 second**. A GC pause or a busy event loop under load can fail that, and you get a restart storm right when traffic peaks.
- `logs --previous` is the only way to see what the dead container said.

## Clean up

```bash
kubectl delete -f labs/02-liveness/fixed.yaml -f labs/02-liveness/app.yaml
```
