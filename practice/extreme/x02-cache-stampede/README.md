# X02: The Cache That Expires All at Once

**Difficulty:** Extreme · **Time:** ~45 min · **Concepts:** cache stampede / thundering herd, synchronized expiry, request coalescing (singleflight), stale-while-revalidate, TTL jitter, cold starts, rollout surge

> **Signature:** the service is fine for ~30 seconds, then every request fails for ~5 seconds, then it's fine again, and the cycle keeps repeating at a steady interval. The database is idle 85% of the time, yet its log shows bursts of 24 identical queries arriving in the same second, from every pod at once, where you'd expect 1 per pod.

## The story

During the bill run, the invoice generator asks `catalog` for the current tariff rates about 30 times a second. `catalog` caches the rate table for 30 seconds because computing it in `rates-db` is expensive (about 1 second of CPU).

The on-call engineer is looking at an error-rate graph shaped like a comb, with a spike every 36 seconds and nothing in between. The database team says the DB is "basically idle," and the catalog team says their cache hit rate is 98%. Both teams are right, but nobody has looked at what happens during the other 2%.

## The system

```
                   30 req/s                          on a cache miss
 loadgen ─────────────────────▶ catalog x3 pods  ─────────────────────▶ rates-db
 (2s client timeout)            8 request threads each                  1 query = 1s of work
                                30s cache, same TTL everywhere          4 cores, SHARED by all
                                                                        running queries
```

`rates-db` behaves like a CPU-bound database: queries share its 4 cores. One query alone takes 1s, 8 at once take ~2s each, and 24 at once take ~6s each. They all slow down together, so none of them finishes early.

`catalog` knobs (all in the same code, `catalog.py` in the `x02-code` ConfigMap):

| Knob | Broken | What it does |
|---|---|---|
| `TTL_SECONDS` | `30` | How long a loaded rate table is fresh. |
| `TTL_JITTER` | `0` | Randomize each TTL by ±this fraction. `0` = every pod uses exactly 30s. |
| `COALESCE` | `off` | `off`: every thread that misses queries the DB itself. `on`: one query per pod, the others wait for its answer (singleflight). |
| `STALE_WHILE_REVALIDATE` | `off` | `on`: after TTL, keep serving the old table while one background thread refreshes it. |
| `WARM_ON_START` | `off` | `on`: load the table before the pod reports Ready (pair with `readinessProbe: /ready`). |
| `WORKERS` | `8` | Request threads per pod. Also the max DB queries one pod can have in flight. |

## Baseline

```bash
kubectl apply -f practice/extreme/x02-cache-stampede/app.yaml
kubectl -n practice-x02 get pods                     # 3 catalog, 1 rates-db, 1 loadgen
kubectl -n practice-x02 logs -f deploy/loadgen       # one line every 2s
```

You don't need to trigger anything for the first half, because the broken config does it on its own. Watch the loadgen for about 90 seconds. Most of the time it looks healthy:

```
loadgen  ok= 30.0/s  fail=  0.0/s  success=100.0%  p50=1ms  p99=3ms  max=3ms
```

## Break it

1. **Watch it happen.** Keep `kubectl -n practice-x02 logs -f deploy/loadgen` running and wait for a spike (it takes up to ~36s).
2. **"Node reboot":** every catalog pod restarts at the same moment with an empty cache:
   ```bash
   kubectl -n practice-x02 delete pod -l app=catalog
   ```
3. **Rolling restart** (a normal deploy):
   ```bash
   kubectl -n practice-x02 rollout restart deploy/catalog
   ```
   Compare what the database sees in #2 vs #3.

## Investigate

```bash
kubectl -n practice-x02 logs -f deploy/loadgen                       # the user's view
kubectl -n practice-x02 logs -f deploy/rates-db                      # how many queries arrive, and when
kubectl -n practice-x02 logs -f -l app=catalog --prefix              # per pod: hit / miss / db_calls / cache_age
kubectl -n practice-x02 exec deploy/rates-db -- wget -qO- http://127.0.0.1:8080/stats
kubectl -n practice-x02 top pods
```

Questions to answer:
- How often do the spikes come? Why isn't it exactly 30s?
- In the rates-db log, how many queries arrive per spike? How many pods do they come from? What did you expect?
- In the catalog log, look at `cache_age` on all three pods right before a spike. What do you notice?
- What is `query_p50` during a spike, compared with the 1s a query takes alone?

<details>
<summary>What you should find</summary>

**The error spikes.** Every ~36 seconds you get about 5 seconds of failures (one `#` per failed request/s):

```
02:52:37 loadgen  ok= 30.0/s  fail=  0.0/s  success=100.0%  p50=1ms  p99=2ms  max=2ms
02:52:39 loadgen  ok= 16.0/s  fail=  0.0/s  success=100.0%  p50=0ms  p99=1ms  max=1ms
02:52:41 loadgen  ok=  0.0/s  fail= 14.0/s  success=  0.0%  p50=2002ms  p99=2004ms  max=2004ms  ##############
02:52:43 loadgen  ok= 10.0/s  fail= 28.5/s  success= 26.0%  p50=2002ms  p99=2004ms  max=2004ms  ############################
02:52:45 loadgen  ok= 40.0/s  fail= 11.0/s  success= 78.4%  p50=407ms  p99=2003ms  max=2003ms  ###########
02:52:47 loadgen  ok= 30.5/s  fail=  0.0/s  success=100.0%  p50=1ms  p99=2ms  max=2ms
...
02:53:15 loadgen  ok= 17.5/s  fail=  0.0/s  success=100.0%  p50=1ms  p99=2ms  max=2ms
02:53:17 loadgen  ok=  0.0/s  fail= 12.5/s  success=  0.0%  p50=2002ms  p99=2003ms  max=2003ms  ############
02:53:19 loadgen  ok=  9.0/s  fail= 29.0/s  success= 23.7%  p50=2002ms  p99=2004ms  max=2004ms  #############################
02:53:21 loadgen  ok= 42.0/s  fail= 10.0/s  success= 80.8%  p50=449ms  p99=2003ms  max=2006ms  ##########
```

That's about 107 failed lookups per cycle (53.5/s for 2s windows), or ~10% of all traffic, from a cache with a 98% hit rate.

**The database's side.** At the same moment, it gets a whole burst of queries at once:

```
02:52:36 rates-db  new_queries=  0  from_pods=0  peak_concurrent=  0  active_now=  0  query_p50=0ms  query_max=0ms
02:52:38 rates-db  new_queries= 20  from_pods=3  peak_concurrent= 20  active_now= 20  ...   <-- 20 concurrent queries on 4 cores
02:52:40 rates-db  new_queries=  4  from_pods=1  peak_concurrent= 24  active_now= 24  ...   <-- 24 concurrent queries on 4 cores
02:52:42 rates-db  new_queries=  0  from_pods=0  peak_concurrent=  0  active_now= 23  query_p50=4754ms  query_max=4754ms
02:52:44 rates-db  new_queries=  0  from_pods=0  peak_concurrent=  0  active_now=  0  query_p50=5503ms  query_max=5606ms
02:52:46 rates-db  new_queries=  0  from_pods=0  ...
```

The 24 comes from 3 pods x 8 threads. Every request thread in every pod missed at the same moment and went to the database for the same rate table. Each query took **5.5s** instead of 1s, because 24 queries were sharing 4 cores. A pod's cache also stays empty until its first query finishes, so every request in those 5.5 seconds also missed and waited. The 2s client timeout turns that wait into errors.

One catalog pod during a spike:

```
catalog[btvvg]  rps= 11.2  hit= 11.2  miss=  0.0  ...  db_calls= 0.0/s  errors= 0.0  p50=0ms  max=0ms     cache_age=27s
catalog[btvvg]  rps=  5.8  hit=  5.8  miss=  1.6  ...  db_calls= 1.6/s  errors= 0.0  p50=0ms  max=0ms     cache_age=32s
catalog[btvvg]  rps= 16.4  hit= 14.8  miss=  0.0  ...  db_calls= 0.0/s  errors= 0.0  p50=1158ms max=5538ms cache_age=0s
```

`miss=1.6/s` over a 5s window = 8 misses, which is all 8 threads. `cache_age` is also nearly the same on all three pods (22s, 22s, 21s in our capture).

**Why the pods stay in lockstep.** They started together, so they loaded their caches together, and those caches expire together. The stampede then puts them back in sync, because every pod's refill lands when the shared, overloaded database finishes, which is the same moment for everyone. That's also why the period is TTL + refill time (30s + ~6s = 36s) rather than 30s.

This only holds for pods whose refills overlap. After a fresh `apply`, the pods can start a few seconds apart, and in some runs one pod drifted away from the other two, giving a herd of 8 and a herd of 16 instead of one of 24. If you see that, trigger 2 lines them all up again.

**Trigger 2, `delete pod` (everyone cold at once):** this looks the same as a TTL expiry, because a new pod's cache is empty and it gets traffic immediately:

```
02:52:02 rates-db  new_queries= 24  from_pods=3  peak_concurrent= 24  active_now= 24     <-- 24 concurrent queries on 4 cores
02:52:05 loadgen  ok=  0.0/s  fail= 29.0/s  success=  0.0%  p50=2003ms  p99=3064ms  max=3064ms  #############################
02:52:07 loadgen  ok=  7.5/s  fail= 30.0/s  success= 20.0%  p50=2002ms  p99=2004ms  max=2004ms  ##############################
```

**Trigger 3, `rollout restart` (one cold pod at a time):** the default `maxSurge: 25%` on 3 replicas rounds up to 1 extra pod, and `maxUnavailable: 25%` rounds down to 0. So the pods are replaced one at a time, and each cold pod causes its own small stampede of 8 queries:

```
02:53:28 rates-db  new_queries=  6  from_pods=1  peak_concurrent=  6  ...
02:53:30 rates-db  new_queries=  2  from_pods=1  peak_concurrent=  8  ...  query_p50=1589ms
02:53:32 rates-db  new_queries=  8  from_pods=1  peak_concurrent=  8  ...
02:53:36 rates-db  new_queries=  8  from_pods=1  peak_concurrent=  8  ...
02:53:27 loadgen  ok= 30.0/s  fail=  3.0/s  success= 90.9%  p50=1ms  p99=2003ms
```

With smaller herds, queries take ~2s instead of 6s and there are only a handful of errors. The rollout also staggered the pods by a few seconds each, so they now expire separately, giving you three herds of 8 instead of one herd of 24. Latency still spikes to ~1.8s every ~10s, just under the client timeout. In effect, the rollout added jitter by accident. You can't rely on that, because the next node drain, scale-from-zero, or `delete pod` puts them back in lockstep.
</details>

## Why it happens

A cache only turns N requests into 1 database query while the entry is fresh. Once it expires, the cache does nothing to help, and every request in flight until the first refill completes goes to the database:

```
queries per expiry (no coalescing) = pods x min(threads, arrival_rate x refill_time)
                                   = 3 x min(8, 10/s x ~6s) = 3 x 8 = 24
```

It also feeds itself: more concurrent queries → each query is slower → the refill takes longer → more requests miss → more queries (capped here only by the 8 threads per pod). A database that does 1 query in 1s does 24 in 6s, and all 24 of them compute the same answer.

Three things make it periodic and synchronized:
1. **Identical TTLs.** Every pod uses exactly 30s.
2. **Identical start times.** The pods were created together (apply, node reboot, scale-up, delete).
3. **The stampede itself re-synchronizes them.** Every pod finishes its refill when the shared DB finishes, which is the same moment for everyone.

## Fix it

```bash
kubectl apply -f practice/extreme/x02-cache-stampede/fixed.yaml
kubectl -n practice-x02 rollout status deploy/catalog
```

`fixed.yaml` changes flags, plus the readiness probe and the rollout strategy:

| Change | What it does |
|---|---|
| `COALESCE=on` | Singleflight: one DB query per pod per refill. The other 7 threads wait for that answer instead of asking again, which takes you from 24 → 3 queries. |
| `STALE_WHILE_REVALIDATE=on` | When the entry expires, keep serving the old table and refresh in the background, so no request has to wait. Serving a 31-second-old tariff table is fine, and much better than a 2-second timeout. |
| `TTL_JITTER=0.2` | Each refill picks a TTL between 24s and 36s, so the pods drift apart and stay apart. |
| `WARM_ON_START=on` + `readinessProbe: /ready` | A new pod loads the table before it's added to the Service, so a cold pod never sees traffic. |
| `maxSurge: 1, maxUnavailable: 0` | This just makes the behavior explicit: one new (warming) pod at a time, never fewer than 3 warm pods serving. |

The singleflight in `catalog.py`:

```python
class SingleFlight:
    """Many threads ask, one thread queries. The rest wait for its answer."""
    def do(self, fn):
        with self.lock:
            call, leader = self.call, self.call is None
            if leader:
                call = self.call = {"done": threading.Event(), "val": None, "err": None}
        if not leader:                       # someone is already asking the DB
            call["done"].wait()              # ...so wait for their answer
            if call["err"]: raise call["err"]
            return call["val"]
        try:
            call["val"] = fn(); return call["val"]   # we are the one thread that queries
        except Exception as e:
            call["err"] = e; raise
        finally:
            with self.lock: self.call = None
            call["done"].set()               # wake everyone who waited
```

And the cache read path with stale-while-revalidate:

```python
def get_rates():
    if cache["val"] is not None and now < cache["expires"]:
        return cache["val"]                                   # fresh hit
    if SWR and cache["val"] is not None:
        if not flight.busy():                                 # one background refresh
            threading.Thread(target=lambda: flight.do(load_from_db), daemon=True).start()
        return cache["val"]                                   # serve stale NOW
    return flight.do(load_from_db) if COALESCE else load_from_db()   # true miss
```

Re-run both triggers (`delete pod -l app=catalog` and `rollout restart deploy/catalog`) and watch rates-db.

<details>
<summary>What you should find</summary>

With all the fixes in place, rates-db only ever sees one query at a time:

```
02:32:22 rates-db  new_queries=  1  from_pods=1  peak_concurrent=  1  active_now=  0  query_p50=1027ms  query_max=1027ms
02:32:40 rates-db  new_queries=  1  from_pods=1  peak_concurrent=  1  active_now=  0  query_p50=1024ms  query_max=1024ms
02:32:48 rates-db  new_queries=  1  from_pods=1  peak_concurrent=  1  active_now=  0  query_p50=1024ms  query_max=1024ms
02:32:58 rates-db  new_queries=  1  from_pods=1  peak_concurrent=  1  active_now=  0  query_p50=1021ms  query_max=1021ms
```

The refreshes are now spread out (18s, 8s, 10s apart, thanks to jitter) instead of arriving in a herd every 36s. Catalog serves stale for a second while the refresh runs:

```
catalog[whqbd]  rps= 10.2  hit=  7.8  miss=  0.0  stale=  2.4  coalesced= 0.0  db_calls= 0.2/s  errors= 0.0  p50=0ms  max=0ms  cache_age=1s
```

On a rolling restart, each new pod warms (1 query, 1s) and only then becomes Ready:

```
catalog[k5lbv] ttl=30.0s jitter=0.2 coalesce=True stale_while_revalidate=True warm_on_start=True workers=8
catalog[k5lbv] cache warm
catalog[k5lbv]  rps=  5.0  hit=  5.0  miss=  0.0  stale=  0.0  ...  errors= 0.0  p50=0ms  max=0ms  cache_age=3s
```

**Isolating `COALESCE=on` alone** (`kubectl -n practice-x02 set env deploy/catalog COALESCE=on` on the broken config, then `delete pod -l app=catalog` to line the pods up): the herd shrinks from 24 to 3 (one per pod), queries take ~1.06s, and the only symptom left is a ~1.1s latency blip per refresh, with no errors:

```
02:56:44 rates-db  new_queries=  1  from_pods=1  peak_concurrent=  1  ...  query_p50=1083ms
02:56:46 rates-db  new_queries=  2  from_pods=2  peak_concurrent=  2  ...  query_p50=1057ms
02:56:45 loadgen  ok= 30.0/s  fail=  0.0/s  success=100.0%  p50=3ms  p99=1087ms  max=1087ms
catalog[9p6t4]  rps= 10.0  hit=  8.4  miss=  1.6  stale=  0.0  coalesced= 1.4  db_calls= 0.2/s  errors= 0.0  max=1085ms
```

`miss=1.6, coalesced=1.4, db_calls=0.2` means that 8 threads missed, and 7 of them waited on the 1 that queried.
</details>

### Before / after (measured)

| | Broken | `COALESCE=on` only | Full fix |
|---|---|---|---|
| DB queries per expiry (3 pods) | **24** at once | 3 | 1 (pods spread out by jitter) |
| DB query time during refresh | **4.7 to 5.6 s** | ~1.06 s | ~1.02 s |
| Failed lookups per cycle | **~107** (~5s at 0 to 25% success) | 0 | **0** |
| p99 during a refresh | 2,004 ms (timeouts) | ~1,090 ms | **< 5 ms** (stale served) |
| Everyone cold at once (`delete pod`) | 24 queries, ~6s of near-total failure | peak 9 (overlapped the `set env` rollout), 1 failure | **3 queries**; ~4s of errors anyway, because you deleted every Ready pod (see note) |
| `rollout restart` | 3 bursts of 8, a few errors, herd stays split until the next resync | not measured | 3 single queries, 0 errors |

> **Note on `delete pod` with the fix.** The database is fine (3 queries, one per pod), but we still measured ~4 seconds of errors, because `kubectl delete pod -l app=catalog` removes all the Ready pods at once. Warming before Ready can't help when there's no Ready pod to fall back on. A real node drain uses the eviction API, which respects a `PodDisruptionBudget` (`minAvailable: 2`), but `kubectl delete` ignores PDBs.

## Takeaways

- A cache is at its most dangerous when an entry expires. For every hot key, ask "what happens when this key expires under load?"
- Pods with identical TTLs and identical start times expire together, and a stampede puts them back in sync if they drift. Adding jitter fixes that.
- Coalesce concurrent misses (singleflight / request collapsing), so the 2nd through Nth callers wait for the 1st instead of repeating its work.
- Serve stale data while revalidating when slightly old data is acceptable (rates, catalogs, config, feature flags). It turns a refresh from a user-facing wait into a background task.
- A cold pod is a burst of cache misses waiting to happen. Warm it before it's Ready (readiness gate), and keep `maxSurge` small so a deploy doesn't add N cold pods at once.
- A database can be idle 85% of the time and still be the bottleneck. Averages hide bursts, so look at peak concurrency as well as mean QPS.

## Clean up

```bash
kubectl delete namespace practice-x02
```
