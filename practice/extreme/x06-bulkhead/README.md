# X06: One Slow Dependency Starves Everything

**Difficulty:** Extreme · **Time:** ~45 min · **Concepts:** thread pools, bulkheads, client timeouts, head-of-line blocking, liveness probes that share the request pool, load shedding

> **Signature:** only the PDF renderer is slow, yet every route fails, including `/invoice`, which never touches PDFs. `billing-api` logs `pool busy=8/8 (pdf=8 invoice=0)` with a `queued=` count that keeps climbing. `/invoice` drops from 20 ok/s at 2 ms to 0 ok/s. Then the liveness probe, which waits in the same line, times out and the kubelet restarts a process that has nothing wrong with it, 4 times in 100 seconds.

## The story

It's the month-end bill run. Customer service, the portal, and the bill-run scheduler all use `billing-api`. Most calls are cheap invoice lookups (`/invoice`). A few download the invoice PDF (`/invoice/pdf`), and that route calls the `pdf-renderer` service.

At 09:00 the PDF renderer's font cache is evicted and every PDF takes 10 seconds to render. Slow PDFs on their own would be tolerable. But within five seconds invoice lookups stop working too, the portal shows "service unavailable", and `billing-api` goes into a restart loop. The on-call engineer sees `billing-api` restarting with liveness failures and starts looking for a memory leak in `billing-api`.

There's no leak to find. All eight of `billing-api`'s worker threads are sitting in a socket read, waiting for PDFs.

## The system

```
                       20 /invoice/s                 ┌──────────────────────────────┐
  billrun ───────────  2 /invoice/pdf/s ───────────▶ │ billing-api                  │
  (open loop,                                        │  ONE pool of 8 worker threads │
   5s client timeout)                                │  ┌─────────────────────────┐ │
                                                     │  │ /invoice      ~5ms CPU  │ │
  kubelet ── /healthz every 5s (2s timeout) ───────▶ │  │ /healthz      ~0ms      │ │
                                                     │  │ /invoice/pdf ──────────────────▶ pdf-renderer
                                                     │  └─────────────────────────┘ │      RENDER_MS (300 → 10000)
                                                     │  queued requests wait here   │
                                                     └──────────────────────────────┘
```

It's all plain Python in the `x06-code` ConfigMap. These are the settings you can change:

| Knob | Where | Broken value | What it does |
|---|---|---|---|
| `WORKERS` | billing-api | `8` | Size of the one thread pool every request needs (like Tomcat `maxThreads`, gunicorn sync workers, a fixed .NET/Java pool). |
| `PDF_TIMEOUT_MS` | billing-api | `0` (none) | How long a worker waits for pdf-renderer. `0` = forever (many HTTP clients' default). |
| `BULKHEAD_SLOTS` | billing-api | `0` (off) | Max workers that may be inside a pdf-renderer call at once. Extra PDF requests get an instant `503`. |
| `RENDER_MS` | pdf-renderer | `300` | Time to render a PDF. This is the one you'll change to cause the fault. |
| `INVOICE_RPS`, `PDF_RPS` | billrun | `20`, `2` | Open-loop load: requests keep arriving whatever the server does. |

## Baseline

```bash
kubectl apply -f practice/extreme/x06-bulkhead/app.yaml
kubectl -n practice-x06 rollout status deploy/billing-api
kubectl -n practice-x06 logs -f deploy/billing-api      # terminal 1
kubectl -n practice-x06 logs -f deploy/billrun          # terminal 2
```

After about 30 seconds, a healthy system looks like this:

```
pool busy=0/8 (pdf=0 invoice=0 health=0) queued=0    | /invoice ok= 20.0/s p95=     2ms | /pdf ok= 2.0/s timeout= 0.0/s shed= 0.0/s p95=   303ms | bulkhead=off pdf_timeout=none
billrun /invoice ok= 20.0/s failed=  0.0/s success=100.0% p95=    3ms | /pdf ok= 2.0/s 503= 0.0/s 504= 0.0/s timeout= 0.0/s
```

On average, PDFs need 2/s × 0.3 s = 0.6 workers and invoices need 20/s × 5 ms = 0.1, so eight workers looks like a 10x safety margin.

## Break it

Make the renderer slow and leave everything else alone:

```bash
kubectl -n practice-x06 set env deploy/pdf-renderer RENDER_MS=10000
```

Watch both terminals for two minutes. Also run `kubectl -n practice-x06 get pods -w` in a third terminal.

## Investigate

Write down your guesses first:

1. `/invoice` doesn't call pdf-renderer. What should happen to it?
2. How many workers do 2 PDFs/s at 10 s each need?

Then dig:

```bash
kubectl -n practice-x06 get pods                          # RESTARTS column
kubectl -n practice-x06 describe pod -l app=billing-api   # Last State, Events
kubectl -n practice-x06 get events --sort-by=.lastTimestamp
kubectl -n practice-x06 logs deploy/billing-api --previous
kubectl -n practice-x06 top pods                          # is billing-api CPU-bound?
```

Look at the `pool busy=` part of the log line. Which route is using the workers? What is `queued=` doing?

<details>
<summary>What you should find</summary>

Captured on the workshop cluster. The fault went on at 02:49:23.

**The clients.** Within 10 seconds, invoice lookups go from 100% to 0%. Every so often there's a short burst of success before it drops back to zero:

```
02:49:23 billrun /invoice ok= 20.2/s failed=  0.0/s success=100.0% p95=    4ms | /pdf ok= 2.0/s ...
02:49:33 billrun /invoice ok=  0.2/s failed=  0.0/s success=100.0% p95=    3ms | /pdf ok= 0.0/s 503= 0.0/s 504= 0.0/s timeout= 1.4/s
02:49:38 billrun /invoice ok=  0.0/s failed= 19.8/s success=  0.0% p95=    0ms | /pdf ok= 0.0/s 503= 0.0/s 504= 0.0/s timeout= 2.0/s
02:49:43 billrun /invoice ok=  0.0/s failed= 20.0/s success=  0.0% p95=    0ms | /pdf ok= 0.0/s 503= 0.0/s 504= 0.0/s timeout= 2.2/s
02:49:53 billrun /invoice ok= 11.6/s failed=  0.2/s success= 98.3% p95= 3103ms | ...      <- just after a restart
02:49:58 billrun /invoice ok=  0.0/s failed= 18.0/s success=  0.0% p95=    0ms | ...
02:50:18 billrun /invoice ok=  0.0/s failed= 18.2/s success=  0.0% p95=    0ms | ...
02:50:28 billrun /invoice ok=  7.6/s failed= 26.8/s success= 22.1% p95= 3092ms | ...      <- just after the next restart
02:50:38 billrun /invoice ok=  0.0/s failed= 18.0/s success=  0.0% p95=    0ms | ...
```

**The server.** All 8 workers are inside `/invoice/pdf` and none are on `/invoice`. The line of waiting requests grows by about 22 per second, because requests keep arriving and nothing leaves:

```
02:50:47 billing-api: workers=8 bulkhead=off pdf_timeout_ms=none
02:50:52 pool busy=8/8 (pdf=8 invoice=0 health=0) queued=72   | /invoice ok= 14.4/s p95=     6ms | /pdf ok= 0.0/s ...
02:50:57 pool busy=8/8 (pdf=8 invoice=0 health=0) queued=184  | /invoice ok=  0.0/s p95=     0ms | /pdf ok= 0.0/s ...
02:51:02 pool busy=8/8 (pdf=8 invoice=0 health=0) queued=208  | /invoice ok= 15.8/s p95=  8820ms | /pdf ok= 1.6/s timeout= 0.0/s shed= 0.0/s p95= 10010ms
```

The invoice math still takes 5 ms, so with `/invoice p95=8820ms`, the other 8.8 seconds went to waiting for a worker. The "ok" invoices at 02:51:02 were also answered after billrun's 5 s timeout, so the client never saw them and that work was wasted.

**The kubelet.** `/healthz` has to wait in the same line as everything else:

```
Warning  Unhealthy  pod/billing-api-...  Readiness probe failed: ... context deadline exceeded (Client.Timeout exceeded while awaiting headers)
Warning  Unhealthy  pod/billing-api-...  Liveness probe failed: ... context deadline exceeded (Client.Timeout exceeded while awaiting headers)
Normal   Killing    pod/billing-api-...  Container billing-api failed liveness probe, will be restarted

NAME                           READY   STATUS    RESTARTS      AGE
billing-api-9998f8bcb-v4kph    1/1     Running   4 (16s ago)   2m23s
```

That's 4 restarts in 100 seconds. Each one throws away the queue, so you get a few seconds of working invoices (the `success=98%` bursts above) until the 8 workers fill up with PDF calls and it happens again. `kubectl top` shows billing-api at only a few millicores, because it's waiting rather than doing work.
</details>

## Why it happens

Little's Law says that the number of workers a route occupies = arrival rate × time each request holds a worker.

| Route | Rate | Hold time | Workers needed |
|---|---|---|---|
| `/invoice` | 20/s | 5 ms | 0.1 |
| `/invoice/pdf` (healthy) | 2/s | 0.3 s | 0.6 |
| `/invoice/pdf` (renderer slow) | 2/s | **10 s** | **20** |

The pool has 8 workers and the PDF route needs 20, so within about 4 seconds it has taken all of them, and it keeps them. Every other request, including `/invoice` and the kubelet's `/healthz`, is stuck waiting. When a PDF call finally gives up its worker 10 seconds later, that worker goes straight to the next PDF in line.

Three things make this worse:

- **There's no client timeout.** With `timeout=None`, a worker waits as long as the renderer takes, so your slowest dependency decides how long workers are held.
- **Every route shares one pool.** The pool is first come, first served. It doesn't know that `/invoice` is cheap and important while `/invoice/pdf` is slow and optional.
- **The liveness probe runs through the same pool.** The kubelet concludes the process is dead and restarts it, which makes the outage worse, since in-flight work is lost and the pod cycles through not-ready.

The code that matters (`billing_api.py`):

```python
class PoolServer(HTTPServer):
    def __init__(self, *a):
        super().__init__(*a)
        self.pool = ThreadPoolExecutor(max_workers=WORKERS)      # ONE pool for every route
    def process_request(self, request, addr):
        self.pool.submit(self.work, request, addr, time.time())  # wait in line for a worker

def pdf(self):
    if pdf_slots and not pdf_slots.acquire(blocking=False):      # BULKHEAD_SLOTS > 0
        inc("pdf_shed")                                          # bulkhead full: fail fast,
        return self.reply(503, {"error": "pdf busy, retry later"})  # don't take a worker hostage
    try:
        timeout = PDF_TIMEOUT_MS / 1000 if PDF_TIMEOUT_MS else None   # None = block forever
        with urllib.request.urlopen(PDF_URL, timeout=timeout) as r:
            r.read()
        inc("pdf_ok"); self.reply(200, {"pdf": "INV-2026-10.pdf"})
    except Exception as e:
        inc("pdf_timeout"); self.reply(504, {"error": f"pdf-renderer: {e}"})
    finally:
        if pdf_slots: pdf_slots.release()
```

### "Just add a timeout" is not enough

Try the obvious fix by itself first, with the renderer still at 10 s:

```bash
kubectl -n practice-x06 set env deploy/billing-api PDF_TIMEOUT_MS=3000
```

At 2 PDFs/s, a 3 s timeout means 2 × 3 = 6 of the 8 workers are stuck on PDFs. That leaves enough for invoices, so it looks fixed:

```
02:51:48 pool busy=6/8 (pdf=6 invoice=0 health=0) queued=0    | /invoice ok= 20.0/s p95=     2ms | /pdf ok= 0.0/s timeout= 2.0/s ...
```

Now suppose the month-end reprint job raises PDF traffic from 2/s to 3/s (`kubectl -n practice-x06 set env deploy/billrun PDF_RPS=3`). That needs 9 workers, and the pool has 8:

```
02:53:02 pool busy=8/8 (pdf=8 invoice=0 health=0) queued=61   | /invoice ok= 21.4/s p95=  3790ms | /pdf ok= 0.0/s timeout= 3.2/s ...
billing-api-5dd4f4465c-wkwmd   0/1     Running   1 (26s ago)   115s
```

`/invoice` p95 climbs to 3.8 s and the liveness restarts come back. A timeout caps how long one call can hold a worker, but it doesn't cap how many workers the slow dependency can hold at once. You need to limit both.

## Fix it

```bash
kubectl apply -f practice/extreme/x06-bulkhead/fixed.yaml
kubectl -n practice-x06 rollout status deploy/billing-api
```

| | Broken | Fixed | Why |
|---|---|---|---|
| `BULKHEAD_SLOTS` | off | **2** | PDF calls may hold at most 2 of 8 workers. The 3rd concurrent PDF request gets an instant `503`, so it doesn't sit holding a worker. At least 6 workers always stay free for everything else. |
| `PDF_TIMEOUT_MS` | none | **3000** | A PDF call holds its slot for at most 3 s, under the client's 5 s timeout. |

For this check, pdf-renderer is still at 10 s and billrun is still sending 3 PDFs/s, which is the case that broke the timeout-only fix:

<details>
<summary>What you should find</summary>

```
02:53:59 pool busy=2/8 (pdf=2 invoice=0 health=0) queued=0    | /invoice ok= 20.0/s p95=     3ms | /pdf ok= 0.0/s timeout= 0.4/s shed= 2.6/s p95=  3004ms | bulkhead=2 slots pdf_timeout=3000
02:54:19 pool busy=2/8 (pdf=2 invoice=0 health=0) queued=0    | /invoice ok= 20.0/s p95=     3ms | /pdf ok= 0.0/s timeout= 0.4/s shed= 2.6/s p95=  3006ms | bulkhead=2 slots pdf_timeout=3000
02:54:18 billrun /invoice ok= 20.0/s failed=  0.0/s success=100.0% p95=    5ms | /pdf ok= 0.0/s 503= 2.4/s 504= 0.4/s timeout= 0.0/s

NAME                           READY   STATUS    RESTARTS   AGE
billing-api-7df9f799ff-42j5w   1/1     Running   0          62s
```

PDFs still fail, because the renderer is broken and nothing in billing-api can fix that. The difference is that most of them now fail quickly (`503` in about a millisecond) and the failure stays inside the PDF feature. Invoices and the liveness probe aren't affected.

When the renderer recovers (`set env deploy/pdf-renderer RENDER_MS=300`), PDFs start working again right away, because 0.6 workers fit easily inside 2 slots:

```
pool busy=0/8 (pdf=0 invoice=0 health=0) queued=0    | /invoice ok= 20.0/s p95=     2ms | /pdf ok= 2.0/s timeout= 0.0/s shed= 0.0/s p95=   304ms | bulkhead=2 slots pdf_timeout=3000
```
</details>

### Before / after (measured, renderer at 10 s)

| | No timeout, no bulkhead | Timeout only (3 s) | Bulkhead 2 + timeout 3 s |
|---|---|---|---|
| PDF load | 2/s | 2/s → **3/s** | 3/s |
| Workers held by PDF calls | 8/8 | 6/8 → **8/8** | **2/8** |
| `/invoice` success (client) | **0 to 25%** | 100% → 100% with p95 3.8 s | **100%** |
| `/invoice` p95 (client) | timeouts (> 5 s) | 4 ms → **3.8 s** | **5 ms** |
| billing-api restarts | **4 in 100 s** | 0 → **1 in 60 s** | **0** |

Your numbers will depend on your laptop and whatever else the cluster is running, but the overall pattern should be the same.

## Takeaways

- **Use Little's Law to size your pools.** Workers in use = rate × hold time, so a dependency that gets 30x slower needs 30x the workers, and it will take them from your other routes.
- **Isolate slow or optional dependencies.** Give each one its own bulkhead (a semaphore, a separate pool, a separate connection pool), sized so that when it's full, the rest of the service still has room.
- **When the bulkhead is full, fail fast.** An instant `503` is better than a request queued behind work that won't finish in time.
- **Every outbound call needs a timeout, shorter than your caller's.** The default in many clients is "forever."
- **Use a timeout and a bulkhead together.** The timeout limits duration and the bulkhead limits concurrency.
- **Keep liveness probes out of the request pool.** Otherwise overload turns into restarts, which throw away work and make the outage worse. Keep liveness cheap and independent of request handling (or of dependencies), and let readiness do the load-shedding.
- **Low CPU with high latency usually means the service is waiting on something.** Check pool usage and queue depth as well as `kubectl top`.

## Seen in the wild

This is one of the most common outages in service-oriented systems. A reporting, export, or third-party call (PDF generation, a tax or address-validation API, an email gateway) slows down, and the whole web tier stops answering, health checks included, so the orchestrator restarts healthy instances. It's why Hystrix popularized "bulkhead" thread pools, why Resilience4j and Polly ship bulkhead policies, and why the post-incident fix is usually "add a timeout and a separate pool for that client."

## Clean up

```bash
kubectl delete namespace practice-x06
```
