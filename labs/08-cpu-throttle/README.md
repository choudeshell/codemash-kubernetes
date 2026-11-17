# Lab 08: Throttled to Death

**Time:** 15 min · **Concepts:** CPU limits and CFS throttling, liveness `timeoutSeconds`, requests vs limits, `kubectl top`

> **Signature:** restarts climbing every minute or so. `Last State: Terminated, Reason: Error, Exit Code: 137`, **not** OOMKilled. Events say `Liveness probe failed: ... context deadline exceeded (Client.Timeout exceeded while awaiting headers)`, **not** `connection refused`. `kubectl top pod` sits flat at the CPU limit (`20m`), and memory is nowhere near its limit.

## The story

The usage-forecast service predicts next month's energy spend for every site. Someone right-sized the namespace from a dashboard snapshot taken at 3am, when the service was idle, and set the CPU limit to `20m`. "It only uses 5 millicores, 20 is generous."

Now it restarts constantly. It isn't OOM, and the app logs no exceptions. The service is alive the whole time, but the kernel only lets it run 2ms out of every 100ms, so it can't answer the health check within the one second it's given.

## Break it

```bash
kubectl apply -f labs/08-cpu-throttle/broken.yaml
kubectl -n lab-08 get pods -w            # first restart after ~50s; Ctrl-C after 2
```

## Investigate

```bash
kubectl -n lab-08 describe pod -l app=usage-forecast       # Last State, Limits, Liveness line, Events
kubectl -n lab-08 logs deploy/usage-forecast --previous
kubectl -n lab-08 top pod                                  # run it a few times
kubectl -n lab-08 exec deploy/usage-forecast -- cat /sys/fs/cgroup/cpu.max /sys/fs/cgroup/cpu.stat
```

<details>
<summary>What you should find</summary>

```
    Last State:     Terminated
      Reason:       Error
      Exit Code:    137
    Limits:
      cpu:     20m
      memory:  128Mi
    Liveness:     http-get http://:http/healthz delay=30s timeout=1s period=5s successThreshold=1 failureThreshold=3

Events:
  Warning  Unhealthy  7s (x6 over 67s)  kubelet  Liveness probe failed: Get "http://10.42.0.44:8080/healthz": context deadline exceeded (Client.Timeout exceeded while awaiting headers)
  Normal   Killing    7s (x2 over 57s)  kubelet  Container forecast failed liveness probe, will be restarted
```

`137` + `Reason: Error` + a `Killing ... failed liveness probe` event = the **kubelet** killed it (Lab 02), not the kernel's OOM killer (Lab 04). But this time the probe error is a **timeout**, not `connection refused`. Something is listening. It's just too slow to answer.

The app's own logs agree. It *did* answer, only too late:

```
02:39:52 usage-forecast listening on :8080, starting forecast engine
02:40:17 WARN /healthz took 2.5s
02:40:18 WARN /healthz caller hung up before we answered
02:40:22 WARN /healthz took 2.1s
02:40:22 WARN /healthz caller hung up before we answered
02:40:28 WARN /healthz took 2.7s
02:40:28 WARN /healthz caller hung up before we answered
```

`top` is pinned at the limit. CPU usage that sits flat at exactly the limit means **throttled**, not idle:

```
NAME                              CPU(cores)   MEMORY(bytes)
usage-forecast-57d8bcd68b-r5hmw   21m          75Mi
```

The kernel's own accounting, from inside the container (cgroup v2):

```
2000 100000              <- cpu.max: 2000µs of CPU per 100000µs period = 20m
nr_periods 26
nr_throttled 25          <- throttled in 25 of 26 scheduling periods
throttled_usec 2336891   <- 2.3 seconds spent frozen, waiting for the next period
```

A health check that takes ~40ms of CPU on an idle core takes **2+ seconds** of wall time when the process gets 2ms of CPU per 100ms and shares it with the forecasting thread. The default `timeoutSeconds: 1` loses that race every time.
</details>

## Fix it

```bash
kubectl apply -f labs/08-cpu-throttle/fixed.yaml
kubectl -n lab-08 rollout status deploy/usage-forecast
kubectl -n lab-08 get pods -w                    # wait 2 minutes: RESTARTS stays 0
kubectl -n lab-08 top pod
kubectl -n lab-08 exec deploy/usage-forecast -- cat /sys/fs/cgroup/cpu.max
```

<details>
<summary>What you should see</summary>

```
NAME                              CPU(cores)   MEMORY(bytes)
usage-forecast-857bc64688-x6x6q   260m         75Mi

max 100000               <- no CPU limit: no throttling
```

The app actually needs ~260m. The "right-sizing" was off by 13x.
</details>

The fix does three things: **keeps a CPU request** sized from real usage (250m, so the scheduler reserves it and the app is guaranteed that share under contention), **removes the CPU limit** (so the app can use idle CPU instead of being frozen), and gives liveness a **5s timeout** so a busy moment isn't treated as death.

## Takeaways

- **CPU over limit = throttled, not killed.** The kill comes indirectly, from a liveness probe that times out because the process is frozen.
- `context deadline exceeded` / `Client.Timeout` in a probe failure = **listening but slow**. `connection refused` = nothing listening. Different causes, different fixes.
- `kubectl top` flat at exactly the limit is a red flag. Confirm with `nr_throttled` in `/sys/fs/cgroup/cpu.stat`.
- Many teams set CPU **requests** but no CPU **limits** for latency-sensitive services. Memory limits stay: memory can't be throttled, only killed.
- Size from load, not from idle. Probe timeouts should tolerate your worst normal moment (GC, a burst, a noisy neighbor), not your best.

## Clean up

```bash
kubectl delete namespace lab-08
```
