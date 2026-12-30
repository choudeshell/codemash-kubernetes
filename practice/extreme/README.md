# Extreme Exercises

The exercises in this folder are about distributed-systems failures rather than misconfigurations: retry storms, stampedes, cascades, and poison messages. The pods can all be `Running` while the system as a whole is falling over. In each one, a few small services amplify, concentrate, or replay load until a small fault turns into an outage, and sometimes the outage lasts longer than the fault did.

X01 (the retry storm and circuit breaker) is now part of the main workshop as [Lab 10](../../labs/10-retry-storm/).

Every exercise was run end to end on the workshop cluster (k3d, k8s 1.34), and the logs and numbers in each README are real. Your numbers will depend on your laptop, but the curves should have the same shape.

| ID | Exercise | Signature | Concepts |
|---|---|---|---|
| [X02](x02-cache-stampede/) | The Cache That Expires All at Once | ~5s of errors every ~36s; the DB gets 24 identical queries at once from every pod while idle 85% of the time | **cache stampede / thundering herd**, synchronized TTLs, singleflight, stale-while-revalidate, TTL jitter |
| [X03](x03-health-cascade/) | The Health Check That Took Everything Down | DB blips → all pods 0/1 → 0 endpoints → DB-free routes refused; restarts climb in lockstep to CrashLoopBackOff; recovery hits the DB at 30/30 connections | readiness vs liveness, correlated failure, restart stampede, startupProbe, graceful degradation |
| [X04](x04-dns-ndots-amplification/) | One Lookup, Eight Queries | Intermittent `Try again` after exactly 5s; DNS server 75% NXDOMAIN at 8 queries per lookup, CPU-throttled, dropping packets | ndots/search path, A+AAAA, UDP drops under throttling, dnsConfig, FQDN trailing dot, caching |
| [X05](x05-sticky-connections/) | Four Pods, One Doing All the Work | HPA scales to 4 and reports 31%/40%; one pod pinned at its CPU limit, new pods at 1m and 0 quotes/s | kube-proxy per-connection balancing, keep-alive, HPA averaging, headless Services, client-side LB |
| [X06](x06-bulkhead/) | One Slow Dependency Starves Everything | Only PDFs are slow, yet `/invoice` drops to 0%; `pool busy=8/8 (pdf=8 invoice=0)`; liveness restarts a healthy pod | thread pools, **bulkheads**, client timeouts, Little's Law |
| [X07](x07-poison-message/) | The Poison Message | Same message id in every consumer's `logs --previous`, redelivery count climbing, all consumers CrashLoopBackOff, acked = 0 | at-least-once delivery, visibility timeout, head-of-line blocking, max attempts, **dead-letter queue** |
| [X08](x08-duplicate-charges/) | Duplicate Charges | Clients see failures while the ledger shows the same invoice charged 2–3×; `charged … but the caller already hung up` | timeout ordering, retrying non-idempotent writes, deadline propagation, **idempotency keys** |
| [X09](x09-rolling-schema/) | The Format Change That Only Breaks During the Rollout | Errors only mid-rollout; old consumers silently bill Wh as kWh (+894k kWh), still wrong after the rollout and after rollback | mixed versions, silent corruption, reconciliation, **expand/contract** |
| [X10](x10-reconnect-storm/) | The Reconnect Storm | After a routine restart, connected clients oscillate to 0, event loop stalls 14s, liveness restarts until CrashLoopBackOff | thundering herd on reconnect, metastable failure, **backoff with full jitter**, admission control |

## How to run an extreme exercise

Set aside about 45 minutes. These work best in pairs, with one person watching the logs while the other drives.

1. **Read "The system"** first. Every exercise is 2–4 small services plus a load generator, and it helps to know what calls what before you break it.
2. **Deploy and watch the baseline**: `kubectl apply -f practice/extreme/xNN-…/app.yaml`, then `kubectl logs -f` on the services named in the README. Write down the healthy numbers so you have something to compare against later.
3. **Pull the trigger** from "Break it" (a fault knob, a scale-down, a restart). Before you do, predict which number will move and by how much.
4. **Investigate** with the commands given. The services log a one-line summary every few seconds, so you can follow what's happening with `kubectl logs -f`, `kubectl top`, and `kubectl get pods -w`.
5. **Read "Why it happens"** and work through the math on paper before you look at the fix.
6. **Apply `fixed.yaml`**, pull the same trigger, and compare against your baseline.
7. **Clean up**: `kubectl delete namespace practice-xNN`

These exercises generate real CPU load, so if you're on a laptop, run them one at a time.
