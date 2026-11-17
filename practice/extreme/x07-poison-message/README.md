# X07: The Poison Message

**Difficulty:** Extreme · **Time:** ~45 min · **Concepts:** at-least-once delivery, visibility timeouts, redelivery, CrashLoopBackOff, head-of-line blocking, dead-letter queues, max delivery attempts

> **Signature:** one malformed meter read kills **every** consumer in turn. `kubectl logs --previous` on each `meter-ingest` pod shows **the same message id** (`msg=000295`) with a climbing `delivery=` count. The queue logs `redeliver id=000295 deliveries=17`, all 3 consumers end up in `CrashLoopBackOff`, `acked` drops to **0/s**, and `depth` climbs by 10 per second (1,489 after 4 minutes) while 10,000 good reads wait behind one bad one.

## The story

It's three days before the month-end bill run. Meter reads stream in from the AMI head-end at 10 per second. Three `meter-ingest` workers price each read against the tariff and write it to the customer's usage history.

At 02:58 one commercial meter, M-0417, has a firmware fault and reports its register as `"-E-"` instead of a number. The head-end forwards it like any other read.

By 03:00 all three ingest pods are in `CrashLoopBackOff`. By morning the backlog is 300,000 reads. Usage history is 8 hours stale, so the bill run can't start. The on-call engineer restarts the pods (they crash again within seconds), then restarts the queue. That "works", because the queue was in-memory and the restart deleted the bad read **along with 300,000 good ones**.

## The system

```
  meter-headend ──10 reads/s──▶  queue (in-memory, SQS-style)  ◀── claim ── meter-ingest  x3
                                  - claim: oldest visible message,            (~100ms per read,
                                    invisible for VISIBILITY_S=10s             ~30 reads/s total)
                                  - ack:  delete it                          ── ack ──▶
                                  - not acked in 10s? visible again → redelivered
                                  - nack / deadletter
```

All plain Python in the `x07-code` ConfigMap. Knobs:

| Knob | Where | Broken value | What it does |
|---|---|---|---|
| `VISIBILITY_S` | queue | `10` | A claimed message is hidden this long. If it isn't acked by then, it's handed out again. |
| `CATCH_ERRORS` | meter-ingest | `off` | `off`: an exception while processing a message kills the process. `on`: catch it per message and `nack`. |
| `MAX_ATTEMPTS` | meter-ingest | `0` (unlimited) | After this many failed deliveries, move the message to the dead-letter queue (DLQ). |
| `READS_PER_S` | meter-headend | `10` | Incoming reads. |

Queue endpoints you'll use: `GET /stats`, `GET /dlq`, `GET /peek?id=…`.

## Baseline

```bash
kubectl apply -f practice/extreme/x07-poison-message/app.yaml
kubectl -n practice-x07 rollout status deploy/meter-ingest
kubectl -n practice-x07 logs -f deploy/queue                             # terminal 1
kubectl -n practice-x07 get pods -l app=meter-ingest -w                  # terminal 2
```

Healthy: everything published gets acked, and the queue stays empty:

```
queue depth=1     ready=0     inflight=1  oldest=   0s | in=10.0/s acked=10.0/s redelivered=0 dlq=0 | most-delivered id=000138 x1
[pod/meter-ingest-...-9t5bc/meter-ingest] meter-ingest processed= 3.4/s failed=0
```

## Break it

Publish one bad read:

```bash
kubectl apply -f practice/extreme/x07-poison-message/poison.yaml
kubectl -n practice-x07 logs job/bad-meter-read          # {"id": "000295"}  (your id will differ)
```

Watch both terminals for 4 minutes.

## Investigate

```bash
kubectl -n practice-x07 get pods -l app=meter-ingest
kubectl -n practice-x07 logs <meter-ingest-pod> --previous          # each of the three
kubectl -n practice-x07 describe pod -l app=meter-ingest | grep -A4 "Last State"
kubectl -n practice-x07 exec deploy/queue -- wget -qO- http://127.0.0.1:8080/stats
kubectl -n practice-x07 exec deploy/queue -- wget -qO- "http://127.0.0.1:8080/peek?id=000295"
```

Questions:

1. Do the three pods crash on **different** data or the **same** data?
2. Once a pod comes back from backoff, how many good reads does it process before it crashes again? Why?
3. What would restarting the queue do?

<details>
<summary>What you should find</summary>

Captured on the workshop cluster. Poison published at 02:57:56 and got id `000295`.

**Every consumer's last words are about the same message:**

```
$ kubectl -n practice-x07 logs meter-ingest-f66d8595c-9t5bc --previous
ERROR msg=000295 delivery=16 body={"meter": "M-0417", "class": "commercial", "kwh": "-E-", "interval": "15m"}: ValueError: could not convert string to float: '-E-'
Traceback (most recent call last):
  File "/app/meter_ingest.py", line 37, in <module>
    price(m["body"])
  File "/app/meter_ingest.py", line 16, in price
    kwh = float(read["kwh"])                           # the meter's register delta, in kWh
ValueError: could not convert string to float: '-E-'

$ kubectl -n practice-x07 logs meter-ingest-f66d8595c-ntjgf --previous
ERROR msg=000295 delivery=15 body={"meter": "M-0417", ... "kwh": "-E-" ...}: ValueError: could not convert string to float: '-E-'
```

**The queue hands it out every 10 seconds, to whoever asks next:**

```
02:58:07   redeliver id=000295 deliveries=2 (visibility timeout expired, never acked)
02:58:17   redeliver id=000295 deliveries=3 (visibility timeout expired, never acked)
02:58:27   redeliver id=000295 deliveries=4 (visibility timeout expired, never acked)
...
```

**For the first minute, it looks like a nuisance.** Pods restart, but two of the three are always up, and acks keep pace:

```
02:58:31 queue depth=2     ready=0     inflight=2  oldest=  34s | in=10.0/s acked=10.0/s redelivered=1 dlq=0 | most-delivered id=000295 x4
```

**Then CrashLoopBackOff catches up.** Each crash doubles that pod's restart delay (10s, 20s, 40s, 80s...). Soon all three pods are waiting out their backoff at the same time:

```
== 23:00:57
meter-ingest-f66d8595c-9t5bc   0/1   CrashLoopBackOff   4 (51s ago)   3m32s
meter-ingest-f66d8595c-ntjgf   0/1   CrashLoopBackOff   4 (18s ago)   3m32s
meter-ingest-f66d8595c-w4dfk   0/1   CrashLoopBackOff   4 (34s ago)   3m32s
```

```
02:59:11 queue depth=46    ready=45    inflight=1  oldest=  74s | in=10.0/s acked= 2.0/s redelivered=1 dlq=0 | most-delivered id=000295 x8
02:59:51 queue depth=298   ready=298   inflight=0  oldest= 114s | in=10.0/s acked= 0.0/s redelivered=0 dlq=0 | most-delivered id=000295 x11
03:00:41 queue depth=738   ready=737   inflight=1  oldest= 164s | in=10.0/s acked= 0.0/s redelivered=1 dlq=0 | most-delivered id=000295 x15
03:01:36 queue depth=1289  ready=1289  inflight=0  oldest= 219s | in=10.0/s acked= 0.0/s redelivered=0 dlq=0 | most-delivered id=000295 x15
03:01:56 queue depth=1489  ready=1488  inflight=1  oldest= 239s | in=10.0/s acked= 0.0/s redelivered=0 dlq=0 | most-delivered id=000295 x17
```

`acked=0.0/s`, depth +50 every 5 seconds, `oldest` = the poison message's age.

**Answer to question 2: zero.** The queue hands out the oldest visible message first, and the oldest message is always `000295`. A pod that comes back from backoff claims it **as its very first message** and dies again. It never gets to the good reads. The bad message is at the head of the line, and it blocks everything behind it (*head-of-line blocking*).

**Answer to question 3:** the queue is in-memory. Restarting it "fixes" everything instantly by deleting the poison message, and 1,489 good meter reads with it. That fix will make it into the incident report.
</details>

## Why it happens

Message queues guarantee **at-least-once** delivery. If a consumer claims a message and doesn't ack it before the visibility timeout, the queue assumes the consumer died and gives the message to someone else. That's the right behavior for a consumer that crashed because of a node failure or OOM. It's the wrong behavior when the **message** is what crashed the consumer.

```python
while True:
    m = call("/claim")
    ...
    if MAX_ATTEMPTS and m["deliveries"] > MAX_ATTEMPTS:          # already failed too often:
        call(f"/deadletter?id={m['id']}&reason=exceeded+{MAX_ATTEMPTS}+attempts"); continue
    try:
        price(m["body"])                                         # float("-E-") -> ValueError
        call(f"/ack?id={m['id']}"); done += 1
    except Exception as e:
        print(f"ERROR msg={m['id']} delivery={m['deliveries']} body=...: {type(e).__name__}: {e}")
        if not CATCH_ERRORS:
            raise                                                # crash: the message is never acked
        if MAX_ATTEMPTS and m["deliveries"] >= MAX_ATTEMPTS:
            call(f"/deadletter?id={m['id']}&reason={type(e).__name__}")
        else:
            call(f"/nack?id={m['id']}")                          # let someone retry it (maybe it was transient)
```

The loop:

1. A consumer claims the poison message, raises, and the process exits without acking.
2. 10 seconds later the queue redelivers it to the next consumer that asks. That consumer crashes too.
3. Each crash makes the kubelet wait longer before restarting that container (CrashLoopBackOff, doubling up to 5 minutes).
4. Once every pod is in backoff, **nobody** consumes. Capacity drops from 30 reads/s to almost 0, while 10/s keep arriving.

Three design choices combine here:

- **Crash on bad input.** One bad record takes down the whole worker, along with any other messages it was holding.
- **Unlimited redelivery.** No limit on how often the queue will hand out a message that has never succeeded.
- **Oldest first.** Ordering is usually a feature (meter reads should be applied in order), but it means the poison message is always next in line.

Kubernetes' restart policy makes this look like an infrastructure problem (`CrashLoopBackOff`, `Exit Code: 1`). It's a **data** problem. The fastest way to tell the two apart is to compare `--previous` logs across replicas: same input, same crash.

## Fix it

```bash
kubectl apply -f practice/extreme/x07-poison-message/fixed.yaml
kubectl -n practice-x07 rollout status deploy/meter-ingest
```

Don't restart the queue. You want its backlog and its evidence. Only the consumers change:

| | Broken | Fixed | Why |
|---|---|---|---|
| `CATCH_ERRORS` | off | **on** | A bad message fails **that message**, not the process. The consumer logs it, `nack`s it, and moves on. |
| `MAX_ATTEMPTS` | unlimited | **3** | After 3 failed deliveries, the message goes to the **dead-letter queue**, where a human can look at it. Retries are still allowed for errors that might be transient. |

<details>
<summary>What you should find</summary>

The first claim after the rollout sees `deliveries=19`, which is over the limit, so the message goes straight to the DLQ. Then the backlog drains at the consumers' full ~28 reads/s, while 10/s keep arriving:

```
03:02:14   redeliver id=000295 deliveries=19 (visibility timeout expired, never acked)
03:02:14   dead-lettered id=000295 after 19 deliveries: exceeded 3 attempts
03:02:17 queue depth=1626  ready=1623  inflight=3  oldest= 163s | in=10.0/s acked=12.4/s redelivered=1 dlq=1 | ...
03:02:27 queue depth=1362  ready=1359  inflight=3  oldest= 136s | in=10.0/s acked=27.0/s redelivered=0 dlq=1 | ...
03:02:47 queue depth=1007  ready=1004  inflight=3  oldest= 101s | in=10.0/s acked=27.6/s redelivered=0 dlq=1 | ...
03:03:07 queue depth=649   ready=646   inflight=3  oldest=  65s | in=10.0/s acked=28.2/s redelivered=0 dlq=1 | ...
(~03:03:55) queue depth=1     ready=0     inflight=1  oldest=   0s | in=10.0/s acked=10.0/s redelivered=0 dlq=1 | ...
```

From 1,639 messages to empty in about 100 seconds. The DLQ holds exactly one message, the bad read:

```
$ kubectl -n practice-x07 exec deploy/queue -- wget -qO- http://127.0.0.1:8080/dlq
[{"id": "000295", "body": {"meter": "M-0417", "class": "commercial", "kwh": "-E-", "interval": "15m"}, "deliveries": 19, "reason": "exceeded 3 attempts"}]
```

Now send another bad read (`kubectl -n practice-x07 delete job bad-meter-read`, then apply `poison.yaml` again). This time it never takes a pod down:

```
03:06:16   redeliver id=000191 deliveries=2 (nacked by consumer)
03:06:18   redeliver id=000191 deliveries=3 (nacked by consumer)
03:06:18   dead-lettered id=000191 after 3 deliveries: ValueError
03:06:22 queue depth=2     ready=1     inflight=1  oldest=   0s | in=10.0/s acked=10.0/s redelivered=1 dlq=1 | ...

[pod/meter-ingest-...-wwmk9] ERROR msg=000191 delivery=1 body={... "kwh": "-E-" ...}: ValueError: could not convert string to float: '-E-'
[pod/meter-ingest-...-r8hcq] ERROR msg=000191 delivery=2 body={... "kwh": "-E-" ...}: ValueError: could not convert string to float: '-E-'
[pod/meter-ingest-...-wwmk9] ERROR msg=000191 delivery=3 body={... "kwh": "-E-" ...}: ValueError: could not convert string to float: '-E-'
```

Three attempts in two seconds, then dead-lettered. `RESTARTS` stays at 0 and `acked` never drops below 10/s.

(In that capture we had just restarted the queue, so ids started over. Also note the burst of `visibility timeout expired` redeliveries during the consumer rollout: pods that were killed mid-message never acked, so their messages were delivered again. That's at-least-once delivery working as designed, and the reason consumers must be idempotent. See X08.)
</details>

### Before / after (measured)

| | Crash on error, unlimited redelivery | Catch + max 3 attempts + DLQ |
|---|---|---|
| Consumer restarts from one bad read | 3 pods, 4 to 5 restarts each in 4 min, all in CrashLoopBackOff | **0** |
| Good reads acked during the incident | 10/s → **0/s** | **10/s** throughout |
| Queue depth 4 minutes after the bad read | **1,489** and climbing 10/s | **1 to 2** |
| Time from bad read to dead-lettered | never | **~2 s** |
| Backlog of 1,639 drained after the fix in | | ~100 s (at ~28 reads/s) |

Your timings will vary with your laptop and the kubelet's backoff state. The shape won't.

## Takeaways

- **The same message id in every replica's `--previous` logs means a poison message.** Before debugging the code or the cluster, compare the crashing input across pods.
- **At-least-once delivery + crash-on-bad-input = a crash loop that hops between replicas.** Adding replicas doesn't help: each one takes its turn dying.
- **Bound redelivery.** Every queue consumer needs a max-attempts limit and a dead-letter queue (SQS redrive policy, RabbitMQ dead-letter exchange, Kafka DLT topic, Service Bus `MaxDeliveryCount`). Unlimited redelivery means "retry this until something changes," and for bad data nothing ever will.
- **Catch errors per message, not per process.** One record must never be able to take down the worker.
- **CrashLoopBackOff can turn a partial outage into a total one.** The backoff exists to protect the node, but for a consumer it means "stop consuming for up to 5 minutes."
- **Alert on DLQ depth and on queue age** (`oldest`), not just consumer health. A DLQ nobody looks at is the same as deleting data.
- **Don't fix a queue by restarting it.** An in-memory or non-durable queue that "recovers" on restart has just thrown away your backlog.

## Seen in the wild

Poison messages are a classic incident in any queue-driven pipeline: a record with an unexpected null, an encoding the parser can't handle, or a payload larger than a buffer is redelivered forever and stalls an entire consumer group. On Kafka it often shows up as one partition's lag growing while the others are fine, because the consumer keeps re-reading the same offset. Teams usually discover they have no DLQ only after the first one, and the post-incident action item is almost always "add max delivery count + DLQ + an alert on DLQ depth."

## Clean up

```bash
kubectl delete namespace practice-x07
```
