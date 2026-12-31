# Lab 08: Throttled to Death

**Time:** 15 min · **Concepts:** CPU limits and CFS throttling, liveness `timeoutSeconds`, requests vs limits, `kubectl top`

> **Signature:** restarts climbing every minute or so. `Last State: Terminated, Reason: Error, Exit Code: 137`, **not** OOMKilled. Events say `Liveness probe failed: ... context deadline exceeded (Client.Timeout exceeded while awaiting headers)`, **not** `connection refused`. `kubectl top pod` sits flat at the CPU limit (`20m`), and memory is nowhere near its limit.

## The story

The usage-forecast service predicts next month's energy spend for every site. Someone right-sized the namespace from a dashboard snapshot taken at 3am, when the service was idle, and set the CPU limit to `20m`. "It only uses 5 millicores, 20 is generous."

Now it restarts constantly, with no OOM kill and no exceptions in the logs. The service is alive the whole time. But the kernel only lets it run for 2ms out of every 100ms, so it can't answer the health check within the one second it's given.

## Break it

```bash
kubectl apply -f labs/08-cpu-throttle/broken.yaml
kubectl -n lab-08 get pods -w            # first restart after about a minute; Ctrl-C after 2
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

You may also see `Startup probe failed: ... connection refused`. That's only Python taking a while to start under the limit, and it stops once the app is listening.

`137` + `Reason: Error` + a `Killing ... failed liveness probe` event means the kubelet killed it (Lab 02), not the kernel's OOM killer (Lab 04). The difference from Lab 02 is that the probe error is a timeout instead of `connection refused`, so something is listening but it's too slow to answer.

The app's own logs back that up. It did answer, just too late:

```
02:39:52 usage-forecast listening on :8080, starting forecast engine
02:40:17 WARN /healthz took 2.5s
02:40:18 WARN /healthz caller hung up before we answered
02:40:22 WARN /healthz took 2.1s
02:40:22 WARN /healthz caller hung up before we answered
02:40:28 WARN /healthz took 2.7s
02:40:28 WARN /healthz caller hung up before we answered
```

`top` shows CPU sitting right at the limit. The number looks small, but usage that stays flat at the limit means the app is being throttled, not that it's idle:

```
NAME                              CPU(cores)   MEMORY(bytes)
usage-forecast-57d8bcd68b-r5hmw   21m          75Mi
```

You can confirm it with the kernel's own numbers, from inside the container (cgroup v2):

```
2000 100000              <- cpu.max: 2000µs of CPU per 100000µs period = 20m
nr_periods 26
nr_throttled 25          <- throttled in 25 of 26 scheduling periods
throttled_usec 2336891   <- 2.3 seconds spent frozen, waiting for the next period
```

A health check that takes ~40ms of CPU on an idle core takes **2+ seconds** of wall time when the process gets 2ms of CPU per 100ms and shares it with the forecasting thread. That's well past the default `timeoutSeconds: 1`.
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

The app actually needs ~260m, so the "right-sized" limit was off by 13x.
</details>

The fix does three things:

- It keeps a CPU request, sized from real usage. At 250m, the scheduler reserves it and the app is guaranteed that share under contention.
- It removes the CPU limit, so the app can use idle CPU instead of being frozen.
- It gives liveness a 5s timeout, so a busy moment doesn't get the container killed.

## Takeaways

- Hitting a CPU limit gets a container throttled, not killed. The kill here is indirect: the liveness probe times out because the process is frozen.
- In a probe failure, `context deadline exceeded` or `Client.Timeout` means the app is listening but slow, and `connection refused` means nothing is listening. They need different fixes.
- If `kubectl top` is flat at exactly the limit, suspect throttling. Confirm with `nr_throttled` in `/sys/fs/cgroup/cpu.stat`.
- Many teams set CPU requests but no CPU limits for latency-sensitive services. Keep the memory limits, though. Memory can't be throttled, so the only way to enforce a limit is to kill the container.
- Size from usage under load, not at idle. Set probe timeouts to tolerate the worst moments you'd consider normal, like GC, a burst of traffic, or a noisy neighbor.

## Clean up

```bash
kubectl delete namespace lab-08
```
