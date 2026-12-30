# X09: The Format Change That Only Breaks During the Rollout

**Difficulty:** Extreme · **Time:** ~45 min · **Concepts:** rolling updates, mixed-version windows, wire-format compatibility, silent data corruption, reconciliation, expand/contract (parallel change), tolerant readers, schema versions

> **Signature:** for about one minute, while the release rolls out, errors appear in old producer pods (`meter-api v1 ... rejected= 4.8/s`) and new consumer pods (`KeyError: 'unit'`). Then the rollout finishes, every pod is green, every log says `errors= 0.0/s`, and the dashboards look normal. But during that minute the old consumer pods silently read watt-hours as kilowatt-hours. The reconciliation shows `kWh sent=6,713 billed=900,891` (+894,000 kWh, 134x), and 340 meter reads are gone. The data stays wrong after the rollout ends, and rolling back does it all again.

## The story

It's the week before the bill run. The metering team ships "release 2.0": `meter-api` now sends readings as integer watt-hours with an explicit unit, which is more precise and removes float rounding. `usage-aggregator` gets a matching parser. Both changes went into one pull request, were reviewed and tested together in staging (where everything was deployed at once), and are released together by one pipeline.

The rollout takes a minute. A few 400s show up in the deploy channel and then stop, and they get written off as "transient, during the rollout."

Two weeks later, a commercial customer gets a usage bill for 2,900 kWh in a single 15-minute interval, an average draw of 11.6 MW. Their meter is rated for 200 kW.

## The system

```
  meter-api x3  ──POST /reading──▶  usage-aggregator x3  ──▶  usage-store
  (producer)       (Service,          (consumer: parse,          billing totals
                    load-balanced)      add kWh to bill)          + reconciliation:
       │                                                           "what the meters sent"
       └──────────── /sent (what I sent, in kWh) ────────────▶     vs "what we billed"

  v1 wire format:  {"meter": "M-0495", "usage": 0.966}                          usage = kWh (implicit)
  v2 wire format:  {"schema": 2, "meter": "M-0495", "usage": 966, "unit": "Wh"}  usage = Wh
```

Both Deployments have 3 replicas, `maxSurge: 1`, `maxUnavailable: 0`, and `minReadySeconds: 15`. That means a rollout replaces one pod about every 17 seconds, and old and new versions run side by side for about a minute.

| Knob | Where | Values | Meaning |
|---|---|---|---|
| `FORMAT` | meter-api | `v1`, `v2` | Wire format the producer sends. |
| `PARSER` | usage-aggregator | `v1`, `v2`, `tolerant` | `v1`: usage is kWh. `v2`: requires `unit`, usage is Wh. `tolerant`: looks at `schema` (default 1) and handles both. |
| `version` label | both | | Shows which pod runs what: `kubectl get pods -L version`. |

These are the parts of the code that matter:

```python
# meter-api
def encode(meter, kwh):
    if FORMAT == "v1":
        return {"meter": meter, "usage": round(kwh, 3)}                        # usage in kWh (implicit!)
    return {"schema": 2, "meter": meter, "usage": round(kwh * 1000), "unit": "Wh"}   # v2: integer Wh

# usage-aggregator
def parse_v1(msg):
    return msg["meter"], float(msg["usage"])                         # v1: usage is kWh

def parse_v2(msg):
    assert msg["unit"] == "Wh", f"unknown unit {msg['unit']}"        # v2: usage is Wh, unit is required
    return msg["meter"], msg["usage"] / 1000

def parse_tolerant(msg):                                             # expand: accept BOTH, decide by version
    schema = msg.get("schema", 1)
    if schema == 1: return parse_v1(msg)
    if schema == 2: return parse_v2(msg)
    raise ValueError(f"unsupported schema {schema}")
```

## Baseline

```bash
kubectl apply -f practice/extreme/x09-rolling-schema/app.yaml
kubectl -n practice-x09 rollout status deploy/meter-api
kubectl -n practice-x09 logs -f deploy/usage-store                                   # terminal 1: reconciliation
kubectl -n practice-x09 get pods -L version -w                                       # terminal 2
```

```
recon reads sent=1313 billed=1301 missing=12   | kWh sent=2,315 billed=2,296 drift=-0.8% | last 5s: billed/sent=   1.01x largest-15min-read=3.0kWh
```

`missing` and `drift` are never exactly 0, because about a second's worth of reads is always in flight. A dozen reads and under 1% (falling over time) is normal. Interval reads are 0.5 to 3 kWh.

## Break it

Ship release 2.0, both services at once:

```bash
kubectl apply -f practice/extreme/x09-rolling-schema/release-v2.yaml
```

Watch for two minutes. In a third terminal, check pod logs repeatedly while the rollout is running (old pods disappear, and their logs go with them):

```bash
kubectl -n practice-x09 logs -l app=meter-api --prefix --tail=1
kubectl -n practice-x09 logs -l app=usage-aggregator --prefix --tail=3
```

## Investigate

1. Which pods log errors: old or new, producer or consumer?
2. Which pods log no errors but are doing something wrong?
3. After the rollout finishes, is anything still broken? How would you know?

<details>
<summary>What you should find</summary>

Captured on the workshop cluster. Release applied at 03:26:49 and the rollout finished about 03:27:52.

**Reconciliation** (`usage-store`):

```
03:26:50 recon reads sent=1615 billed=1602 missing=13   | kWh sent=2,865 billed=2,843 drift=-0.8%      | last 5s: billed/sent=   0.99x largest-15min-read=3.0kWh
03:26:55 recon reads sent=1796 billed=1774 missing=22   | kWh sent=3,204 billed=50,609 drift=+1479.8%  | last 5s: billed/sent= 141.07x largest-15min-read=2,933.0kWh
03:27:10 recon reads sent=2351 billed=2233 missing=118  | kWh sent=4,158 billed=252,526 drift=+5972.6% | last 5s: billed/sent= 277.61x largest-15min-read=2,846.0kWh
03:27:30 recon reads sent=3122 billed=2840 missing=282  | kWh sent=5,525 billed=612,692 drift=+10990.1% | last 5s: billed/sent= 250.65x largest-15min-read=2,931.0kWh
03:27:50 recon reads sent=3801 billed=3461 missing=340  | kWh sent=6,713 billed=900,891 drift=+13319.3% | last 5s: billed/sent= 167.43x largest-15min-read=2,988.0kWh
03:27:55 recon reads sent=3952 billed=3613 missing=339  | kWh sent=6,975 billed=901,153 drift=+12820.1% | last 5s: billed/sent=   1.00x largest-15min-read=3.0kWh
03:28:30 recon reads sent=5007 billed=4667 missing=340  | kWh sent=8,819 billed=903,001 drift=+10139.2% | last 5s: billed/sent=   1.00x largest-15min-read=3.0kWh
```

Within a few seconds of the release (about 4 when we timed it), v1 aggregators were billing 15-minute reads of up to 2,933 kWh. Over about a minute, +894,000 kWh were billed that no meter sent, and 340 reads were lost. Then `billed/sent` goes back to `1.00x` and stays there, so unless you're watching the cumulative numbers, the system looks completely healthy again.

**Pods during the rollout** (a second run, same release):

```
[pod/meter-api-6dd66f88f9-lnmng] meter-api v1 sent=10.2/s ok= 7.6/s rejected= 2.4/s     <- OLD producer: errors
[pod/meter-api-6dd66f88f9-v4z8c] meter-api v1 sent=10.0/s ok= 5.2/s rejected= 4.8/s     <- OLD producer: errors
[pod/meter-api-7c8d9c457c-2v959] meter-api v2 sent= 9.8/s ok= 9.8/s rejected= 0.0/s     <- new producer: "fine"
[pod/usage-aggregator-d755d9d56-x6jtn] usage-aggregator PARSER=v1 accepted=13.2/s errors= 0.0/s   <- OLD consumer: "fine" (it isn't)
[pod/usage-aggregator-b8c55b8f4-7t67b] usage-aggregator PARSER=v2 accepted= 7.6/s errors= 2.4/s   <- NEW consumer: errors

[pod/usage-aggregator-b8c55b8f4-gkc6h] ERROR cannot parse reading {"meter": "M-0495", "usage": 0.966}: KeyError: 'unit'
```

| Producer → Consumer | What happens | Visible? |
|---|---|---|
| v1 → v1 | correct | |
| v2 → v2 | correct | |
| v1 → **v2** | `KeyError: 'unit'`, `400`, the read is dropped | yes, briefly: errors in new consumers, `rejected` in old producers |
| v2 → **v1** | `966` Wh is read as **966 kWh**, billed 1000x | no, there are zero errors anywhere |

**After the rollout,** every pod is v2 and all the logs show `errors= 0.0/s`. The 340 dropped reads and 894,000 phantom kWh are in the customers' bills.

**Rolling back makes it worse.** If you decide something went wrong and go back to v1 (`kubectl apply -f app.yaml`), you get another mixed-version minute with the roles reversed. When we measured it, that added +494,000 kWh and +573 lost reads (totals went from `missing=262 billed=919,453` to `missing=835 billed=1,413,451`).
</details>

## Why it happens

During a rolling update, old and new versions run at the same time for a while. With a load-balanced Service between them, every combination of producer version and consumer version talks to every other. Shipping both sides "together" doesn't help, because Kubernetes rolls each Deployment on its own schedule, pod by pod, and doesn't coordinate them.

So every release has to be compatible with the previous one, in both directions, for as long as the rollout (or a rollback) takes:

- **New consumer, old message** (backward compatibility): the v2 aggregator requires `unit` and gets a v1 message, so it fails with an error. This is the better of the two failures, because you can see it.
- **Old consumer, new message** (forward compatibility): the v1 aggregator doesn't know about `unit` or `schema`, so it ignores them, as most JSON parsers do by default, and reads `usage` as kWh. Changing the meaning of an existing field is the most dangerous kind of change, because an old reader can't tell that anything changed.

It's also hard to notice:

- Errors only show up during a ~1 minute window and only in some pods (the old ones are deleted afterwards, along with their logs).
- The corruption produces no errors at all.
- After the rollout, every per-pod and per-rate metric is normal. Only a cumulative reconciliation against an independent source of truth shows it.

## Fix it: expand, migrate, contract

The store's totals are already corrupted, so start over at v1:

```bash
kubectl delete namespace practice-x09
kubectl apply -f practice/extreme/x09-rolling-schema/app.yaml
kubectl -n practice-x09 rollout status deploy/meter-api
```

Then release in three separate steps, and let each one finish before you start the next.

```bash
# 1. EXPAND: a consumer that reads BOTH formats. Producers are still v1, so nothing changes yet.
kubectl apply -f practice/extreme/x09-rolling-schema/fixed-step1-consumer.yaml
kubectl -n practice-x09 rollout status deploy/usage-aggregator

# 2. MIGRATE: now switch the producer. Every consumer already understands v2 (it carries "schema": 2).
kubectl apply -f practice/extreme/x09-rolling-schema/fixed-step2-producer.yaml
kubectl -n practice-x09 rollout status deploy/meter-api

# 3. CONTRACT (optional, later): drop v1 support once no v1 message can still exist anywhere.
kubectl apply -f practice/extreme/x09-rolling-schema/fixed-step3-contract.yaml
kubectl -n practice-x09 rollout status deploy/usage-aggregator
```

| Step | Producers | Consumers | Mixed pairs during the rollout | Safe? |
|---|---|---|---|---|
| start | v1 | v1 | | |
| 1 | v1 | v1 + **tolerant** | v1→v1, v1→tolerant | yes |
| 2 | v1 + **v2** | tolerant | v1→tolerant, v2→tolerant | yes |
| 3 | v2 | tolerant + **v2-only** | v2→tolerant, v2→v2 | yes |

<details>
<summary>What you should find</summary>

This took three rollouts, with about 3 minutes of mixed versions in total (03:33:24 to 03:36:36):

```
03:33:27 recon reads sent=1303 billed=1303 missing=0    | kWh sent=2,275 billed=2,281 drift=+0.3% | ... largest-15min-read=3.0kWh   <- step 1 starts
03:34:42 recon reads sent=3552 billed=3543 missing=9    | kWh sent=6,187 billed=6,171 drift=-0.2% | ... largest-15min-read=3.0kWh   <- step 2 rolling
03:35:42 recon reads sent=5647 billed=5641 missing=6    | kWh sent=9,850 billed=9,842 drift=-0.1% | ... largest-15min-read=3.0kWh   <- step 3 rolling
03:36:42 recon reads sent=7454 billed=7449 missing=5    | kWh sent=13,002 billed=12,995 drift=-0.1% | ... largest-15min-read=3.0kWh

[pod/meter-api-7c8d9c457c-bbx7b] meter-api v2 sent=10.0/s ok=10.0/s rejected= 0.0/s
[pod/usage-aggregator-5d779657cc-2bs76] usage-aggregator PARSER=v2 accepted= 8.4/s errors= 0.0/s
```

`missing` stays at the usual handful of in-flight reads, `drift` stays within ±0.3%, the largest read never goes above 3 kWh, and no pod logs an error at any point.
</details>

### Before / after (measured)

| | One-shot release (both at once) | Expand → migrate → contract |
|---|---|---|
| Mixed-version time | ~60 s | ~3 min (3 rollouts) |
| Errors logged | ~330 `KeyError: 'unit'` / `rejected` | **0** |
| Reads lost | **340** | **0** (5 in flight) |
| Phantom kWh billed | **+894,000** (134x what was sent) | **0** (drift −0.1%) |
| Largest 15-minute read billed | **2,997 kWh** | 3.0 kWh |
| A rollback afterwards | another **+494,000 kWh**, **+573** reads lost | step back one stage; every stage is compatible with its neighbours |

Your numbers will vary with your laptop and the exact rollout timing.

## Takeaways

- **Old and new versions will talk to each other during a rolling update.** Plan for every pairing, in both directions, including rollbacks.
- **Never change the meaning of an existing field.** Add a new field (`usage_wh`), or bump an explicit version (`schema: 2`) that old readers are coded to reject rather than silently reinterpret.
- **Version your messages from day one.** A version field is only useful if the first version of the consumer already checks it. Here, v1 consumers predate `schema` and ignore it.
- **Use expand / contract.** Deploy readers that accept old and new first, then writers that emit new, then (much later) remove the old. Each step is a separate release that can be safely rolled back to the one before.
- **The silent failures did more damage than the loud ones.** The `KeyError`s dropped 340 reads, while the silent misreads billed 894,000 kWh that didn't exist. Add sanity checks at the boundary (a 2,900 kWh 15-minute read for a 200 kW meter should be rejected).
- **Reconcile against an independent source.** Rates and error counts all looked normal after a minute. It took cumulative totals (sent vs billed) to show the damage.
- **Don't write off errors as transient because they happened during a rollout.** Find out what happened to those requests.

## Seen in the wild

Mixed-version incidents are common wherever producers and consumers deploy independently: queues, event streams, caches shared across versions, and RPC between services. Unit and meaning changes (cents vs dollars, seconds vs milliseconds, local vs UTC timestamps) are the classic silent-corruption variant, because old code still parses the value fine. That's why schema registries (Avro, Protobuf) enforce backward/forward-compatibility rules at publish time, and why "expand and contract" (also called parallel change) is the standard pattern for database and API migrations.

## Clean up

```bash
kubectl delete namespace practice-x09
```
