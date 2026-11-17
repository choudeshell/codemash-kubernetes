# X05: Four Pods, One Doing All the Work

**Difficulty:** Extreme · **Time:** ~45 min · **Concepts:** kube-proxy per-connection balancing, HTTP keep-alive, HPA averaging, CPU throttling, headless Services, client-side load balancing, L7 proxies

> **Signature:** the HPA scales `tariff-calc` from 1 to 4 replicas and then reports a calm `cpu: 31%/40%`. `kubectl top pods` shows **one pod pinned at its 250m CPU limit and three at 1m**. The new pods log `0.0 quotes/s`. Throughput and latency are exactly what they were with one replica. The Service, EndpointSlice, and readiness are all fine.

## The story

Overnight, one `tariff-calc` pod handles the trickle of rate quotes. At midnight on the 1st, the month-end bill run starts: `invoice-renderer` turns every meter's usage into an invoice, calling `tariff-calc` once per line item (time-of-use energy, demand ratchet, riders, taxes).

The platform team did everything right: CPU requests, a CPU limit, an HPA, readiness probes. The HPA fires within 30 seconds and adds three pods. Twenty minutes later the bill run is still crawling, the dashboards say average CPU is 31%, and someone is about to raise `maxReplicas` to 20. It wouldn't help either.

## The system

```
                                            ┌─▶ tariff-calc pod 1   (250m limit, ~23 quotes/s max)
 ┌──────────────────┐  8 keep-alive  ┌──────┴──┐
 │ invoice-renderer │───────────────▶│ Service │─▶ tariff-calc pod 2   (added by HPA)
 │ 8 workers        │  connections   │ClusterIP│─▶ tariff-calc pod 3   (added by HPA)
 └──────────────────┘                └─────────┘─▶ tariff-calc pod 4   (added by HPA)
                                    kube-proxy picks a pod
                                    once per CONNECTION
```

- **tariff-calc**: a CPU-bound quote calculator (pure Python loop). `requests.cpu: 200m`, `limits.cpu: 250m`. Every pod logs `quotes/s` and the number of keep-alive connections serving it every 5s, and serves `GET /stats` as JSON.
- **invoice-renderer**: 8 worker threads, each holding one `http.client.HTTPConnection` and sending quotes back to back. That's how every pooled HTTP client behaves (Java/OkHttp, .NET `HttpClient`, Go `net/http`, Python `requests.Session`). Knobs (env vars):
  - `CONNECTIONS`: number of workers, one connection each
  - `MAX_REQUESTS_PER_CONN`: 0 = reuse a connection forever; N = close it after N requests and open a new one
  - `BALANCE_MODE`: `service` (connect to the ClusterIP) or `client-rr` (resolve a headless Service, round-robin over pod IPs)
  - `TARIFF_HOST`, `RESOLVE_EVERY_SECONDS`
- **hpa.yaml**: min 1, max 4, target 40% of the 200m request.

The part of `renderer.py` that matters:

```python
MAX_REQ = int(os.environ.get("MAX_REQUESTS_PER_CONN", "0"))   # 0 = keep a connection forever

def worker_service(n):
    conn, used = None, 0
    while True:
        if conn is None:
            conn, used = http.client.HTTPConnection(HOST, PORT), 0   # TCP connect -> kube-proxy picks a pod
        conn.request("GET", "/quote")                                # every later request: same pod
        conn.getresponse().read(); used += 1
        if MAX_REQ and used >= MAX_REQ:      # retire it; the next connect gets a fresh pick
            conn.close(); conn = None
```

## Baseline

```bash
kubectl apply -f practice/extreme/x05-sticky-connections/app.yaml
kubectl -n practice-x05 rollout status deploy/tariff-calc
kubectl apply -f practice/extreme/x05-sticky-connections/load.yaml
kubectl -n practice-x05 logs deploy/invoice-renderer -f        # Ctrl-C after a few lines
kubectl -n practice-x05 top pods                               # give metrics-server ~30s
```

```
[invoice-renderer] 5s:  23.6 quotes/s p50 296ms p99 940ms | new conns 0 errors 0 | per pod/s: qk6wr 23.6
[invoice-renderer] 5s:  22.8 quotes/s p50 338ms p99 801ms | new conns 0 errors 0 | per pod/s: qk6wr 22.8

NAME                                CPU(cores)   MEMORY(bytes)
invoice-renderer-775999d7c7-zpt4z   4m           10Mi
tariff-calc-6bb85ddd64-qk6wr        251m         12Mi
```

`new conns 0`: after startup, the renderer never opens another connection.

One pod, at its limit. The bill run needs more pods. Give it some.

## Break it

```bash
kubectl apply -f practice/extreme/x05-sticky-connections/hpa.yaml
kubectl -n practice-x05 get hpa -w                             # Ctrl-C once REPLICAS = 4 and TARGETS settles
```

> No HPA in your cluster, or it shows `<unknown>`? Do it by hand, the result is identical: `kubectl -n practice-x05 scale deploy/tariff-calc --replicas=4`

## Investigate

```bash
# 1. Did the scale-out happen? Is the Service routing to all of them?
kubectl -n practice-x05 get pods -o wide
kubectl -n practice-x05 get endpointslices -l kubernetes.io/service-name=tariff-calc

# 2. Where is the CPU going?
kubectl -n practice-x05 top pods

# 3. Each pod's own view (one line per pod). Compare quotes/s and connections.
kubectl -n practice-x05 logs -l app=tariff-calc --tail=1 --prefix

# 4. The client's view: throughput, latency, and which pod answered.
kubectl -n practice-x05 logs deploy/invoice-renderer --tail=4

# 5. What does the HPA think?
kubectl -n practice-x05 get hpa
kubectl -n practice-x05 describe hpa tariff-calc

# 6. Same numbers as JSON, straight from a pod through the API server:
kubectl -n practice-x05 get pods -l app=tariff-calc
kubectl get --raw /api/v1/namespaces/practice-x05/pods/<pod-name>:8080/proxy/stats
```

<details>
<summary>What you should find</summary>

HPA, 15s apart. Scale-out within 30s, then it settles:

```
NAME          REFERENCE                TARGETS         MINPODS   MAXPODS   REPLICAS   AGE
tariff-calc   Deployment/tariff-calc   cpu: 125%/40%   1         4         1          15s
tariff-calc   Deployment/tariff-calc   cpu: 125%/40%   1         4         4          30s
tariff-calc   Deployment/tariff-calc   cpu: 31%/40%    1         4         4          45s
tariff-calc   Deployment/tariff-calc   cpu: 31%/40%    1         4         4          105s
```

```
AbleToScale     True    ReadyForNewScale    recommended size matches current size
ScalingLimited  False   DesiredWithinRange  the desired count is within the acceptable range
Normal  SuccessfulRescale  90s   horizontal-pod-autoscaler  New size: 4; reason: cpu resource utilization (percentage of request) above target

NAME                ADDRESSTYPE   PORTS   ENDPOINTS                                      AGE
tariff-calc-d4ft2   IPv4          8080    10.42.0.23,10.42.0.34,10.42.0.35 + 1 more...   2m37s
```

```
NAME                                CPU(cores)   MEMORY(bytes)
invoice-renderer-775999d7c7-zpt4z   5m           10Mi
tariff-calc-6bb85ddd64-9gswb        1m           11Mi
tariff-calc-6bb85ddd64-qk6wr        251m         12Mi
tariff-calc-6bb85ddd64-rl6n8        1m           11Mi
tariff-calc-6bb85ddd64-s2nvx        1m           11Mi
```

```
[pod/tariff-calc-6bb85ddd64-9gswb/calc] [tariff-calc tariff-calc-6bb85ddd64-9gswb] 5s:   0.0 quotes/s | keep-alive conns serving quotes: 0 | avg 0ms per quote
[pod/tariff-calc-6bb85ddd64-qk6wr/calc] [tariff-calc tariff-calc-6bb85ddd64-qk6wr] 5s:  25.4 quotes/s | keep-alive conns serving quotes: 8 | avg 162ms per quote
[pod/tariff-calc-6bb85ddd64-rl6n8/calc] [tariff-calc tariff-calc-6bb85ddd64-rl6n8] 5s:   0.0 quotes/s | keep-alive conns serving quotes: 0 | avg 0ms per quote
[pod/tariff-calc-6bb85ddd64-s2nvx/calc] [tariff-calc tariff-calc-6bb85ddd64-s2nvx] 5s:   0.0 quotes/s | keep-alive conns serving quotes: 0 | avg 0ms per quote

[invoice-renderer] 5s:  24.2 quotes/s p50 300ms p99 767ms | new conns 0 errors 0 | per pod/s: qk6wr 24.2

{"pod": "tariff-calc-6bb85ddd64-rl6n8", "quotes_per_sec": 0.0, "client_conns": 0, "avg_ms": 0, "quotes_total": 0}
```

(`avg 162ms per quote` on the busy pod is mostly CPU throttling: a quote needs ~15ms of CPU, but 8 of them share a 250m slice.)

**Everything Kubernetes owns is healthy.** Four pods, all Ready, four endpoints in the slice. The HPA did its job.

**The work didn't move.** The original pod still has all **8** connections and is at its 250m limit. The three new pods have **0** connections and **0.0 quotes/s**. The client's throughput (~23 quotes/s) and p50 latency (~300ms) are unchanged from one replica.

**The HPA is satisfied, and it's wrong.** It averages: (125% + 0% + 0% + 0%) / 4 ≈ 31%, under the 40% target. It sees no reason to do anything else. Raising `maxReplicas` to 20 would change nothing, and forcing more replicas would only add more idle pods.
</details>

## Why it happens

**A ClusterIP is not a load balancer for requests. It's a load balancer for connections.** kube-proxy (iptables, IPVS, or nftables mode) programs the kernel to rewrite the destination of a *new* TCP connection to a randomly chosen endpoint. conntrack remembers that choice, and every packet on that connection goes to the same pod for as long as the connection lives. Nothing above layer 4 is involved: kube-proxy never sees an HTTP request.

```
connections opened while 1 pod existed:   8  -> all 8 on pod 1
pods added later:                         3  -> receive only NEW connections
new connections opened by the client:     0  (keep-alive reuses forever)
=> new pods get 0% of the traffic, forever
```

The HPA makes it look worse. Utilization is averaged across pods, so one pod at 125% of its request and three at 0% reads as 31%: "healthy." A pinned pod *inside* a healthy-looking average is the thing to look for.

**Why "it works after a redeploy."** Restart the client (`kubectl -n practice-x05 rollout restart deploy/invoice-renderer`) and its 8 new connections get spread randomly over 4 pods. Problem solved... until the next scale-out, when the new pods are idle again. Random placement isn't even balanced: 8 connections over 4 pods typically lands as something like 4/2/1/1. Measured: after a restart the 8 connections landed **4 / 3 / 1 / 0**, and the pod that got 0 was the *original* one:

```
[pod/tariff-calc-6bb85ddd64-9gswb/calc] ... 27.6 quotes/s | keep-alive conns serving quotes: 4
[pod/tariff-calc-6bb85ddd64-qk6wr/calc] ...  0.0 quotes/s | keep-alive conns serving quotes: 0
[pod/tariff-calc-6bb85ddd64-rl6n8/calc] ... 20.0 quotes/s | keep-alive conns serving quotes: 1
[pod/tariff-calc-6bb85ddd64-s2nvx/calc] ... 27.6 quotes/s | keep-alive conns serving quotes: 3
[invoice-renderer] 5s:  74.4 quotes/s p50 101ms p99 251ms | new conns 0 errors 0 | per pod/s: 9gswb 27.2, rl6n8 20.0, s2nvx 27.2
```

**Why it's common:** connection pools (JDBC, HTTP clients), gRPC (one HTTP/2 connection carries every request, by design), message-queue consumers, WebSockets, database proxies. Anything long-lived pins traffic to whatever pod existed when the connection opened.

## Fix it

**Fix A: retire connections.** Close each connection after N requests so the client keeps re-rolling kube-proxy's dice. Many servers do this from the other side (`Connection: close` after N requests, nginx `keepalive_requests`, Envoy `max_requests_per_connection`, gRPC `MAX_CONNECTION_AGE`).

```bash
kubectl -n practice-x05 set env deploy/invoice-renderer MAX_REQUESTS_PER_CONN=50
```

```
[invoice-renderer] 5s:  87.0 quotes/s p50 92ms p99 201ms | new conns 10 errors 0 | per pod/s: 9gswb 11.0, qk6wr 26.6, rl6n8 22.4, s2nvx 27.0
[invoice-renderer] 5s:  86.8 quotes/s p50 69ms p99 251ms | new conns 7 errors 0 | per pod/s: 9gswb 18.6, qk6wr 27.2, rl6n8 14.2, s2nvx 26.8
[invoice-renderer] 5s:  70.8 quotes/s p50 99ms p99 296ms | new conns 8 errors 0 | per pod/s: 9gswb 1.4, qk6wr 27.0, rl6n8 26.2, s2nvx 16.4

NAME                                CPU(cores)   MEMORY(bytes)
tariff-calc-6bb85ddd64-9gswb        152m         12Mi
tariff-calc-6bb85ddd64-qk6wr        215m         13Mi
tariff-calc-6bb85ddd64-rl6n8        249m         13Mi
tariff-calc-6bb85ddd64-s2nvx        243m         12Mi
```

Every pod is working, throughput is ~3.3× and p50 dropped from ~300ms to ~70-100ms. It's still lumpy (one window shows a pod at 1.4/s): every reconnect is a fresh random pick, so at any instant some pods hold 3 connections and some hold 0. Costs: a TCP (and in real life TLS) handshake every 50 requests.

**Fix B: more connections than pods.** It helps *at connect time only*: 8 connections opened over 4 pods spread randomly. On its own it does nothing for pods that appear later. That's the "restart" result above. Combine it with A.

**Fix C: client-side load balancing over a headless Service.** `clusterIP: None` makes DNS return every ready pod IP. The client re-resolves every 10s and round-robins requests over one connection per pod. This is what gRPC's `round_robin` policy, Finagle, and most "smart clients" do.

```bash
kubectl apply -f practice/extreme/x05-sticky-connections/fixed.yaml
kubectl -n practice-x05 run dnscheck --rm -it --restart=Never --image=busybox:1.36 -- nslookup tariff-calc-headless.practice-x05.svc.cluster.local
```

```
Name:	tariff-calc-headless.practice-x05.svc.cluster.local
Address: 10.42.0.212
Name:	tariff-calc-headless.practice-x05.svc.cluster.local
Address: 10.42.0.232
...                                                   (one A record per Ready pod)

[invoice-renderer] 5s:  96.2 quotes/s p50 58ms p99 420ms | new conns 0 errors 0 | per pod/s: 9gswb 24.0, qk6wr 24.0, rl6n8 24.0, s2nvx 24.2
[invoice-renderer] 5s:  96.4 quotes/s p50 61ms p99 380ms | new conns 0 errors 0 | per pod/s: 9gswb 24.4, qk6wr 24.2, rl6n8 23.6, s2nvx 24.2

NAME                                CPU(cores)   MEMORY(bytes)
tariff-calc-6bb85ddd64-9gswb        239m         12Mi
tariff-calc-6bb85ddd64-qk6wr        229m         13Mi
tariff-calc-6bb85ddd64-rl6n8        243m         13Mi
tariff-calc-6bb85ddd64-s2nvx        241m         12Mi
```

Perfectly even, still keep-alive (`new conns 0`), and new pods are picked up on the next re-resolve: raising the HPA's `maxReplicas` to 5 during testing gave the 5th pod its 1/5 share within 10s. (Ignore the `spec.SessionAffinity is ignored for headless services` warning on apply.)

The catch: the client now owns load balancing. It must re-resolve (DNS TTLs, negative caching), handle pods that vanish mid-request, and respect readiness (headless DNS only lists Ready pods, which helps).

| | quotes/s (client) | p50 latency | per-pod quotes/s | `kubectl top` (4 pods) | HPA |
|---|---|---|---|---|---|
| 1 replica | ~23 | ~300ms | 23 | 251m (1 pod) | 125%/40% |
| Scaled to 4, broken | ~24 | ~300ms | 24 / 0 / 0 / 0 | 251m / 1m / 1m / 1m | 31%/40% (satisfied) |
| A: `MAX_REQUESTS_PER_CONN=50` | ~71-87 | ~70-100ms | 1-27 each, shifting | 152m-249m | 107%/40% |
| C: headless + client round-robin | ~84-96 | ~60ms | 24 / 24 / 24 / 24 | 229m-243m | 119%/40% |

Now the HPA reads 107-119%/40% and is pinned at `maxReplicas: 4`. *That's the honest number*: the bill run needs more than 4 pods. The broken setup was hiding that.

**The production answer: an L7 proxy.** A service mesh sidecar (Linkerd, Istio/Envoy) or an L7 load balancer terminates the client's connection and balances each **request** (or each HTTP/2 stream) across endpoints, watching endpoints change in real time. For gRPC or any HTTP/2 traffic, this is the standard fix, because one HTTP/2 connection multiplexes every request and Fix A gets expensive. Linkerd does this with zero app changes, which is why "gRPC load balancing" is the most common reason teams adopt a mesh.

## Takeaways

- **kube-proxy balances connections, not requests.** Keep-alive + scale-out = new pods get nothing until the client opens new connections.
- **Look at per-pod numbers, not averages.** `kubectl top pods` and per-pod request rates show it in seconds. HPA utilization and Service-level dashboards average it away.
- One pod at its CPU limit and its siblings at ~0 is never "uneven load." It's connection pinning, a hash/affinity bug, or a single consumer holding a lock.
- Restarting the client "fixes" it until the next scale event. That's a clue, not a fix.
- Fixes, from least to most infrastructure: max requests/age per connection → headless Service + client-side round-robin → L7 proxy / service mesh. For gRPC, plan for the last two.

## Clean up

```bash
kubectl delete namespace practice-x05
```
