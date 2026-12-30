# X04: One Lookup, Eight Queries

**Difficulty:** Extreme · **Time:** ~45 min · **Concepts:** resolv.conf search path, `ndots`, A/AAAA pairs, UDP drops under CPU throttling, resolver timeouts, `dnsConfig`, trailing-dot FQDNs, client-side caching

> **Signature:** the app logs intermittent `[Errno -3] Try again` (glibc: `Temporary failure in name resolution`, busybox: `bad address`) after exactly ~5s, plus lookups that take 2.5s, 5s, 7.5s, 10s. `nslookup` from a shell works every time. The DNS server's query log is 75% NXDOMAIN for names nobody asked for (`api.weather.example.practice-x04.svc.cluster.local`), and it receives 8 queries for every 1 lookup the app makes. The DNS pod is at its CPU limit, and its p50 latency is a suspiciously round 100ms.

## The story

Every meter reading that comes in during the month-end bill run gets weather-normalized: the `meter-gateway` asks a third-party API (`api.weather.example`) for the heating/cooling degree-days at that site. None of this has changed in a year.

On the first night of the bill run, about 1 reading in 10 fails with a DNS error, and the failures cluster in 5-second stalls. The weather vendor says their DNS is fine. The platform team says CoreDNS is "green." Someone suggests adding retries to the gateway, but retries are already part of what's making it worse.

## The system

```
                         every reading:
                         getaddrinfo("api.weather.example")
 ┌───────────────┐  DNS  ┌──────────────────────┐ forward ┌──────────────────────┐
 │ meter-gateway │──────▶│ dns-tap 10.43.0.153  │────────▶│ kube-dns 10.43.0.10  │
 │ 256 workers   │  UDP  │ logs every query     │         │ (real cluster CoreDNS)│
 └──────┬────────┘       │ CPU limit 20m        │         └──────────────────────┘
        │ HTTP           │ answers api.weather. │
        ▼                │ example itself       │
 ┌───────────────┐       └──────────────────────┘
 │ weather-api   │  (podinfo playing the third-party vendor)
 └───────────────┘
```

- **dns-tap** is ~150 lines of stdlib Python that stands in for your cluster DNS. It forwards to the real CoreDNS, logs every query (or the top names per 5s window when it's busy), and counts kernel UDP drops on its socket (`RcvbufErrors` from `/proc/net/snmp`). It also answers `api.weather.example` itself, so the exercise works with no internet. Its CPU limit is deliberately tiny (20m) so a laptop can overload it; a real CoreDNS falls over at much higher numbers, but by exactly the same mechanism.
- **meter-gateway** uses `dnsPolicy: None` + `dnsConfig` to point at dns-tap with the same search list and `ndots:5` that every pod in the cluster gets by default. Knobs (env vars):
  - `READINGS_PER_SEC`: target load (1 = quiet night, 200 = bill run)
  - `WEATHER_HOST`: the name it resolves on every reading
  - `DNS_CACHE_SECONDS`: 0 = resolve on every reading (the bug), N = reuse the answer for N seconds
- The gateway's resolver is **musl** (Alpine). Python, Node, Go with cgo, Java, and .NET all call the system resolver, and the system resolver reads `/etc/resolv.conf`.

The part of `gateway.py` that matters:

```python
CACHE_SECONDS = float(os.environ.get("DNS_CACHE_SECONDS", "0"))   # 0 = resolve on every reading

def resolve():
    if CACHE_SECONDS and time.monotonic() < cache["until"]:
        return cache["ip"]
    ip = socket.getaddrinfo(HOST, PORT, type=socket.SOCK_STREAM)[0][4][0]   # <-- every reading
    cache.update(ip=ip, until=time.monotonic() + CACHE_SECONDS)
    return ip

def worker():
    while True:
        ...
        ip = resolve()                                   # DNS
        c = http.client.HTTPConnection(ip, PORT)         # new TCP connection, every time
        c.request("GET", "/", headers={"Host": HOST})
```

## Baseline

```bash
kubectl apply -f practice/extreme/x04-dns-ndots-amplification/app.yaml
kubectl -n practice-x04 rollout status deploy/meter-gateway
kubectl -n practice-x04 logs deploy/meter-gateway --tail=5
kubectl -n practice-x04 logs deploy/dns-tap --tail=16
```

At 1 reading/s the tap logs every query. Read one lookup's worth of them before you go on:

```
meter-gateway: 1 readings/s, 256 workers, weather host 'api.weather.example', dns cache 0s
resolv.conf: search practice-x04.svc.cluster.local svc.cluster.local cluster.local | nameserver 10.43.0.153 | options ndots:5
[meter-gateway] 5s: readings ok 1.0/s dns-fail 0.0/s | dns lookups 1.0/s p50 1ms p99 1ms max 1ms stalls>1s 0
```

```
[dns-tap] listening :53/udp, upstream 10.43.0.10, local records {'api.weather.example': '10.43.236.196'}
  AAAA api.weather.example.practice-x04.svc.cluster.local      NXDOMAIN    0.2ms  from 10.42.0.31
  A    api.weather.example.practice-x04.svc.cluster.local      NXDOMAIN    0.3ms  from 10.42.0.31
  AAAA api.weather.example.svc.cluster.local                NXDOMAIN    0.1ms  from 10.42.0.31
  A    api.weather.example.svc.cluster.local                NXDOMAIN    0.2ms  from 10.42.0.31
  AAAA api.weather.example.cluster.local                    NXDOMAIN    0.1ms  from 10.42.0.31
  A    api.weather.example.cluster.local                    NXDOMAIN    0.2ms  from 10.42.0.31
  A    api.weather.example                                  NOERROR     0.0ms  from 10.42.0.31
  AAAA api.weather.example                                  NOERROR     0.0ms  from 10.42.0.31
  AAAA api.weather.example.practice-x04.svc.cluster.local      NXDOMAIN    0.1ms  from 10.42.0.31
  ...
```

Everything is fast and nothing fails, but count the lines per reading anyway, because the rest of the exercise comes back to that number. (`kubectl top pods` shows the tap at 9m, which is idle.)

## Break it

The bill run starts:

```bash
kubectl -n practice-x04 set env deploy/meter-gateway READINGS_PER_SEC=200
kubectl -n practice-x04 logs deploy/meter-gateway -f        # Ctrl-C after ~1 minute
```

## Investigate

Work through it the way you would in production, starting at the symptom and moving toward DNS.

```bash
# 1. The symptom, in the app's own words. How long does a failure take?
kubectl -n practice-x04 logs deploy/meter-gateway --tail=12

# 2. Is anything out of CPU or memory?
kubectl -n practice-x04 top pods
kubectl -n practice-x04 describe pod -l app=dns-tap            # look at Limits

# 3. What does the DNS server see? Compare its q/s with the gateway's lookups/s.
kubectl -n practice-x04 logs deploy/dns-tap --tail=18

# 4. Why would one lookup turn into those names?
kubectl -n practice-x04 exec deploy/meter-gateway -- cat /etc/resolv.conf

# 5. Does a one-off lookup work? Run it 3-4 times.
kubectl -n practice-x04 exec deploy/meter-gateway -- getent hosts api.weather.example

# 6. Optional: the real cluster CoreDNS saw this too. Run it twice, 30s apart.
#    (Windows: replace grep with: findstr coredns_dns_responses_total)
kubectl get --raw /api/v1/namespaces/kube-system/services/kube-dns:9153/proxy/metrics | grep coredns_dns_responses_total
```

<details>
<summary>What you should find</summary>

Gateway (`--tail=12`): readings fail after 5.00s, lookups take 0.7s at p50 and 5-10s at p99, and throughput fell from 200 to ~120/s:

```
WARN weather normalization failed for meter reading: api.weather.example: [Errno -3] Try again (after 5004ms)
WARN weather normalization failed for meter reading: api.weather.example: [Errno -3] Try again (after 5002ms)
WARN weather normalization failed for meter reading: api.weather.example: [Errno -3] Try again (after 5001ms)
[meter-gateway] 5s: readings ok 117.2/s dns-fail 17.0/s | dns lookups 134.2/s p50 784ms p99 5497ms max 10009ms stalls>1s 194
[meter-gateway] 5s: readings ok 127.2/s dns-fail 10.6/s | dns lookups 137.8/s p50 794ms p99 5694ms max 7702ms stalls>1s 224
[meter-gateway] 5s: readings ok 118.4/s dns-fail 15.8/s | dns lookups 134.2/s p50 799ms p99 10006ms max 10008ms stalls>1s 199
[meter-gateway] 5s: readings ok 117.2/s dns-fail 26.0/s | dns lookups 143.2/s p50 698ms p99 5513ms max 10008ms stalls>1s 203
```

Nothing in `top` looks alarming unless you know the limits. dns-tap is at 20m, which is exactly its limit:

```
NAME                             CPU(cores)   MEMORY(bytes)
dns-tap-6bf6c8fdc7-xdm72         20m          7Mi
meter-gateway-7898cdd4c9-hwlwh   58m          24Mi
weather-api-7449d99764-f5fbq     17m          29Mi
```

The tap's log:

```
[dns-tap] 5s: 1136.5 q/s in (A 569.4, AAAA 567.1) | NXDOMAIN 74% NOERROR 25% | dropped 595 client-retries 364 | p50 99.6ms p99 200.1ms
     128.8/s  A    api.weather.example.practice-x04.svc.cluster.local      NXDOMAIN
     128.4/s  AAAA api.weather.example.svc.cluster.local                NXDOMAIN
     128.2/s  A    api.weather.example.svc.cluster.local                NXDOMAIN
     127.8/s  A    api.weather.example                                  NOERROR
     127.8/s  AAAA api.weather.example                                  NOERROR
     126.3/s  AAAA api.weather.example.practice-x04.svc.cluster.local      NXDOMAIN
     125.1/s  A    api.weather.example.cluster.local                    NXDOMAIN
     124.3/s  AAAA api.weather.example.cluster.local                    NXDOMAIN
```

`getent hosts api.weather.example` sometimes prints the IP instantly, sometimes after a pause, and sometimes exits with `command terminated with exit code 2` after ~5s. Run it a few times.

**The ratio.** The gateway does ~200 lookups/s (offered) and the tap receives ~1,000-1,100 q/s even while it's choking. When it isn't choking, you get exactly 8 queries per lookup. You can see that in the top-names table, where there are 8 entries all running at about the same rate.

**The names.** `/etc/resolv.conf` says `search practice-x04.svc.cluster.local svc.cluster.local cluster.local` and `options ndots:5`. `api.weather.example` has 2 dots, fewer than 5, so the resolver treats it as a *relative* name and tries every search domain first:

| # | Query | Type | Answer |
|---|---|---|---|
| 1-2 | `api.weather.example.practice-x04.svc.cluster.local` | A + AAAA | NXDOMAIN |
| 3-4 | `api.weather.example.svc.cluster.local` | A + AAAA | NXDOMAIN |
| 5-6 | `api.weather.example.cluster.local` | A + AAAA | NXDOMAIN |
| 7-8 | `api.weather.example` | A + AAAA | NOERROR |

6 of the 8 answers are NXDOMAIN, which is where the tap's `NXDOMAIN 75%` comes from.

**The drops.** `dropped` is the kernel throwing away packets because the tap's socket buffer is full. `client-retries` is the resolver re-sending a query it already sent (same ID, same name), because it waited 2.5s and heard nothing. The tap's `top` shows it sitting at its 20m limit. Its p50 of ~100ms matches the CFS period: a throttled container gets its CPU in 100ms slices, so a queued packet waits for the next slice. For any service, a p50 that's a round multiple of 100ms is a hint that it's being throttled.

**Why one-off tests mislead you.** A one-off `getent hosts` sometimes works, so it's easy to conclude "DNS is fine, it's flaky upstream." After the bill run, or in the baseline, it works every time. A single lookup has a decent chance of getting all 8 packets through, but the gateway is doing 200 of them a second.

**The real CoreDNS.** `coredns_dns_responses_total{rcode="NXDOMAIN"}` climbed by ~24,800 in 30 seconds (~830/s), all of it cached NXDOMAINs for names that can't exist. On a shared cluster, this one gateway would be a very noisy DNS client.
</details>

## Why it happens

**1. `ndots:5` makes almost every external name "relative."** Kubernetes sets `ndots:5` so that `my-svc`, `my-svc.my-ns` and `my-svc.my-ns.svc` all resolve through the search list. The cost is that any name with fewer than 5 dots (`api.weather.example`, `login.microsoftonline.com`, `s3.us-east-1.amazonaws.com`) is tried against all 3 search domains before it's tried as written.

```
queries per lookup = (search domains tried + 1) × (record types)
                   = (3 + 1) × 2 (A and AAAA)        = 8
fixed:               (0 + 1) × 2                      = 2
at 200 readings/s:   1,600 q/s  vs  400 q/s
```

**2. The walk is sequential and every step must succeed.** The resolver sends A and AAAA for step 1, waits for both, then step 2, and so on. musl's defaults are `timeout:5 attempts:2`: if a reply doesn't arrive in 2.5s it re-sends, and after 5s it gives up with `EAI_AGAIN` (`Try again`). glibc is similar. So one lost packet means a 2.5s stall and two mean a 5s failure. Because each search step has its own budget you also see 7.5s and 10s lookups.

**3. More packets per lookup means more chances to lose one.** If the DNS server drops a fraction *p* of packets, a lookup survives only if all its packets survive:

```
P(lookup hits a drop) = 1 - (1 - p)^packets
p = 5%:   8 packets → 34% of lookups stall      2 packets → 10%
```

So the amplification gives you 4× the load, and on top of that a much worse failure rate at the same drop rate.

**4. Overload feeds itself.** The tap is CPU-throttled, so its socket buffer fills during each throttled slice and the kernel drops packets. Clients wait 2.5s and re-send, which adds more load. Meanwhile 256 workers are stuck in `getaddrinfo`, so throughput collapses: 200 readings/s offered, ~105-130/s completed, ~10-26/s failed.

**5. Why it "worked for a year."** The amplification was always there (look at the baseline). It only matters once (lookups/s × 8) is more than DNS can absorb, and here that only happens at month end.

> **Same signature, different root cause:** the infamous "5-second DNS delay" in Kubernetes is often a Linux **conntrack race** when A and AAAA are sent in parallel from the same socket. The cure overlaps: fewer queries (this exercise), `single-request-reopen` (glibc only), or **NodeLocal DNSCache**. If you see 5s stalls with an idle CoreDNS, suspect conntrack.

## Fix it

Each fix is a config change. Leave the bill run at 200 readings/s and watch `kubectl -n practice-x04 logs deploy/dns-tap --tail=3` after each one.

**Fix A: add a trailing dot.** `api.weather.example.` is a fully-qualified name, so the resolver skips the search list entirely.

```bash
kubectl -n practice-x04 set env deploy/meter-gateway WEATHER_HOST=api.weather.example.
```

```
[dns-tap] 5s:  401.2 q/s in (A 200.6, AAAA 200.6) | NXDOMAIN 0% NOERROR 100% | dropped 0 client-retries 0 | p50 0.0ms p99 0.0ms
     200.6/s  A    api.weather.example                                  NOERROR
     200.6/s  AAAA api.weather.example                                  NOERROR
[meter-gateway] 5s: readings ok 200.6/s dns-fail 0.0/s | dns lookups 200.6/s p50 0ms p99 2503ms max 2512ms stalls>1s 37   <- first window, old backlog draining
[meter-gateway] 5s: readings ok 199.2/s dns-fail 0.0/s | dns lookups 199.2/s p50 0ms p99 0ms max 1ms stalls>1s 0
[meter-gateway] 5s: readings ok 200.8/s dns-fail 0.0/s | dns lookups 200.8/s p50 0ms p99 26ms max 62ms stalls>1s 0
```

That takes it from 8 queries per lookup → 2. It's the same tap with the same 20m limit, but now it's using 11m and dropping nothing, and all 200 readings/s succeed.

**Fix B: lower `ndots` for this workload** (no code or config-string change). With `ndots:2`, any name with 2+ dots is tried as written first. In-cluster short names (`weather-api`, `weather-api.practice-x04`) still go through the search list.

```bash
kubectl apply -f practice/extreme/x04-dns-ndots-amplification/fixed.yaml     # resets WEATHER_HOST, sets ndots:2
kubectl -n practice-x04 exec deploy/meter-gateway -- cat /etc/resolv.conf
```

```
search practice-x04.svc.cluster.local svc.cluster.local cluster.local
nameserver 10.43.0.153
options ndots:2

[dns-tap] 5s:  401.5 q/s in (A 200.7, AAAA 200.7) | NXDOMAIN 0% NOERROR 100% | dropped 0 client-retries 0 | p50 0.0ms p99 0.0ms
     200.7/s  A    api.weather.example                                  NOERROR
     200.7/s  AAAA api.weather.example                                  NOERROR
[meter-gateway] 5s: readings ok 200.0/s dns-fail 0.0/s | dns lookups 200.0/s p50 0ms p99 0ms max 0ms stalls>1s 0
[meter-gateway] 5s: readings ok 198.8/s dns-fail 0.0/s | dns lookups 198.8/s p50 0ms p99 27ms max 41ms stalls>1s 0
```

On a normal pod you'd keep `dnsPolicy: ClusterFirst` and just add:

```yaml
spec:
  dnsConfig:
    options:
      - name: ndots
        value: "2"
```

**Fix C: cache the answer.** It has a 30s TTL, but the gateway was asking for it 200 times a second.

```bash
kubectl -n practice-x04 set env deploy/meter-gateway DNS_CACHE_SECONDS=30
```

```
[dns-tap] 5s:    5.9 q/s in (A 3.0, AAAA 3.0) | NXDOMAIN 0% NOERROR 100% | dropped 0 client-retries 0 | p50 0.0ms p99 0.0ms
[dns-tap] 5s:    0.0 q/s in (A 0.0, AAAA 0.0) | NXDOMAIN 0% NOERROR 0% | dropped 0 client-retries 0 | p50 0.0ms p99 0.0ms
[meter-gateway] 5s: readings ok 200.0/s dns-fail 0.0/s | dns lookups 0.0/s p50 0ms p99 0ms max 0ms stalls>1s 0
[meter-gateway] 5s: readings ok 200.2/s dns-fail 0.0/s | dns lookups 0.0/s p50 0ms p99 0ms max 0ms stalls>1s 0
```

The tap drops to 1m CPU. When the cache expires, the per-query log comes back on: 2 queries every 30s.

| | queries / lookup | tap q/s at 200 readings/s | dropped / 5s | DNS failures | lookup p99 |
|---|---|---|---|---|---|
| Broken (`ndots:5`, no cache) | 8 | ~1,030-1,140 (offered 1,600) | 550-660 | 11-26/s | 5,500-10,000ms |
| A: trailing dot | 2 | ~400 | 0 | 0 | 0-35ms |
| B: `ndots:2` | 2 | ~400 | 0 | 0 | 0-27ms |
| C: B + 30s cache | 2 per 30s | 0 | 0 | 0 | 0ms |

Connection reuse is the other half of C: the gateway also opens a new TCP connection per reading. A pooled, keep-alive client resolves once per connection rather than once per request. (Long-lived connections have a problem of their own, covered in X05.)

**Trade-offs to discuss:**
- Trailing dots are precise but fragile: they break TLS SNI/`Host` matching for some clients and libraries strip them. They're fine for config but risky in URLs.
- `ndots:2` changes behavior for names like `db.prod` that relied on the search list and have 2 dots: they now go upstream first (one wasted query, and you leak internal names to your upstream resolver).
- Cluster-wide fixes don't touch app code: **NodeLocal DNSCache** (a caching agent on every node), CoreDNS `autopath` (the server walks the search list for you and answers in one round-trip), more CoreDNS replicas with no tight CPU limit.
- Caching in the app must respect TTLs. Some runtimes cache forever (old Java with a security manager), some never cache (Python, Node, Go's pure resolver, musl). It's worth knowing which kind you have.

## Takeaways

- Work out how many queries each lookup makes. For any name with fewer dots than `ndots`, it's `(search domains + 1) × 2`. In Kubernetes that's 8 for most external names.
- A 75% NXDOMAIN rate at your DNS server is a strong sign of `ndots` amplification. In CoreDNS, look at `coredns_dns_responses_total{rcode="NXDOMAIN"}` or turn on the `log` plugin briefly.
- `Try again` / `Temporary failure in name resolution` after exactly 5s means no answer came back, not that the name doesn't exist. Look for packet loss or an overloaded server rather than a typo.
- A one-off `nslookup` tells you nothing about a resolver under load. Measure rate and loss at the DNS server, where the queries land.
- If p50 latency is a round multiple of 100ms, suspect CFS CPU throttling. Check limits before you blame the network.
- Retrying DNS failures in the app adds load to the thing that's failing.

## Clean up

```bash
kubectl delete namespace practice-x04
```
