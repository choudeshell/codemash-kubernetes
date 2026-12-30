# X03: The Health Check That Took Everything Down

**Difficulty:** Extreme · **Time:** ~45 min · **Concepts:** readiness vs liveness semantics, dependency health checks, correlated failure, EndpointSlices, CrashLoopBackOff, restart stampede, graceful degradation, startupProbe

> **Signature:** the database blips, and every API pod goes `0/1` at the same moment. The Service has zero ready endpoints, so even routes that never touch the database return `connection refused`. With liveness on the same check, `RESTARTS` climbs in lockstep on every pod (1, 2, 3, then `CrashLoopBackOff`). When the database comes back, all pods start at once and hit it together: `peak_concurrent=30/30`, `rejected=15.5/s`.

## The story

`ledger-db` (invoices and meter reads) gets a 75-second failover during the month-end bill run. It's annoying, but it's expected and covered by the SLO. Invoice pages should fail for about a minute.

Instead, the whole billing portal goes down, including the tariff sheet, which is static data compiled into the API. The status page says "API: down," and the API team swears nothing changed. When the database comes back, the API stays down a bit longer. Then every pod restarts at once and hammers a database that has only just restarted and is still cold.

It comes down to a well-meant health check. Someone decided that "the API is healthy if it can reach its database," and then used that check for both probes.

## The system

```
                 10/s /tariffs   (no database needed)
 loadgen ──────▶ Service api ──▶ api x4 pods ──▶ ledger-db (1 pod)
                 10/s /invoice/<id> (needs db)       50ms/query, 4 cores, max 30 connections
                                                     after a restart: 5s WAL replay, then
                                                     40s cold cache (200ms/query)
```

The API has three health endpoints. Which one each probe uses is set in the Deployment, not in the code:

| Endpoint | What it checks |
|---|---|
| `/health` | Deep: runs a query against ledger-db (1s timeout). 503 if that fails. |
| `/ready` | Local: "I'm started and my cache is warm (or warmup has had 10s)." Never calls the db. |
| `/livez` | Trivial: "my HTTP loop is running." |

`app.yaml` (broken) wires both `readinessProbe` and `livenessProbe` to `/health`.

API flags:

| Flag | Broken | Fixed | Meaning |
|---|---|---|---|
| `DB_TIMEOUT_MS` | 3000 | 500 | Timeout for invoice queries. |
| `DEGRADE` | off | on | If the db fails, serve the cached copy of the invoice (`"stale": true`) instead of 503. |
| `WARMUP_PARALLEL` | 10 | 2 | On start, load 20 invoices into the cache, this many at a time. Retries every 2s until done. |
| `WARMUP_JITTER_SECONDS` | 0 | 5 | Random delay before each warmup attempt, so pods don't warm in lockstep. |

## Baseline

```bash
kubectl apply -f practice/extreme/x03-health-cascade/app.yaml
kubectl -n practice-x03 get pods -w                  # wait for 4 api pods 1/1, then Ctrl-C (~30s)
kubectl -n practice-x03 logs -f deploy/loadgen
```

```
loadgen  /tariffs ok=100.0%   /invoice ok=100.0% (stale= 0.0/s)   connection_refused= 0.0/s
```

> On first apply you may see a few seconds of `/invoice` errors and a warmup retry or two. ledger-db starts cold, and all 4 API pods warm against it at once. It's a small preview of what you're about to cause.

## Break it

Take the database away for 75 seconds, then bring it back:

```bash
kubectl -n practice-x03 scale deploy/ledger-db --replicas=0
# wait 75 seconds (watch the terminals below)
kubectl -n practice-x03 scale deploy/ledger-db --replicas=1
```

Before you scale down, have these running in separate terminals:

```bash
kubectl -n practice-x03 logs -f deploy/loadgen
kubectl -n practice-x03 get pods -w
kubectl -n practice-x03 get endpointslices -l kubernetes.io/service-name=api -w
```

## Investigate

1. Which loadgen route fails first? Which fails second? How long after the db went away?
2. `/tariffs` has nothing to do with the database. Why does it fail?
3. What does the `RESTARTS` column do? Are the pods restarting one by one, or together?
4. Once ledger-db is `1/1` again, how long until `/tariffs` recovers? What are the API pods doing in that gap?
5. What does ledger-db see in the first 10 seconds after it comes back?

```bash
kubectl -n practice-x03 describe pod -l app=api      # look at Liveness, Readiness, Last State, Restart Count
kubectl -n practice-x03 get events --sort-by=.lastTimestamp | grep -E "Unhealthy|Killing|BackOff"   # Windows: findstr "Unhealthy Killing BackOff"
kubectl -n practice-x03 describe endpointslices -l kubernetes.io/service-name=api
kubectl -n practice-x03 logs deploy/ledger-db --tail=20
kubectl -n practice-x03 logs -l app=api --prefix --tail=5
```

<details>
<summary>What you should find</summary>

In this capture, the database was down from 02:41:53 to 02:43:08, and ledger-db was Ready again at 02:43:18 (5s WAL replay).

**What customers see.** Invoices fail immediately, which is expected. About 15 seconds later, tariffs fail too:

```
02:41:53 loadgen  /tariffs ok=100.0%   /invoice ok=100.0%  connection_refused= 0.0/s
02:41:57 loadgen  /tariffs ok=100.0%   /invoice ok= 15.8%  connection_refused= 0.0/s
02:42:05 loadgen  /tariffs ok=100.0%   /invoice ok=  0.0%  connection_refused= 0.0/s
02:42:09 loadgen  /tariffs ok=  0.0%   /invoice ok=  0.0%  connection_refused= 1.0/s
   ... 80 seconds of nothing ...
02:43:25 loadgen  /tariffs ok=  0.0%   /invoice ok=  0.0%  connection_refused= 1.0/s
02:43:29 loadgen  /tariffs ok= 85.7%   /invoice ok= 64.3%  connection_refused= 0.0/s
02:43:33 loadgen  /tariffs ok=100.0%   /invoice ok=100.0%  connection_refused= 0.0/s
```

**The pods and the Service** (`get pods` and the EndpointSlice ready count, sampled every ~4s; `rN` = restart count):

```
02:41:58 api_ready_endpoints=4  db=[]  api=[1/1/Running/r0 1/1/Running/r0 1/1/Running/r0 1/1/Running/r0]
02:42:02 api_ready_endpoints=3  db=[]  api=[0/1/Running/r0 1/1/Running/r0 1/1/Running/r0 1/1/Running/r0]
02:42:06 api_ready_endpoints=0  db=[]  api=[0/1/Running/r0 0/1/Running/r0 0/1/Running/r0 0/1/Running/r0]
02:42:15 api_ready_endpoints=0  db=[]  api=[0/1/Running/r1 0/1/Running/r1 0/1/Running/r1 0/1/Running/r1]
02:42:32 api_ready_endpoints=0  db=[]  api=[0/1/Running/r2 0/1/Running/r2 0/1/Running/r2 0/1/Running/r2]
02:42:44 api_ready_endpoints=0  db=[]  api=[0/1/Running/r3 0/1/Running/r3 0/1/Running/r3 0/1/Running/r3]
02:43:01 api_ready_endpoints=0  db=[]  api=[0/1/CrashLoopBackOff/r3 0/1/CrashLoopBackOff/r3 0/1/CrashLoopBackOff/r3 0/1/CrashLoopBackOff/r3]
02:43:18 api_ready_endpoints=0  db=[1/1/Running]  api=[0/1/CrashLoopBackOff/r3 0/1/CrashLoopBackOff/r3 0/1/CrashLoopBackOff/r3 0/1/CrashLoopBackOff/r3]   <- db is back, API is not
02:43:23 api_ready_endpoints=0  db=[1/1/Running]  api=[0/1/CrashLoopBackOff/r3 0/1/CrashLoopBackOff/r3 0/1/Running/r4 0/1/CrashLoopBackOff/r3]
02:43:31 api_ready_endpoints=4  db=[1/1/Running]  api=[1/1/Running/r4 1/1/Running/r4 1/1/Running/r4 1/1/Running/r4]
```

- **Readiness:** all 4 pods fail their readiness check within the same ~4 seconds, because they share the same failing dependency. That leaves 0 ready endpoints. The Service has nothing to send traffic to, so kube-proxy rejects the connection and you get `connection refused`, even for `/tariffs`.
- **Liveness:** the kubelet sees `/health` fail 3 times, concludes the process is broken, and restarts it. It does this on all 4 pods, 4 times each, in lockstep. None of those restarts help, because restarting the API can't fix a database outage.
- **CrashLoopBackOff:** after repeated restarts the kubelet waits longer before each one (10s, 20s, 40s...). When ledger-db came back at 02:43:18, all 4 API pods were sitting in back-off and stayed down for another ~10s, so the API outage outlasted the database outage.

Events:

```
Warning  Unhealthy  pod/api-...-rrvkf  Liveness probe failed: Get "http://10.42.0.254:8080/health": context deadline exceeded
Warning  Unhealthy  pod/api-...-7sdfs  Liveness probe failed: HTTP probe failed with statuscode: 503
Normal   Killing    pod/api-...-rrvkf  Container api failed liveness probe, will be restarted
Normal   Killing    pod/api-...-sfb45  Container api failed liveness probe, will be restarted
Normal   Killing    pod/api-...-7sdfs  Container api failed liveness probe, will be restarted
Normal   Killing    pod/api-...-fc5qq  Container api failed liveness probe, will be restarted
```

**The restart stampede.** All 4 API pods came out of back-off within 3 seconds of each other and immediately warmed their caches (10 queries in parallel each) against a database that had just restarted with a cold cache:

```
02:43:14 ledger-db ready :8080 cores=4 query=50ms (cold for 40s: 200ms)
02:43:26 ledger-db  queries= 10.0/s  from_pods=1  peak_concurrent= 10/30  rejected=  0.0/s  query_p50=447ms   CACHE=COLD
02:43:28 ledger-db  queries= 36.5/s  from_pods=4  peak_concurrent= 30/30  rejected= 15.5/s  query_p50=597ms  query_max=1031ms  CACHE=COLD
02:43:30 ledger-db  queries= 16.5/s  from_pods=4  peak_concurrent= 30/30  rejected=  3.0/s  query_p50=1355ms query_max=1519ms  CACHE=COLD
02:43:34 ledger-db  queries= 13.0/s  from_pods=4  peak_concurrent= 29/30  rejected=  0.0/s  query_p50=1356ms  CACHE=COLD
02:43:38 ledger-db  queries= 10.0/s  from_pods=4  peak_concurrent=  3/30  rejected=  0.0/s  query_p50=216ms   CACHE=COLD
```

```
02:43:29 api[wvwjp] warmup attempt 1: 5/20 invoices loaded, retrying in 2s
02:43:30 api[llxc8] warmup attempt 1: 4/20 invoices loaded, retrying in 2s
02:43:33 api[wvwjp] cache warm after 2 attempt(s), 8s after start
```

The connection limit is maxed out, there are 15 rejections/s, and queries take 1.0 to 1.5s. That's ~7x slower than a cold query alone (200ms), ~25x slower than a warm one (50ms). The database survived here because 4 pods x 10 is only slightly above its 30-connection limit. With 40 pods it wouldn't.

**With a 30s outage instead of 75s** (we measured that too): `/tariffs` still went all the way to 0%, but for 26s rather than ~80s. There were 2 lockstep restarts per pod, no `CrashLoopBackOff` yet, and a similar burst on recovery (`30/30, rejected=7/s`). In another 30s run, that burst overloaded the database enough to fail the health checks again, so every pod restarted a third time and `/tariffs` dropped back to 0% for about 6 more seconds. The longer the dependency is down, the more restarts pile up and the longer back-off adds to the outage.
</details>

## Why it happens

**Readiness** answers the question "should this pod get traffic right now?" If the answer is "no" for every pod at once, Kubernetes does what you asked and removes every pod from the Service. A shared dependency makes all the pods fail together, so with a deep readiness check, a database outage takes the entire API out of service. Routes that don't need the database go down for no good reason.

**Liveness** answers a different question: "is this process broken in a way only a restart can fix?" A database outage doesn't qualify. Restarting the API does nothing for the database, throws away warm caches and connection pools, and adds `CrashLoopBackOff` delays after the database recovers.

**Correlation** is what makes it so much worse. Each pod behaves reasonably on its own, but all of them watch the same dependency with the same probe timings, so they fail together, restart together, back off together, and come back together. The "recovering" pods become a thundering herd that hits the dependency at its weakest moment (just restarted, cold cache, connection pool empty).

```
db outage 75s  →  API outage ~80s   (readiness: all endpoints removed)
               +  4 lockstep restarts x 4 pods (liveness)
               +  ~10s of CrashLoopBackOff after the db was back
               +  30/30 connections, 15 rejects/s at recovery (warmup stampede)
```

## Fix it

```bash
kubectl apply -f practice/extreme/x03-health-cascade/fixed.yaml
kubectl -n practice-x03 rollout status deploy/api
```

`fixed.yaml` changes the probes and four flags. The application code is the same:

```yaml
startupProbe:                      # warmup gets its own budget (up to 30s)
  httpGet: {path: /ready, port: http}
  periodSeconds: 2
  failureThreshold: 15
readinessProbe:                    # LOCAL only: am I up and initialised?
  httpGet: {path: /ready, port: http}
  periodSeconds: 5
livenessProbe:                     # trivial: is the process responsive at all?
  httpGet: {path: /livez, port: http}
  periodSeconds: 10
  timeoutSeconds: 2
  failureThreshold: 3
```

The graceful degradation happens in `api.py`, which fails fast or serves cached data per route instead of failing the whole pod:

```python
if path == "/tariffs":                                  # no database involved
    return self.reply(200, {"pod": POD, "tariffs": TARIFFS})
if path.startswith("/invoice/"):
    try:
        body = db_get(f"/invoice/{inv}", DB_TIMEOUT)    # 500ms in fixed.yaml, not 3s
        cache[inv] = body
        self.reply(200, {"pod": POD, "invoice": body})
    except Exception as e:
        if DEGRADE and inv in cache:                    # serve what we last saw
            self.reply(200, {"pod": POD, "invoice": cache[inv], "stale": True})
        else:                                           # fail THIS route, fast
            self.reply(503, {"pod": POD, "error": f"ledger unavailable: {e}"})
```

Run the same trigger (scale to 0, wait 75s, scale to 1).

<details>
<summary>What you should find</summary>

Database down from 02:53:15 to 02:54:30:

```
02:53:15 loadgen  /tariffs ok=100.0%   /invoice ok=100.0% (stale= 0.0/s)   connection_refused= 0.0/s
02:53:21 loadgen  /tariffs ok=100.0%   /invoice ok=100.0% (stale=10.0/s)   connection_refused= 0.0/s
02:53:51 loadgen  /tariffs ok=100.0%   /invoice ok=100.0% (stale=10.5/s)   connection_refused= 0.0/s
02:54:27 loadgen  /tariffs ok=100.0%   /invoice ok=100.0% (stale=10.5/s)   connection_refused= 0.0/s
02:54:39 loadgen  /tariffs ok=100.0%   /invoice ok=100.0% (stale= 3.5/s)   connection_refused= 0.0/s
02:54:45 loadgen  /tariffs ok=100.0%   /invoice ok=100.0% (stale= 0.0/s)   connection_refused= 0.0/s
```

```
02:53:28 api_ready_endpoints=4  db=[]  api=[1/1/Running/r0 1/1/Running/r0 1/1/Running/r0 1/1/Running/r0]
02:54:19 api_ready_endpoints=4  db=[]  api=[1/1/Running/r0 1/1/Running/r0 1/1/Running/r0 1/1/Running/r0]
02:54:45 api_ready_endpoints=4  db=[1/1/Running]  api=[1/1/Running/r0 ...]
```

All 4 endpoints stay Ready the whole time, with 0 restarts. Every invoice request was served from the in-process cache (`stale`), because by then the cache held all 40 invoice IDs the loadgen asks for. In our first fixed run (30s outage, colder cache) `/invoice` ran at 83 to 95%: the uncached IDs got a fast 503, while `/tariffs` stayed at 100%.

ledger-db on recovery sees normal traffic, with no herd:

```
02:54:36 ledger-db ready :8080 cores=4 query=50ms (cold for 40s: 200ms)
02:54:40 ledger-db  queries= 10.0/s  from_pods=4  peak_concurrent=  3/30  rejected=  0.0/s  query_p50=222ms  CACHE=COLD
```
</details>

### Before / after (measured, 75s ledger-db outage)

| | Broken (deep readiness + liveness) | Fixed |
|---|---|---|
| `/tariffs` (no db) success during the outage | **0%** for ~80s | **100%** |
| `/invoice` success during the outage | 0% | 100% served stale (83 to 95% in the 30s/colder-cache run) |
| Ready endpoints during the outage | **0 of 4** | 4 of 4 |
| API restarts | **4 per pod, all pods in lockstep**, then `CrashLoopBackOff` | 0 |
| Time from db Ready to API fully serving | ~13s (back-off + warmup) | 0s (never stopped) |
| ledger-db at recovery | **30/30 connections, 15.5 rejects/s**, queries 1.0 to 1.5s | 3 concurrent, 0 rejects, 220ms |

## Takeaways

- Readiness should answer "can I serve?" using only what the pod knows locally. Never make every pod's readiness depend on the same external thing. If a shared dependency fails, all pods go unready together and the Service disappears.
- Liveness should answer "am I wedged?" Keep it trivial and in-process. If it checks a dependency, every pod will restart whenever that dependency blips.
- Degrade per route rather than per pod. Return 503 (fast) or cached data only on the routes that need the dependency, and keep serving the rest.
- Think about how probes behave across all your pods, not just one. When they share the same probe, dependency, and timings, they'll fail, restart, and reconnect together.
- Expect a load spike during recovery. A dependency is weakest right after it comes back (cold cache, empty pools). Stagger and jitter warmups and reconnects. Use `startupProbe` to give warmup its own time budget so liveness doesn't have to be loose.
- `connection refused` to a ClusterIP means there are no ready endpoints. Check `get endpointslices` before you look at the app (see Lab 06).

## Clean up

```bash
kubectl delete namespace practice-x03
```
