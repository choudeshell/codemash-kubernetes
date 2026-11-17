# Lab 04: Killed by the Kernel

> **Signature:** `RESTARTS` climbing, `Last State: Terminated, Reason: OOMKilled, Exit Code: 137`. Logs from the dead container look **perfectly healthy** right up to the last line. No exception, no stack trace, no "out of memory" message from your app.

## The story

The meter-ingest worker restarts every 15 to 20 seconds. The logs show every batch processing successfully. The developer adds more logging and sees more successful batches. The on-call engineer adds a try/except around the main loop. Nothing changes.

The app never sees the error, because the app never gets a chance to. The Linux kernel's OOM killer ends the process from outside the moment the container's cgroup crosses its memory limit.

## Break it

```bash
kubectl apply -f labs/04-oomkilled/app.yaml -f labs/04-oomkilled/broken.yaml
kubectl get pods -l app=meter-ingest -w        # Ctrl-C after a couple of restarts
```

## Investigate

```bash
kubectl logs deploy/meter-ingest --previous | tail -5
kubectl describe pod -l app=meter-ingest       # Last State, Limits, QoS Class
kubectl top pod -l app=meter-ingest            # run it a few times, watch it climb
kubectl get pod -l app=meter-ingest \
  -o jsonpath='{.items[0].status.containerStatuses[0].lastState}'
```

<details>
<summary>What you should find</summary>

`--previous` logs end like this, and that's the whole log:

```
processed batch 13: 1200 meter reads ok (cache=104MB)
processed batch 14: 1200 meter reads ok (cache=112MB)
processed batch 15: 1200 meter reads ok (cache=120MB)
```

`describe`:

```
Last State:     Terminated
  Reason:       OOMKilled
  Exit Code:    137
Limits:
  memory:  128Mi
Requests:
  cpu:     50m
  memory:  64Mi
QoS Class:       Burstable
```

> If `logs --previous` says `unable to retrieve container logs`, you caught it at the moment the *current* container also just died. The kubelet only keeps one dead container. Run `kubectl logs` without `--previous`, or wait for the restart.

`Reason: OOMKilled` is the **only** place this failure announces itself. Not the logs, and usually not the events. If you don't run `describe`, you will never see it.
</details>

## Fix it

```bash
kubectl apply -f labs/04-oomkilled/fixed.yaml
kubectl get pods -l app=meter-ingest -w        # stays up; cache plateaus at 64-72MB
kubectl top pod -l app=meter-ingest
```

The fix does two things: it bounds the leak (`MAX_CACHE_MB=64`) and sets the limit from measured usage plus headroom. **Raising the limit alone just moves the crash to later**, usually to 3am.

## Takeaways

- **Exit 137 + `OOMKilled`** = the kernel killed it for exceeding its memory **limit**. Exit 137 with `Reason: Error` = something else sent SIGKILL (often a liveness probe, see Lab 02).
- **Requests** are for the scheduler (Lab 01). **Limits** are enforced by the kernel. Memory over limit = killed. CPU over limit = throttled (slow, not killed).
- Runtimes with their own heap (JVM, .NET, Node) need their heap max set **below** the container limit, or the runtime happily grows past it.
- Node-level memory pressure is a different failure: the kubelet **evicts** pods (`Reason: Evicted`), lowest QoS first. `BestEffort` (no requests/limits) goes first.
- `kubectl top` needs metrics-server. k3s ships it; many managed clusters do too.

## Clean up

```bash
kubectl delete -f labs/04-oomkilled/fixed.yaml -f labs/04-oomkilled/app.yaml
```
