# M 13: The App Counted the Node's CPUs

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** CPU limits vs visible CPUs, cgroups `cpu.max`, `os.cpu_count()`, worker-pool sizing, downward API `resourceFieldRef`, OOMKilled

> **Signature:** `OOMKilled`, `Exit Code: 137`, seconds after start, and the startup log says `os.cpu_count()=8 … starting 8 workers` for a container limited to **2** CPUs. `nproc` inside the container prints the node's core count, while `/sys/fs/cgroup/cpu.max` says `200000 100000` (2 CPUs).

## The story

The bill calculator uses a process pool, sized the way every tutorial says: one worker per CPU. On a developer laptop that's 8 workers, and the laptop has the memory for it. In the cluster, the pod has a 2-CPU, 192Mi limit, which is plenty for 2 workers.

After the deploy, the pod is OOMKilled within five seconds, every time. The developer can't reproduce it with `docker run --cpus=2`, because Docker's `--cpus` doesn't change what the app sees either. Running it locally with the same memory limit would have shown the problem.

## Break it

```bash
kubectl apply -f practice/medium/m13-cpu-count-workers/broken.yaml
kubectl -n practice-m13 get pods -w             # Running -> OOMKilled -> CrashLoopBackOff; Ctrl-C
```

## Investigate

```bash
kubectl -n practice-m13 describe pod -l app=bill-calculator       # Last State, Limits
kubectl -n practice-m13 logs deploy/bill-calculator --previous    # may need a couple of tries
kubectl -n practice-m13 exec deploy/bill-calculator -- nproc      # be quick, the container lives a few seconds
kubectl -n practice-m13 exec deploy/bill-calculator -- cat /sys/fs/cgroup/cpu.max
kubectl -n practice-m13 exec deploy/bill-calculator -- python -c "import os; print(os.cpu_count(), len(os.sched_getaffinity(0)))"
```

<details>
<summary>What you should find</summary>

```
    Last State:     Terminated
      Reason:       OOMKilled
      Exit Code:    137
    Limits:
      cpu:     2
      memory:  192Mi
```

Here's the previous container's log, when you catch it (if you get `unable to retrieve container logs`, try again after the next restart):

```
bill-calculator: os.cpu_count()=8 WORKERS env=None -> starting 8 workers
worker 0 (pid 7) loaded tariff tables
worker 1 (pid 8) loaded tariff tables
worker 2 (pid 9) loaded tariff tables
worker 3 (pid 10) loaded tariff tables
worker 4 (pid 11) loaded tariff tables
worker 5 (pid 12) loaded tariff tables
worker 6 (pid 13) loaded tariff tables
```

Seven of the eight workers loaded before the kill. 7 × 24MiB of tariff tables plus the Python processes is more than 192Mi.

```
8                    <- nproc
200000 100000        <- cpu.max: 200ms of CPU per 100ms period = 2 CPUs
8 8                  <- os.cpu_count(), sched_getaffinity
```

A CPU limit doesn't give you a smaller machine. It's a quota: the cgroup may use 200ms of CPU time per 100ms wall-clock period, spread over any of the node's 8 cores. The container still sees all 8 cores in `/proc/cpuinfo`, `nproc` and `sched_getaffinity`, because none of them are hidden from it. (A cpuset, from the static CPU manager policy, would hide cores, but almost nobody runs that.) So anything that sizes itself from "number of CPUs" sizes itself for the node.

Even if it survived, 8 workers under a 2-CPU quota would be slow. Eight processes sharing 200ms per 100ms means heavy CPU throttling (see [Lab 08](../../../labs/08-cpu-throttle/)).
</details>

## Fix it

Instead of letting the app guess, give it the number from the pod spec with the downward API:

```yaml
env:
  - name: WORKERS
    valueFrom:
      resourceFieldRef:
        containerName: calc
        resource: limits.cpu
        divisor: "1"          # whole CPUs, rounded up (500m -> 1)
```

```bash
kubectl apply -f practice/medium/m13-cpu-count-workers/fixed.yaml
kubectl -n practice-m13 rollout status deploy/bill-calculator
kubectl -n practice-m13 logs deploy/bill-calculator
kubectl -n practice-m13 exec deploy/bill-calculator -- printenv WORKERS
kubectl -n practice-m13 exec deploy/bill-calculator -- ps
kubectl -n practice-m13 top pod
```

<details>
<summary>What you should see</summary>

```
bill-calculator: os.cpu_count()=8 WORKERS env='2' -> starting 2 workers
worker 0 (pid 7) loaded tariff tables
worker 1 (pid 8) loaded tariff tables
all 2 workers up

2

PID   USER     TIME  COMMAND
    1 root      0:00 python -u /app/calc.py
    7 root      0:00 python -u /app/calc.py
    8 root      0:00 python -u /app/calc.py

NAME                              CPU(cores)   MEMORY(bytes)
bill-calculator-87557fb8b-hfpw9   25m          58Mi
```

`os.cpu_count()` still says 8, and always will, but the app now uses `WORKERS` instead. If someone changes the CPU limit, the worker count follows it on the next rollout, with no second number to keep in sync.
</details>

## Takeaways

- Containers see the node's CPUs. A CPU limit is a time quota (`cpu.max`), not a smaller CPU count. `nproc`, `os.cpu_count()`, Node's `os.cpus()`, and many thread-pool defaults report the node's cores.
- Anything that scales with "number of cores" (worker processes, thread pools, GC threads, connection pools) can be oversized by 4× to 50× on a big node, which multiplies memory and causes throttling.
- Pass the real number in, either with `resourceFieldRef: limits.cpu` (downward API) or an explicit env var such as `WORKERS` / `WEB_CONCURRENCY`.
- Some runtimes now read cgroup limits themselves (modern JVMs, .NET, recent Go releases for `GOMAXPROCS`, Python 3.13's `os.process_cpu_count()` only with `PYTHON_CPU_COUNT`). Check the version you're on instead of assuming.
- A container that's OOMKilled at startup every time is rarely a leak. Look at how much the app tries to allocate up front, and why.

## Seen in the wild

This shows up when an app that was fine on 2- or 4-core VMs is moved to Kubernetes nodes with 32, 64 or 96 cores: gunicorn or uWSGI configs computing `(2 × cores) + 1`, Node cluster mode forking per core, or older JVMs sizing GC and ForkJoin pools from the host. The first symptom is often startup OOM kills, or very high throttling and latency, and only on the big node pool. Teams commonly "fix" it by raising the memory limit, which works until the next, larger node type arrives.

## Clean up

```bash
kubectl delete namespace practice-m13
```
