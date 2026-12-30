# Lab 10: The Retry Storm That Outlives Its Cause

**Time:** 15 min (the full version takes ~45) · **Concepts:** retry amplification, timeout budgets, queueing, metastable failure, circuit breakers, retry budgets, fallbacks

> **Signature:** one slow dependency, and the request rate **multiplies at every hop** on the way down (`calls_out` is `x4.0` at each tier, the bottom tier sees **16x** the real traffic). The bottom service is pegged at **100% utilization doing useful-looking work**, yet **0% of customers succeed**. You remove the original fault and **nothing gets better**. Restarting the bottom service "fixes" it instantly.

> **In the workshop you have 15 minutes.** Do this:
> 1. Apply `app.yaml`, open `kubectl -n lab-10 logs -f deploy/pricing` and `deploy/loadgen` side by side. (2 min)
> 2. Turn the fault on (`slow_ms=450`), watch pricing's `rps_in` and the loadgen's `success` for 60 seconds, turn it off. (3 min)
> 3. Keep watching. Does it come back on its own? (2 min)
> 4. Apply `fixed.yaml`, run the same fault, compare. (5 min)
> 5. Read "Why it happens" on the way out. The rest of this page is for later.

## The story

It's the month-end bill run. The scheduler pushes 5 invoices per second through `edge` → `orders` → `pricing`. At 02:00 a tariff-table index rebuild makes `pricing` slow for about a minute. Someone notices, the rebuild finishes, and pricing is fast again. But the bill run stays at 0% success for the next hour.

Every dashboard points at pricing, which is 100% busy with a queue of 1,000 and 25-second waits. But pricing's code is healthy and the fault is gone. The traffic is what's keeping it down. Five invoices a second are turning into eighty quote requests a second by the time they reach pricing, and pricing can handle forty.

Someone restarts pricing "just to see," and the whole system recovers in ten seconds. The restart goes into the incident report as the fix, but nothing that caused the problem has changed, so it can happen again next month.

## The system

```
            5 invoices/s         x4                x4
 loadgen ───────────────▶ edge ───────▶ orders ───────▶ pricing
 (open loop,               retries 3     retries 3       2 workers x 50ms
  15s timeout)             timeout 3s    timeout 3s      = ~40 quotes/s
                           immediately   immediately     queue up to 1000
```

All four are the same small Python programs (in the `x01-code` ConfigMap). `edge` and `orders` both run `tier.py`. Their behaviour is controlled by env vars:

| Knob | Where | Broken value | What it does |
|---|---|---|---|
| `RETRIES` | edge, orders | `3` | Extra attempts after the first. Any error or timeout → try again. |
| `BACKOFF_MS` | edge, orders | `0` | Wait before retrying. `0` = immediately. |
| `TIMEOUT_MS` | edge, orders | `3000` | Per-attempt timeout. It's the same at every layer. |
| `RETRY_BUDGET` | edge, orders | `0` (unlimited) | Max retries as a fraction of requests. |
| `CIRCUIT_BREAKER` | edge, orders | `off` | Stop calling a dependency that's failing. |
| `FALLBACK` | edge, orders | `off` | On failure, return the last good price (marked `degraded`). |
| `WORKERS`, `WORK_MS` | pricing | `2`, `50` | Capacity = 2 / 0.05s = **40 quotes/s**. |
| `MAX_QUEUE` | pricing | `1000` | Requests waiting for a worker. Beyond that: instant `503`. |

`pricing` also has a fault-injection endpoint: `/fault?slow_ms=N` adds N ms to every quote.

> The fault is an HTTP endpoint and not a `kubectl set env` because `set env` changes the pod template, which restarts pricing. A restart throws the queue away and hides the whole failure. Keep that in mind, because it comes up again at the end.

## Baseline

```bash
kubectl apply -f labs/10-retry-storm/app.yaml
kubectl -n lab-10 get pods                       # 4 pods, all 1/1
kubectl -n lab-10 logs -f -l exercise=x01 --prefix --max-log-requests=4
```

Every service prints one line every 5 seconds. When things are healthy, every tier sees 5/s and sends 5/s (`x1.0`), and pricing is 12% busy:

```
loadgen  sent= 5.0/s  ok= 5.0/s  degraded= 0.0/s  fail= 0.0/s  success=100.0%  p50=54ms  p99=57ms
edge     rps_in=   5.0  calls_out=   5.0/s  (x1.0)  retries=  0.0/s  ok=  5.0/s  failed=  0.0/s  timeouts=  0.0/s  errors=  0.0/s  p50=52ms
orders   rps_in=   5.0  calls_out=   5.0/s  (x1.0)  retries=  0.0/s  ok=  5.0/s  failed=  0.0/s  timeouts=  0.0/s  errors=  0.0/s  p50=51ms
pricing  rps_in=   5.0  done=  5.0/s  rejected=  0.0/s  queue=   0/1000  util= 12%  wait_p50=0ms  wait_p99=0ms
```

It's easier to follow if you open four terminals, one per service (`kubectl -n lab-10 logs -f deploy/pricing`, etc.), instead of reading the merged stream.

## Break it

Make pricing slow for **one minute**, then put it back:

```bash
kubectl -n lab-10 exec deploy/pricing -- wget -qO- "http://127.0.0.1:8080/fault?slow_ms=450"
# ... wait 60 seconds, watching the logs ...
kubectl -n lab-10 exec deploy/pricing -- wget -qO- "http://127.0.0.1:8080/fault?slow_ms=0"
# ... keep watching for 2 more minutes
```

(Use `127.0.0.1` here, not `localhost`. Busybox `wget` tries IPv6 `::1` first, and the server only listens on IPv4.)

## Investigate

Before you look at the answer, write down your guesses:

1. At 500ms per quote, pricing's capacity is 2 / 0.5s = **4 quotes/s**. The load is 5/s. How bad should that be?
2. After you set `slow_ms=0`, how long until success is back to 100%?

Then watch:

```bash
kubectl -n lab-10 logs -f deploy/pricing                # rps_in, queue, util, wait_p50
kubectl -n lab-10 logs -f deploy/orders                 # calls_out and the (xN) multiplier
kubectl -n lab-10 logs -f deploy/edge
kubectl -n lab-10 logs -f deploy/loadgen                # what customers see
kubectl -n lab-10 exec deploy/pricing -- wget -qO- http://127.0.0.1:8080/stats
kubectl -n lab-10 top pods
```

As you watch, compare pricing's `rps_in` with the loadgen's `sent`, and `wait_p50` with the callers' 3s timeout. Once the fault is gone, check whether pricing is idle or busy.

<details>
<summary>What you should find</summary>

This was captured on the workshop cluster. The fault went on at 02:27:10 and came off at 02:28:10.

**1. The slowdown (02:27:10 to 02:27:25).** Pricing is 100% busy and the queue builds at about 1/s. Latency climbs toward the 3s timeout, but there are no retries yet:

```
02:27:18 pricing  rps_in=   5.0  done=  4.0/s  rejected=  0.0/s  queue=   8/1000  util=100%  wait_p50=1211ms  ...  FAULT slow_ms=450
02:27:23 pricing  rps_in=   5.8  done=  4.0/s  rejected=  0.0/s  queue=  17/1000  util=100%  wait_p50=2222ms  ...  FAULT slow_ms=450
```

**2. The storm (02:27:28 onward).** Once the queue wait passes 3s, the callers start timing out and retrying, and each tier multiplies the traffic:

```
02:27:39 edge     rps_in=   5.0  calls_out=  20.0/s  (x4.0)  retries= 15.0/s  ok=  0.0/s  failed=  5.0/s  timeouts= 20.0/s
02:28:03 orders   rps_in=  20.0  calls_out=  80.0/s  (x4.0)  retries= 60.0/s  ok=  0.0/s  failed= 20.0/s  timeouts=  4.0/s  errors= 76.0/s
02:28:08 pricing  rps_in=  80.0  done=  4.0/s  rejected= 76.0/s  queue=1000/1000  util=100%  wait_p50=36665ms  FAULT slow_ms=450
02:28:05 loadgen  sent= 5.0/s  ok= 0.0/s  degraded= 0.0/s  fail= 5.0/s  success=  0.0%
```

That's 5 invoices/s → 20 order requests/s → **80 quote requests/s**. Pricing's queue is full (1,000), and the oldest request in it has waited 36 seconds for a caller that gave up 33 seconds ago.

**3. The fault is gone (02:28:10) and nothing changes.** Pricing is fast again: `done` jumps from 4/s to its full capacity of ~40/s. Success stays at 0%:

```
02:28:10 *** FAULT set: slow_ms=0 error_rate=0.0
02:28:58 pricing  rps_in=  81.8  done= 39.6/s  rejected= 41.6/s  queue= 997/1000  util= 99%  wait_p50=25179ms  wait_p99=25272ms
02:29:48 pricing  rps_in=  79.2  done= 39.6/s  rejected= 39.4/s  queue= 998/1000  util= 99%  wait_p50=25130ms  wait_p99=25223ms
02:30:38 pricing  rps_in=  78.4  done= 39.6/s  rejected= 38.6/s  queue=1000/1000  util= 99%  wait_p50=25134ms  wait_p99=25227ms

02:29:50 loadgen  sent= 5.0/s  ok= 0.0/s  degraded= 0.0/s  fail= 5.0/s  success=  0.0%  p50=12008ms  p99=12013ms
02:30:35 loadgen  sent= 5.0/s  ok= 0.2/s  degraded= 0.0/s  fail= 4.0/s  success=  4.8%  p50=9016ms  p99=12012ms
```

Two and a half minutes after the fault was removed, pricing is computing 39.6 quotes per second at 99% utilization, and practically all of that work is wasted. Each quote waited 25 seconds in the queue (1,000 / 40/s = 25s, exactly), but its caller hung up after 3. We watched for 2.5 minutes in two separate runs and it didn't recover. The math below suggests it never would.

`kubectl top` shows nothing interesting: pricing barely uses CPU, because its "work" is waiting on a worker slot. That means CPU-based autoscaling and CPU alerts won't see this failure.

**4. Restarting pricing.** This is the output after running `kubectl -n lab-10 rollout restart deploy/pricing` at 02:30:40:

```
02:30:45 loadgen  sent= 5.0/s  ok= 7.0/s  ...  success= 62.5%
02:30:50 loadgen  sent= 5.0/s  ok= 9.4/s  ...  success=100.0%  p50=1432ms
02:30:55 loadgen  sent= 5.0/s  ok= 5.0/s  ...  success=100.0%  p50=53ms
```

It fully recovered in 10 seconds. The restart dropped 1,000 requests that were going to fail anyway, and that gave the system enough of a gap to get back to a good state. The design hasn't changed, though.
</details>

## Why it happens

**Amplification.** Each client makes up to `1 + RETRIES` attempts, and each layer's attempts become the next layer's requests, so they multiply:

```
attempts at pricing per invoice = (1 + RETRIES_edge) x (1 + RETRIES_orders) = 4 x 4 = 16
```

The measured numbers match: 5/s coming into edge, `x4.0` at edge, `x4.0` at orders, and 80/s at pricing. The timeouts make it worse. They're the same at every layer, so when `edge` gives up on `orders` after 3s, `orders` is still working through its own 4 attempts for a caller that has already left. Nothing cancels that work.

**Why it doesn't recover: metastability.** The system has two stable states at the same 5 invoices/s:

| | Good state | Bad state |
|---|---|---|
| Queue wait at pricing | ~0 ms | 1000 / 40/s = **25 s** |
| vs. caller timeout (3 s) | well under | way over, so every answer arrives too late |
| Attempts per invoice | 1 | 16 |
| Load on pricing | 5/s (12%) | 80/s (**200%** of capacity) |

In the bad state, every quote is late, so every quote fails and gets retried. The retries hold the load at 2x capacity, which keeps the queue full, which keeps every quote late. The slowdown pushed the system into that loop, but the loop doesn't need the slowdown to keep going. The system is generating the extra load itself, so removing the original fault doesn't get it out.

To escape, the queue has to drain below 3s worth of work (120 requests), which requires load below 40/s, which requires requests to succeed. The only way out is to shed load: drop the queue (restart), stop the clients, or stop amplifying.

> **Queue size decides whether this is metastable.** With `MAX_QUEUE=200` (5s of backlog) we saw the system recover on its own about 10s after the fault was removed. The backlog drained before the retry load rebuilt, because retries that wait on a 3s timeout ramp up more slowly than fast `503`s do. With 1,000 (25s of backlog) it never recovered. A large queue feels safe because you never drop a request, but here it turns a 1-minute blip into an outage that lasts until someone restarts the service. To see the difference, run `kubectl -n lab-10 set env deploy/pricing MAX_QUEUE=200`, then repeat the trigger.

## Fix it

```bash
kubectl apply -f labs/10-retry-storm/fixed.yaml
kubectl -n lab-10 rollout status deploy/orders
```

The code is the same. The fix only changes flags:

| | Broken | Fixed | Why |
|---|---|---|---|
| edge `RETRIES` | 3 | **0** | Retry at one layer only, the one closest to the failing dependency. Otherwise the layers multiply. |
| edge `TIMEOUT_MS` | 3000 | 2000 | The outermost caller has the longest timeout... |
| orders `TIMEOUT_MS` | 3000 | **500** | ...and each layer down has a shorter one than its caller, so it gives up (and maybe retries) while the caller is still listening. |
| orders `BACKOFF_MS` | 0 | 100 | Exponential backoff with full jitter: sleep `random(0, 100ms x 2^attempt)`. This spreads retries out instead of firing them all at once. |
| orders `RETRY_BUDGET` | unlimited | **0.1** | Retries are capped at ~10% of requests. Load can grow by at most 1.1x, never 16x. |
| orders `CIRCUIT_BREAKER` | off | **on** | After ≥50% of the last 10s of calls fail (min 10 calls), stop calling pricing for 5s. Then let one probe through. |
| orders `FALLBACK` | off | **on** | While the breaker is open, return the last good price with `"degraded": true` instead of an error. |
| pricing `MAX_QUEUE` | 1000 | **20** | A bounded queue holds at most 0.5s of backlog. A fast `503` is better than a 25-second wait. |

The breaker in `tier.py`:

```python
def allow(self):
    with self.lock:
        if self.state == "OPEN" and time.time() - self.opened_at >= CB_OPEN_S:
            self._move("HALF_OPEN")
        if self.state == "CLOSED": return "call"
        if self.state == "HALF_OPEN" and not self.probing:
            self.probing = True; return "probe"       # exactly one trial request
        return None                                   # fail fast, don't touch upstream
def record(self, ok, kind):
    with self.lock:
        if kind == "probe":
            self.probing = False
            self._move("CLOSED" if ok else "OPEN"); return
        if self.state != "CLOSED": return
        self.calls.append((time.time(), ok))           # rolling CB_WINDOW_S window
        ...
        if len(self.calls) >= CB_MIN and fails / len(self.calls) >= CB_RATE:
            self._move("OPEN")
```

The retry loop around it checks the budget first, then backs off, then checks the breaker, and then makes the call:

```python
for attempt in range(RETRIES + 1):
    if attempt > 0:
        if budget and not budget.withdraw(): break            # out of retry tokens
        if BACKOFF_MS: time.sleep(random.uniform(0, BACKOFF_MS * 2 ** (attempt - 1)) / 1000)
    kind = breaker.allow() if breaker else "call"
    if kind is None: break                                    # breaker open: fail fast
    try:    body = call_upstream(); breaker.record(True, kind); return 200
    except: breaker.record(False, kind)
return fallback_or_502()
```

Run the same trigger again (`slow_ms=450`, wait 60s, `slow_ms=0`) and watch `orders`.

<details>
<summary>What you should find</summary>

```
02:32:03 orders   rps_in=   5.0  calls_out=   7.2/s  (x1.4)  retries=  2.2/s  ...  timeouts=  5.6/s  fallback=  3.4/s  budget_denied= 2.6/s  breaker=CLOSED
02:32:04 *** breaker CLOSED -> OPEN 30/59 calls failed in 10s
02:32:08 orders   rps_in=   5.0  calls_out=   0.2/s  (x0.0)  ...  fallback=  5.6/s  short_circuit=  4.8/s  breaker=OPEN
02:32:09 *** breaker OPEN -> HALF_OPEN
02:32:09 *** breaker HALF_OPEN -> CLOSED (probe ok)
02:32:11 *** breaker CLOSED -> OPEN 8/10 calls failed in 10s
...
02:32:52 *** breaker OPEN -> HALF_OPEN
02:32:53 *** breaker HALF_OPEN -> OPEN (probe failed)
02:32:58 *** breaker OPEN -> HALF_OPEN
02:32:58 *** breaker HALF_OPEN -> CLOSED (probe ok)        <- fault removed at ~02:32:59
02:33:08 orders   rps_in=   5.0  calls_out=   5.0/s  (x1.0)  ...  ok=  5.0/s  fallback=  0.0/s  breaker=CLOSED
```

The retry budget kicks in first (`budget_denied`), then the breaker opens about 5 seconds into the incident. Pricing load drops from 5/s to **0.2/s** (one probe every 5s), so pricing never builds a backlog. While the fault is active, the breaker flaps. A probe that happens to land in an empty queue succeeds, the breaker closes, real traffic comes back, and it reopens two seconds later. That's normal and harmless, since each flap only costs about 10 calls.

Customers during the incident:

```
02:32:05 loadgen  sent= 5.0/s  ok= 0.2/s  degraded= 5.4/s  fail= 0.0/s  success=100.0%  p50=502ms
02:32:30 loadgen  sent= 5.0/s  ok= 0.4/s  degraded= 5.2/s  fail= 0.0/s  success=100.0%  p50=1ms
02:33:05 loadgen  sent= 5.0/s  ok= 5.0/s  degraded= 0.0/s  fail= 0.0/s  success=100.0%  p50=52ms
```
</details>

### Before / after (measured, same trigger: +450ms on pricing for 60s)

| | Broken defaults | Fixed flags |
|---|---|---|
| Peak load on pricing | **80 req/s** (16x) | 7.2 req/s (1.4x), then **0.2/s** |
| Customer success during the fault | 0% | **100%** (degraded price) |
| Customer p50 during the fault | 3 to 12 s | 1 ms (fallback) |
| Customer success **2.5 min after the fault was removed** | **0 to 5%** | 100% |
| Time to recover after the fault was removed | **never** (until pricing was restarted) | **< 5 s** (next half-open probe) |

## Takeaways

- Retries multiply across layers. If N layers each retry R times, the bottom sees (R+1)^N times the load. Retry at one layer, with a budget.
- Timeouts should get shorter as you go down the stack. If the caller gives up first, all the work below it is wasted, and the retries add more on top.
- Immediate retries pile load onto a service that's already struggling. Use exponential backoff **with jitter**.
- A metastable failure outlives its trigger. If removing the cause doesn't fix things, look for load that sustains itself: retries, queues full of abandoned work, clients reconnecting.
- If a restart fixed it, it probably worked by shedding load. You still need to find out what was holding the system in the bad state.
- Unbounded (or huge) queues turn slowness into outages. A bounded queue with a fast `503` keeps latency inside your callers' timeouts.
- With a circuit breaker and a fallback, customers get slightly stale prices instead of errors, and the dependency gets room to recover.
- CPU is the wrong signal for this kind of failure. Pricing was at 99% *worker* utilization and ~0 CPU, so measure queue depth and queue wait.

## Clean up

```bash
kubectl delete namespace lab-10
```
