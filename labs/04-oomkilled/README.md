# Lab 04: Killed by the Kernel

> **Signature:** `RESTARTS` climbing, `Last State: Terminated, Reason: OOMKilled, Exit Code: 137`. Logs from the dead container look **perfectly healthy** right up to the last line. No exception, no stack trace, no "out of memory" message from your app.

## The story

The meter-ingest worker restarts every 15 to 20 seconds, but its logs show every batch processing successfully. The developer adds more logging and sees more successful batches. The on-call engineer wraps the main loop in a try/except, and that doesn't change anything either.

The app can't catch or log this one. The Linux kernel's OOM killer ends the process from outside when the container's cgroup goes over its memory limit.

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

The `--previous` logs end like this, with nothing after the last batch:

```
processed batch 13: 1200 meter reads ok (cache=104MB)
processed batch 14: 1200 meter reads ok (cache=112MB)
processed batch 15: 1200 meter reads ok (cache=120MB)
```

And from `describe`:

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

> If `logs --previous` says `unable to retrieve container logs`, you probably caught it just as the *current* container died too. The kubelet only keeps one dead container. Run `kubectl logs` without `--previous`, or wait for the restart.

`Reason: OOMKilled` in the container's last state is the only place this failure shows up. It isn't in the logs, and it usually isn't in the events, so it's easy to miss if you don't run `describe`.
</details>

## Fix it

```bash
kubectl apply -f labs/04-oomkilled/fixed.yaml
kubectl get pods -l app=meter-ingest -w        # stays up; cache plateaus at 64-72MB
kubectl top pod -l app=meter-ingest
```

The fix does two things: it bounds the leak (`MAX_CACHE_MB=64`) and sets the limit from measured usage plus headroom. If you only raise the limit, the leak will still get there; it'll just take longer to crash.

## Takeaways

- Exit 137 with `OOMKilled` means the kernel killed the container for exceeding its memory limit. Exit 137 with `Reason: Error` means something else sent the SIGKILL, often a liveness probe (see Lab 02).
- Requests are for the scheduler (Lab 01), and limits are enforced by the kernel. A container that goes over its memory limit is killed. One that hits its CPU limit is throttled, so it gets slow but isn't killed.
- Runtimes with their own heap (JVM, .NET, Node) need their maximum heap set below the container limit. Otherwise the runtime can grow right past it.
- Memory pressure on the node is a different failure. There the kubelet evicts pods (`Reason: Evicted`), lowest QoS first, so `BestEffort` pods (no requests or limits) are the first to go.
- `kubectl top` needs metrics-server, which ships with k3s and many managed clusters.

## Clean up

```bash
kubectl delete -f labs/04-oomkilled/fixed.yaml -f labs/04-oomkilled/app.yaml
```
