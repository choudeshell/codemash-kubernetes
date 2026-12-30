# X07: The Poison Message

**Difficulty:** Extreme · **Time:** ~45 min · **Concepts:** at-least-once delivery, visibility timeouts, redelivery, CrashLoopBackOff, head-of-line blocking, dead-letter queues, max delivery attempts

> **Signature:** one malformed meter read kills every consumer in turn. `kubectl logs --previous` on each `meter-ingest` pod shows the same message id (`msg=000295`) with a climbing `delivery=` count. The queue logs `redeliver id=000295 deliveries=17`, all 3 consumers end up in `CrashLoopBackOff`, `acked` drops to 0/s, and `depth` climbs by 10 per second (1,489 after 4 minutes) while 10,000 good reads wait behind one bad one.

## The story

It's three days before the month-end bill run. Meter reads stream in from the AMI head-end at 10 per second, and three `meter-ingest` workers price each read against the tariff and write it to the customer's usage history.

At 02:58 one commercial meter, M-0417, has a firmware fault and reports its register as `"-E-"` instead of a number. The head-end forwards it like any other read.

By 03:00 all three ingest pods are in `CrashLoopBackOff`. By morning there are 300,000 reads in the backlog and usage history is 8 hours stale, so the bill run can't start. The on-call engineer restarts the pods, which crash again within seconds, and then restarts the queue. That "works", but only because the queue was in-memory and the restart deleted the bad read along with 300,000 good ones.

## The system

```
  meter-headend ──10 reads/s──▶  queue (in-memory, SQS-style)  ◀── claim ── meter-ingest  x3
                                  - claim: oldest visible message,            (~100ms per read,
                                    invisible for VISIBILITY_S=10s             ~30 reads/s total)
                                  - ack:  delete it                          ── ack ──▶
                                  - not acked in 10s? visible again → redelivered
                                  - nack / deadletter
```

The code is plain Python in the `x07-code` ConfigMap, with these settings:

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

When it's healthy, everything published gets acked and the queue stays close to empty:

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

1. Do the three pods crash on different data or the same data?
2. Once a pod comes back from backoff, how many good reads does it process before it crashes again? Why?
3. What would restarting the queue do?

<details>
<summary>What you should find</summary>

Captured on the workshop cluster. Poison published at 02:57:56 and got id `000295`.

Every consumer's last log lines are about the same message:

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

The queue hands that message out every 10 seconds, to whichever consumer asks next:

```
02:58:07   redeliver id=000295 deliveries=2 (visibility timeout expired, never acked)
02:58:17   redeliver id=000295 deliveries=3 (visibility timeout expired, never acked)
02:58:27   redeliver id=000295 deliveries=4 (visibility timeout expired, never acked)
...
```

For the first minute it looks like a minor problem. Pods restart, but two of the three are always up, and acks keep pace:

```
02:58:31 queue depth=2     ready=0     inflight=2  oldest=  34s | in=10.0/s acked=10.0/s redelivered=1 dlq=0 | most-delivered id=000295 x4
```

Then CrashLoopBackOff catches up. Each crash doubles that pod's restart delay (10s, 20s, 40s, 80s...), and soon all three pods are waiting out their backoff at the same time:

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

At this point `acked=0.0/s`, the depth grows by 50 every 5 seconds, and `oldest` is the age of the poison message.

**Answer to question 2: zero.** The queue hands out the oldest visible message first, and the oldest message is always `000295`. A pod that comes back from backoff claims it as its very first message and dies again, so it never gets to the good reads. This is called *head-of-line blocking*: the bad message is at the front of the line and holds up everything behind it.

**Answer to question 3:** the queue is in-memory. Restarting it "fixes" everything instantly by deleting the poison message, but the 1,489 good meter reads go with it, and now you have a data-loss incident to write up.
</details>

## Why it happens

Message queues like this one guarantee at-least-once delivery. If a consumer claims a message and doesn't ack it before the visibility timeout, the queue assumes the consumer died and gives the message to someone else. That's what you want when a consumer crashed because of a node failure or OOM. It's not what you want when the message itself caused the crash.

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

Here's the loop that creates:

1. A consumer claims the poison message, raises, and the process exits without acking.
2. 10 seconds later the queue redelivers it to the next consumer that asks. That consumer crashes too.
3. Each crash makes the kubelet wait longer before restarting that container (CrashLoopBackOff, doubling up to 5 minutes).
4. Once every pod is in backoff, nothing is consuming. Capacity drops from 30 reads/s to almost 0, while 10/s keep arriving.

Three design choices combine here:

- **Crash on bad input.** One bad record takes down the whole worker, along with any other messages it was holding.
- **Unlimited redelivery.** The queue will keep handing out a message that has never succeeded, with no limit.
- **Oldest first.** Ordering is usually a feature (meter reads should be applied in order), but it means the poison message is always next in line.

Kubernetes' restart policy makes this look like an infrastructure problem (`CrashLoopBackOff`, `Exit Code: 1`), but the problem is in the data. The fastest way to tell is to compare `--previous` logs across replicas and see whether they all crashed on the same input.

## Fix it

```bash
kubectl apply -f practice/extreme/x07-poison-message/fixed.yaml
kubectl -n practice-x07 rollout status deploy/meter-ingest
```

Don't restart the queue, because you want to keep both the backlog and the evidence. Only the consumers change:

| | Broken | Fixed | Why |
|---|---|---|---|
| `CATCH_ERRORS` | off | **on** | A bad message no longer takes down the process. The consumer logs it, `nack`s it, and moves on. |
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

It goes from 1,639 messages to empty in about 100 seconds, and the only thing in the DLQ is the bad read:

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

It's dead-lettered after three attempts in two seconds. `RESTARTS` stays at 0 and `acked` never drops below 10/s.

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

Expect different timings depending on your laptop and the kubelet's backoff state, but the same overall behavior.

## Takeaways

- **If every replica's `--previous` logs show the same message id, you have a poison message.** Before debugging the code or the cluster, compare the crashing input across pods.
- **Adding replicas doesn't help.** With at-least-once delivery and a consumer that crashes on bad input, the crash loop just moves from one replica to the next.
- **Put a limit on redelivery.** Every queue consumer needs a max-attempts limit and a dead-letter queue (SQS redrive policy, RabbitMQ dead-letter exchange, Kafka DLT topic, Service Bus `MaxDeliveryCount`). Unlimited redelivery means retrying until something changes, and bad data isn't going to change.
- **Catch errors per message.** A single bad record shouldn't be able to take down the worker.
- **CrashLoopBackOff can turn a partial outage into a total one.** The backoff is there to protect the node, but for a consumer it means not consuming anything for up to 5 minutes.
- **Alert on DLQ depth and on queue age** (`oldest`), not just consumer health. If nobody looks at the DLQ, you may as well be deleting the data.
- **Don't fix a queue by restarting it.** If an in-memory or non-durable queue "recovers" on restart, that's because it threw away your backlog.

## Seen in the wild

Poison messages turn up in all kinds of queue-driven pipelines. A record with an unexpected null, an encoding the parser can't handle, or a payload larger than a buffer is redelivered forever and stalls an entire consumer group. On Kafka it often shows up as one partition's lag growing while the others are fine, because the consumer keeps re-reading the same offset. Teams often find out they have no DLQ when the first one hits, and the post-incident action item is almost always "add max delivery count + DLQ + an alert on DLQ depth."

## Clean up

```bash
kubectl delete namespace practice-x07
```
