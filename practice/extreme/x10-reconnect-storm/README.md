# X10: The Reconnect Storm

**Difficulty:** Extreme · **Time:** ~45 min · **Concepts:** thundering herd, synchronized retries, metastable failure, event-loop starvation, liveness probes under load, exponential backoff with jitter, admission control, startup probes

> **Signature:** after a routine `kubectl rollout restart`, a streaming server never comes back. All 180 subscribers reconnect within the same second. The new pod's event loop stalls for up to 14 seconds doing handshakes, its liveness probe fails, it's restarted, and the same thing happens again. `connected` oscillates 0 → ~40 → 0, `RESTARTS` climbs to 5 in two minutes, and the pod ends in `CrashLoopBackOff`. The server reports `connected=81` while the clients count 0, because it's handshaking with clients who already hung up.

## The story

`rates-stream` pushes live time-of-use tariff prices to 180 subscribers: the billing engine, the customer portal's "price right now" widget, demand-response controllers. Subscribers keep a TCP stream open all day. They came online gradually over the morning, so the server has never seen more than a few new connections per second.

At 11:00 someone runs a routine `kubectl rollout restart` to pick up a new certificate. The old pod goes away, all 180 subscribers notice in the same second, and each one does what its client library does by default, which is wait one second and reconnect.

The streaming service is down for the rest of the afternoon, and every restart makes it worse. The on-call engineer scales the clients to zero "to give the server a breather," brings them back, and it's fine. The postmortem says "capacity issue" and doubles the CPU limit, which means it'll happen again once there are twice as many subscribers.

## The system

```
  rates-client x3                                    rates-stream (1 pod, CPU limit 250m)
  60 subscriber threads each = 180 streams  ──TCP──▶  ONE event loop:
  on disconnect: sleep 1s, reconnect                   - accept + handshake (30ms CPU each, inline)
  (connect timeout 3s, HELLO timeout 5s)               - 1s price tick to every subscriber
                                                       - /healthz for the kubelet (liveness + readiness)
                                                     listen backlog 128
```

At 30 ms of CPU per handshake and a 250m limit, the server can take ~8 new connections per second at most. Reconnecting all 180 needs at least 22 seconds of uninterrupted work.

| Knob | Where | Broken value | What it does |
|---|---|---|---|
| `HANDSHAKE_CPU_MS` | rates-stream | `30` | CPU per new connection (stand-in for TLS + auth + loading the subscriber's tariff set). |
| `LISTEN_BACKLOG` | rates-stream | `128` | Kernel queue of connections waiting for `accept()`. |
| `ADMIT_PER_S` | rates-stream | `0` (off) | Admission control: max new connections per second. Extras get `BUSY retry-after=N` (costs nothing) and are closed. |
| `RECONNECT` | rates-client | `fixed` | `fixed`: always wait exactly `FIXED_DELAY_S` (1 s). `backoff`: exponential backoff (0.5 s × 2^n, max 30 s) with full jitter. |
| `HELLO_TIMEOUT_S` | rates-client | `5` | How long a subscriber waits for the server's `HELLO` before giving up and reconnecting. |

There's also a helper script. `watch-connected.sh` / `watch-connected.ps1` prints the total connected across all client pods plus the server pod's status every 5 s.

## Baseline

```bash
kubectl apply -f practice/extreme/x10-reconnect-storm/app.yaml
kubectl -n practice-x10 rollout status deploy/rates-stream
# wait ~40s: the subscribers come online gradually (one every 0.5s per client pod)
./practice/extreme/x10-reconnect-storm/watch-connected.sh          # Windows: .\practice\extreme\x10-reconnect-storm\watch-connected.ps1
```

```
23:39:56 connected=180/180  rates-stream-6cd545558c-q8rdj 1/1 restarts=0
rates-stream connected=180  handshakes=  0.0/s wasted=  0.0/s busy-rejected=  0.0/s event-loop-stalled-max=0ms
rates-client connected=60/60 connect-attempts=  0.0/s | dropped=0 hello-timeout=0 refused=0 connect-failed=0 busy=0
```

## Break it

```bash
kubectl -n practice-x10 rollout restart deploy/rates-stream
```

Keep `watch-connected` running for three minutes. In other terminals:

```bash
kubectl -n practice-x10 logs -f deploy/rates-stream           # reconnect after each restart
kubectl -n practice-x10 logs -f deploy/rates-client           # one of the three client pods
kubectl -n practice-x10 get events -w --field-selector involvedObject.kind=Pod
```

## Investigate

1. A rolling restart is supposed to be zero-downtime. It started the new pod before stopping the old one. Why didn't that help?
2. How many handshakes per second can the server do? How many is it being asked for?
3. Why does the server report more connected subscribers than the clients do?
4. What's the liveness probe actually measuring here?

<details>
<summary>What you should find</summary>

Captured on the workshop cluster. Restart at 23:45:04. Each line shows: total clients connected | server pod READY STATUS RESTARTS | server's last log line | one client pod's last log line (trimmed to the interesting fields).

```
23:45:09 clients=180 | 1/1 Running 0 | rates-stream: handshake=30.0ms CPU, backlog=128, admission=off | connected=60/60 ...
23:45:14 clients=21  | 0/1 Running 0 | rates-stream connected=15  handshakes=3.2/s event-loop-stalled-max=1904ms | connected= 0/60 connect-attempts=12.0/s | dropped=60 ...
23:45:19 clients=20  | 0/1 Running 0 | rates-stream connected=57  handshakes=8.2/s event-loop-stalled-max=6850ms | connected= 0/60 connect-attempts=12.0/s | dropped=0 hello-timeout=56 refused=6 connect-failed=4
23:45:24 clients=0   | 1/1 Running 1 | rates-stream: handshake=30.0ms CPU, backlog=128, admission=off     <- restarted by liveness
23:45:35 clients=20  | 0/1 Running 1 | rates-stream connected=82  handshakes=8.4/s event-loop-stalled-max=9740ms
23:45:40 clients=0   | 1/1 Running 2 | ...                                                              <- restarted again
23:45:50 clients=7   | 0/1 Running 2 | rates-stream connected=81  handshakes=8.4/s event-loop-stalled-max=9786ms
23:46:06 clients=0   | 0/1 Running 3 | rates-stream connected=81  handshakes=8.4/s event-loop-stalled-max=9777ms
23:46:11 clients=0   | 0/1 CrashLoopBackOff 3 | ...                                                    <- kubelet backs off
23:46:37 clients=36  | 1/1 Running 4 | rates-stream connected=35  handshakes=7.0/s event-loop-stalled-max=4170ms
23:46:47 clients=0   | 0/1 Running 4 | rates-stream connected=118 handshakes=8.4/s event-loop-stalled-max=14202ms
23:46:52 clients=20  | 1/1 Running 5 | ...
23:47:03 clients=0   | 0/1 CrashLoopBackOff 5 | ...
23:47:39 clients=0   | 0/1 CrashLoopBackOff 5 | ...                    connect-attempts=16.4/s | connect-failed=65
```

These are the events from an earlier run of the same trigger:

```
Warning   Unhealthy   pod/rates-stream-...   Readiness probe failed: ... context deadline exceeded (Client.Timeout exceeded while awaiting headers)
Warning   Unhealthy   pod/rates-stream-...   Liveness probe failed: ... context deadline exceeded (Client.Timeout exceeded while awaiting headers)
Normal    Killing     pod/rates-stream-...   Container rates-stream failed liveness probe, will be restarted
```

A few things to notice:

- **The server is working at full capacity.** `handshakes=8.2 to 8.4/s` is right at the 250m / 30 ms ceiling, so it's saturated rather than broken.
- **The event loop stalls for longer and longer.** `event-loop-stalled-max` climbs 2 s → 7 s → 10 s → 14 s. The loop drains the accept queue, and new connections keep arriving while it does, so it never gets back to the top to answer `/healthz` or send price ticks. The kubelet's 1 s probe times out. So the liveness probe is really telling you whether the process is busy, not whether it's dead.
- **The server and the clients disagree.** The server says `connected=81` while the clients total `0` to `20`. Subscribers give up after 5 s (`hello-timeout=56`) and reconnect. The server finishes their handshake anyway and adds a dead socket to its list. (`wasted` stays at 0 because the kernel accepts the HELLO write even after the client hung up; the error only surfaces on a later send.) Most of the server's CPU goes to clients who have already left.
- **Demand never falls.** Fixed 1 s retries mean the clients keep making 12 to 17 attempts/s regardless of how the server is doing, which is about 2x what it can handle. Each restart throws away the ~40 subscribers that did get through, so the next pod starts from zero.
- **CrashLoopBackOff doesn't give it room to recover.** While the pod is backed off, nothing is served at all (`connect-failed` climbs), and when it comes back, all 180 are waiting for it.

**Answer to question 1:** the new pod was Ready with zero connections. The old pod was then killed, and every connection moved to the new pod at once. A rolling update covers you while the new pod starts, but it doesn't help when all your long-lived connections move in one step.
</details>

## Why it happens

This is known as a metastable failure. The system has a good state (180 connected, zero handshakes/s) and a bad state (zero connected, more handshakes requested than can be done). Once it's in the bad state, the load keeping it there is entirely self-generated.

```
 restart ──▶ 180 clients reconnect within 1s
               │
               ▼
   server needs 180 × 30ms = 5.4s of CPU, but has 0.25 CPU  ──▶  22s of handshaking
               │                                          ▲
               ▼                                          │
   loop busy: no /healthz, no ticks                 clients time out after 5s,
               │                                    wait exactly 1s, reconnect
               ▼                                    (and the server still finishes
   liveness fails ──▶ restart ──▶ all progress lost   their handshakes)
```

Three properties make it self-sustaining:

1. **Synchronized retries.** Every client waits exactly 1 s, so they stay in lockstep and hit the server together every second. That's a thundering herd.
2. **No admission control.** The server accepts everything the kernel hands it and does expensive work for each one, including clients that already left. It has no cheap way to turn a client away.
3. **A liveness probe that fails under load.** Because the probe goes through the busy event loop, an overloaded server looks dead, and the restart throws away the progress that was made.

The restart itself was harmless; the design is what turned it into an outage. Doubling the CPU limit only moves the threshold, so it'll fail again at twice as many subscribers.

## Fix it

```bash
kubectl apply -f practice/extreme/x10-reconnect-storm/fixed.yaml
kubectl -n practice-x10 rollout status deploy/rates-client
# wait until watch-connected shows 180/180, then repeat the trigger:
kubectl -n practice-x10 rollout restart deploy/rates-stream
```

| | Broken | Fixed | Why |
|---|---|---|---|
| client `RECONNECT` | `fixed` (1 s) | **`backoff`** | Wait `random(0, min(30s, 0.5s × 2^attempt))`. Full jitter spreads the reconnects out over time, and the growing window lowers demand while the server struggles. |
| client: `retry-after` | | honoured | When the server says `BUSY retry-after=N`, wait N to 2N seconds. |
| server `ADMIT_PER_S` | off | **6** | Token bucket below the ~8/s capacity. Extra connections get a `BUSY` line and are closed. That costs microseconds instead of 30 ms, so the loop stays responsive. It also checks whether the client is still there before paying for its handshake. |
| server `startupProbe` | none | **added** | Liveness doesn't start until the pod has answered once (up to 60 s), so the first wave can't get a freshly started pod killed. |

Here's the code:

```python
# rates-client
def delay(attempt, retry_after=None):
    if retry_after:                                       # server told us when to come back
        return retry_after + random.uniform(0, retry_after)
    if RECONNECT == "fixed":
        return FIXED_DELAY_S                              # everyone waits exactly 1s... together
    return random.uniform(0, min(CAP_S, BASE_S * 2 ** attempt))   # exponential backoff, FULL jitter

# rates-stream
def on_accept(lsock):
    while True:                                     # drain the accept queue
        try: c, _ = lsock.accept()
        except BlockingIOError: return
        if ADMIT_PER_S:                             # admission control: cheap "come back later"
            ...refill token bucket...
            if tokens[0] < 1:
                c.send(f"BUSY retry-after={random.randint(2, 6)}\n".encode())
                c.close(); stats["busy"] += 1; continue
            tokens[0] -= 1
            if peer_gone(c): c.close(); stats["wasted"] += 1; continue   # don't pay for clients who left
        burn_cpu(HANDSHAKE_MS)                      # expensive handshake, done inline
        c.sendall(b"HELLO rates-stream v1\n"); subs.add(c)
```

<details>
<summary>What you should find</summary>

This time the restart was at 23:48:57 (same format, trimmed):

```
23:49:02 clients=180 | ...
23:49:07 clients=27  | 1/1 Running 0 | rates-stream connected=5   handshakes=1.2/s busy-rejected= 0.0/s event-loop-stalled-max=686ms  | connect-attempts=12.0/s busy=53
23:49:13 clients=59  | 1/1 Running 0 | rates-stream connected=38  handshakes=6.4/s busy-rejected=31.0/s event-loop-stalled-max=2110ms | connect-attempts= 4.6/s busy=28
23:49:18 clients=86  | 1/1 Running 0 | rates-stream connected=69  handshakes=6.2/s busy-rejected=19.0/s event-loop-stalled-max=875ms  | connect-attempts= 7.4/s busy=29
23:49:23 clients=116 | 1/1 Running 0 | rates-stream connected=129 handshakes=6.0/s busy-rejected= 7.8/s event-loop-stalled-max=301ms  | connect-attempts= 6.2/s busy=20
23:49:28 clients=145 | 1/1 Running 0 | rates-stream connected=160 handshakes=6.2/s busy-rejected= 1.8/s event-loop-stalled-max=1400ms | connect-attempts= 3.4/s busy=11
23:49:33 clients=173 | 1/1 Running 0 | rates-stream connected=176 handshakes=3.4/s busy-rejected= 0.2/s event-loop-stalled-max=210ms  | connect-attempts= 1.0/s busy=0
23:49:39 clients=178 | 1/1 Running 0 | rates-stream connected=180 handshakes=0.6/s busy-rejected= 0.0/s event-loop-stalled-max=97ms
23:49:44 clients=180 | 1/1 Running 0 | rates-stream connected=180 handshakes=0.0/s busy-rejected= 0.0/s event-loop-stalled-max=3ms
```

The server admits a steady ~6/s and turns the rest away cheaply (`busy-rejected=31/s` at the peak). The event loop never stalls longer than ~2 s, so `/healthz` keeps answering and there are zero restarts. The client count climbs steadily from 27 to 180 without dropping back. The server and clients also roughly agree on the count, because no handshakes are done for clients who left.

To see which part does the work, turn admission control back `off` and keep the client backoff (`kubectl -n practice-x10 set env deploy/rates-stream ADMIT_PER_S=0`; the env change is itself a restart, so it's also the trigger):

```
23:50:52 clients=5   | 0/1 Running 0 | rates-stream connected=50  handshakes=8.2/s event-loop-stalled-max=6091ms
23:51:13 clients=0   | 0/1 Running 1 | rates-stream connected=109 handshakes=8.4/s event-loop-stalled-max=13078ms
23:51:39 clients=16  | 1/1 Running 3 | ...
23:52:09 clients=38  | 1/1 Running 3 | rates-stream connected=198 handshakes=8.4/s event-loop-stalled-max=6574ms
23:52:35 clients=175 | 1/1 Running 3 | rates-stream connected=182 handshakes=3.0/s event-loop-stalled-max=307ms
```

Backoff alone does recover, because each failed attempt doubles the client's wait and demand falls until the server can catch up. But it takes about 2 minutes and 3 restarts. Backoff only helps with clients you control, so you still want admission control to protect the server from the ones you don't.
</details>

### Before / after (measured, same `rollout restart` of rates-stream with 180 subscribers)

| | Fixed 1 s retry, no admission | Backoff + jitter only | Backoff + jitter + admission + startupProbe |
|---|---|---|---|
| Server restarts after the trigger | **5 in 2 min**, then CrashLoopBackOff | 3 | **0** |
| Worst event-loop stall | **14.2 s** | 13.1 s | 2.1 s |
| Time to 95% (171/180) reconnected | **never** (still 0 after 2.5 min) | ~118 s | **~36 s** |
| Server "connected" vs real | 81 vs 0 (zombies) | 198 vs 38 (zombies) | 176 vs 173 |

Your numbers will vary with your laptop's CPU and whatever else is running. On a fast machine that's otherwise idle, the broken setup may occasionally recover on its own after several restarts. If that happens, lower the server's CPU limit or raise `CONNS` to reproduce it.

## Takeaways

- **Plan capacity for the reconnect rate, not just steady-state connections.** With long-lived connections, every client of the pod you killed reconnects at the same moment.
- **Fixed retry delays keep clients in lockstep.** Use exponential backoff with full jitter (`sleep(random(0, min(cap, base × 2^n)))`) in every client, SDK and sidecar you own.
- **Give servers a cheap way to say no.** Admission control (token bucket, max concurrent handshakes, `503` + `Retry-After`, `BUSY` frames) lets an overloaded server shed load in microseconds instead of doing expensive work it can't finish.
- **Don't do expensive work for clients who already left.** Check before the handshake, and bound the queue (the listen backlog is a queue too).
- **A liveness probe shouldn't fail because the process is busy.** Serve health off the hot path (own thread or port), keep liveness generous, use a startup probe for the cold-start window, and let readiness do the load-shedding. A liveness restart under overload throws away progress and makes the herd bigger.
- **A metastable failure continues after its trigger is gone.** If "scale the clients to zero and back" fixes it, you have a retry or reconnect storm, not a capacity problem.
- **Drain gracefully on the server side, too.** Closing connections gradually (or with a `GOAWAY`/reconnect hint and a random delay) before shutdown spreads the reconnects out at the source.

## Seen in the wild

Reconnect storms are a well-known failure mode for anything with persistent connections: WebSocket and SSE fan-out services, MQTT brokers, database proxies, message-broker clients and service-mesh control planes. A brief network blip or a routine rollout drops every connection at once, and synchronized reconnects (often with TLS handshakes) keep the server pinned until clients are throttled or switched off. The usual remediations are the ones in this exercise: jittered backoff in client libraries, connection-rate limits at the server or load balancer, and staggered connection draining during deploys.

## Clean up

```bash
kubectl delete namespace practice-x10
```
