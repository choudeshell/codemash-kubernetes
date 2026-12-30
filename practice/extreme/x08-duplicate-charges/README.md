# X08: Duplicate Charges: Misaligned Timeouts and No Idempotency

**Difficulty:** Extreme · **Time:** ~45 min · **Concepts:** timeout ordering, retries of non-idempotent operations, abandoned work, deadline propagation, idempotency keys, at-least-once vs exactly-once effects

> **Signature:** customers see failures, but the ledger shows the same invoice charged two or three times. After one minute of a slow `payments` service, billrun reports ~60% of auto-pays failed, yet every invoice was charged, 184 of 370 more than once (139 of them three times), and customers were overbilled by $153,699.84. `payments` logs `charged INV-ELE-00126 $507.92 after 3.0s, but the caller already hung up`, about 7 times per second.

## The story

It's the month-end bill run. Auto-pay customers are charged by `billrun` → `gateway` → `payments`, four invoices a second. Each team set its timeouts independently, and each choice looks sensible on its own. The gateway team took "2 s per attempt, 2 retries" from a best-practices blog post, and the billrun team picked 5 seconds.

At 03:16 the card processor slows down and authorizations take about 2.5 seconds. For a minute, the billrun dashboard shows 60% failures. The next morning the call center is flooded with customers whose payment "failed" but who were charged two or three times. Some of them were charged three times and also got a "your payment failed" email.

## The system

```
  billrun ──────────────▶ gateway ─────────────────────────▶ payments ───▶ ledger (sqlite)
  4 invoices/s            per attempt: 2s timeout             authorize card (WORK_MS 200
  client timeout 5s       retries: 2 (3 attempts = 6s!)         + SLOW_MS fault, ±50%)
                          no idempotency key                  then INSERT the charge
                          no deadline passed down             keeps going even if the caller left
```

The services are plain Python in the `x08-code` ConfigMap. Here's what you can adjust:

| Knob | Where | Broken value | What it does |
|---|---|---|---|
| `CLIENT_TIMEOUT_S` | billrun | `5` | How long the bill run waits for one payment. |
| `ATTEMPT_TIMEOUT_MS` | gateway | `2000` | Per-attempt timeout to payments. |
| `RETRIES` | gateway | `2` | Extra attempts after a timeout/error (3 attempts = up to 6 s). |
| `TOTAL_BUDGET_MS` | gateway | `0` (none) | Cap on all attempts together. |
| `DEADLINE_PROPAGATION` | gateway | `off` | Send `X-Deadline-Ms: <how long I'll wait>` to payments. Payments won't commit a charge after that deadline. |
| `IDEMPOTENCY` | gateway, payments | `off` | Gateway sends one `Idempotency-Key` per payment and reuses it on retries. Payments stores it with the charge and returns the original result for a repeat. |
| `/fault?slow_ms=N` | payments | `0` | Fault knob (HTTP, so the in-memory ledger survives). Adds N ms ±50% per charge. |

`GET /ledger` on payments reports charges, distinct invoices, duplicates and dollars overbilled.

## Baseline

```bash
kubectl apply -f practice/extreme/x08-duplicate-charges/app.yaml
kubectl -n practice-x08 rollout status deploy/payments
kubectl -n practice-x08 logs -f deploy/payments      # terminal 1
kubectl -n practice-x08 logs -f deploy/gateway       # terminal 2
kubectl -n practice-x08 logs -f deploy/billrun       # terminal 3
```

```
payments in= 4.0/s charged= 4.0/s nobody-listening= 0.0/s deadline-rejected= 0.0/s deduped= 0.0/s p50=201ms | LEDGER charges=115 invoices=115 DUPLICATES=0 overbilled=$0.00
gateway requests= 4.0/s attempts= 4.0/s ok= 4.0/s failed= 0.0/s attempt-timeouts= 0.0/s
billrun sent=120 paid_ok=116 | last 5s: ok=20 errors=0 {'ok': 20}
```

Each request makes one attempt and produces one charge.

## Break it

Slow down card authorization for one minute:

```bash
kubectl -n practice-x08 exec deploy/payments -- wget -qO- --post-data '' "http://127.0.0.1:8080/fault?slow_ms=2500"
# wait 60 seconds
kubectl -n practice-x08 exec deploy/payments -- wget -qO- --post-data '' "http://127.0.0.1:8080/fault?slow_ms=0"
kubectl -n practice-x08 exec deploy/payments -- wget -qO- http://127.0.0.1:8080/ledger
```

## Investigate

1. Billrun says payments failed. Were those customers charged?
2. Compare `in=` at payments with `requests=` at gateway. Where does the extra traffic come from?
3. Line up the three timeouts: billrun 5 s, gateway 3 × 2 s, payments ~1.4 to 4 s. Who gives up first, and what happens to the work below it?

```bash
kubectl -n practice-x08 logs deploy/payments | grep "hung up" | head
kubectl -n practice-x08 exec deploy/payments -- wget -qO- http://127.0.0.1:8080/ledger
```

<details>
<summary>What you should find</summary>

This was captured on the workshop cluster, with the fault on at 03:16:34 and off at 03:17:34.

**Billrun** is what the business sees. About 60% of payments fail with a client timeout:

```
03:16:43 billrun sent=140 paid_ok=109 | last 5s: ok=8 errors=10 {'ok': 8, 'timeout': 10}
03:17:03 billrun sent=220 paid_ok=143 | last 5s: ok=5 errors=14 {'timeout': 14, 'ok': 5}
03:17:33 billrun sent=340 paid_ok=189 | last 5s: ok=10 errors=14 {'timeout': 14, 'ok': 10}
```

**Gateway** turns 4 requests/s into ~10 attempts/s, and most of those attempts time out at 2 s:

```
gateway requests= 4.0/s attempts= 9.6/s ok= 2.4/s failed= 1.6/s attempt-timeouts= 7.2/s
gateway requests= 4.0/s attempts=10.4/s ok= 2.2/s failed= 1.6/s attempt-timeouts= 8.0/s
```

**Payments** finishes every one of those "timed out" attempts anyway and commits a charge. About 7 charges per second land after the caller has hung up (`nobody-listening`):

```
03:16:43 payments in= 9.0/s charged= 8.0/s nobody-listening= 5.8/s ... p50=2411ms | LEDGER charges=144 invoices=125 DUPLICATES=12 overbilled=$9,300.86
03:17:03 payments in=10.4/s charged=10.0/s nobody-listening= 7.6/s ... p50=2715ms | LEDGER charges=329 invoices=204 DUPLICATES=74 overbilled=$57,714.76
03:17:33 payments in=10.0/s charged=11.4/s nobody-listening= 8.8/s ... p50=2529ms | LEDGER charges=625 invoices=326 DUPLICATES=171 overbilled=$142,991.43
  charged INV-ELE-00126 $507.92 after 3.0s, but the caller already hung up
  charged INV-ELE-00131 $52.40 after 2.2s, but the caller already hung up
```

**The ledger afterwards:**

```json
{"charges": 693, "invoices": 370, "duplicate_invoices": 184, "extra_charges": 323,
 "overbilled_usd": 153699.84, "histogram": {"charged_3x": 139, "charged_2x": 45},
 "examples": [{"invoice": "INV-ELE-00330", "times_charged": 3}, ...]}
```

370 invoices were sent and all 370 were charged, so every "failed" payment went through at least once. 184 were charged more than once. Payments' own latency (p50 ~2.6 s) is well under billrun's 5 s, so with a single attempt every payment would have succeeded. It was the retries that turned slow payments into failed ones with up to three charges.
</details>

## Why it happens

There are three separate mistakes here, and it takes the combination to do this much damage:

**1. The timeouts are upside down.** The gateway will spend up to 3 × 2 s = 6 s on a payment, but billrun only waits 5 s, so the outer caller can give up while the gateway is still retrying for it. The gateway's 2 s attempt timeout is also shorter than payments' latency on an ordinary slow day, so slow attempts "fail" from the gateway's point of view even though they're about to succeed.

```
billrun   |-------- 5s --------|  gives up
gateway   |-- 2s --|-- 2s --|-- 2s --|        attempt 1, 2, 3 (each one a new charge)
payments  |--- 2.5s ---|                      attempt 1 commits ... nobody is listening
                   |--- 2.5s ---|             attempt 2 commits ... nobody is listening
                            |--- 2.5s ---|    attempt 3 commits ... billrun already left
```

**2. Timeouts don't cancel work.** A client timeout only stops the client from waiting. The server doesn't know that happened, so it finishes authorizing the card and inserts the charge. Most HTTP stacks (and most gRPC servers that ignore their context) behave this way.

**3. Charging isn't idempotent.** Each retry is a brand-new request. Payments has no way to know attempt 2 is the same payment as attempt 1, so it charges again.

Retries are only safe for operations that are idempotent, meaning that doing them twice has the same effect as doing them once. `GET /invoice` is idempotent. `POST /charge` isn't unless you build it that way.

Here's the relevant code from the gateway:

```python
key = str(uuid.uuid4())                       # ONE key per logical payment, reused on every retry
for attempt in range(1 + RETRIES):
    timeout = ATTEMPT_TIMEOUT / 1000
    if TOTAL_BUDGET:
        remaining = TOTAL_BUDGET / 1000 - (time.time() - t0)
        if remaining <= 0.05: break
        timeout = min(timeout, remaining)
    if PROPAGATE:   headers["X-Deadline-Ms"] = str(int(timeout * 1000))   # "I'll wait this long"
    if IDEMPOTENCY: headers["Idempotency-Key"] = key
    ...
```

And from payments:

```python
if key:
    row = db.execute("SELECT id FROM ledger WHERE idem_key=?", (key,)).fetchone()
    if row:                                            # already charged: return the same answer
        return self.reply(200, {"invoice": invoice, "charge_id": row[0], "replayed": True})
    if key in pending:                                 # same key still in progress elsewhere
        return self.reply(409, {"error": "in progress, retry later"})
time.sleep(...)                                        # authorize the card
if deadline and time.time() > deadline:                # caller has given up: don't commit
    return self.reply(504, {"error": "deadline exceeded, not charged"})
db.execute("INSERT INTO ledger (invoice, amount, idem_key, at) ...")   # idem_key is UNIQUE
```

(This is simplified slightly; see `payments.py` in `app.yaml`. In a real payment flow you'd check the deadline before you call the card network, and use the idempotency key with the processor too. Stripe, Adyen and most payment APIs accept one.)

## Fix it

```bash
kubectl apply -f practice/extreme/x08-duplicate-charges/fixed.yaml
kubectl -n practice-x08 rollout status deploy/gateway
```

| | Broken | Fixed | Why |
|---|---|---|---|
| billrun `CLIENT_TIMEOUT_S` | 5 | **12** | The outermost caller waits the longest... |
| gateway `TOTAL_BUDGET_MS` | none | **10000** | ...every layer's total fits inside its caller's timeout... |
| gateway `ATTEMPT_TIMEOUT_MS` | 2000 | **5000** | ...and a single attempt is longer than the callee's realistic slow-day latency, so a slow payment doesn't count as a failed one. |
| gateway `DEADLINE_PROPAGATION` | off | **on** | Tell payments how long we'll wait. Payments won't commit after that, so a timed-out attempt has no side effect. |
| gateway + payments `IDEMPOTENCY` | off | **on** | Retries carry the same key. Payments returns the original charge instead of making a new one. |

Now repeat the same trigger (`slow_ms=2500` for 60 s).

<details>
<summary>What you should find</summary>

The fault is the same, but no retries are needed, because one attempt now has 5 s to finish:

```
03:18:42 billrun sent=200 paid_ok=190 | last 5s: ok=20 errors=0 {'ok': 20}
03:19:12 billrun sent=320 paid_ok=308 | last 5s: ok=17 errors=0 {'ok': 17}
03:19:06 payments in= 4.0/s charged= 3.8/s nobody-listening= 0.0/s deadline-rejected= 0.0/s deduped= 0.0/s p50=3038ms | LEDGER charges=294 invoices=294 DUPLICATES=0 overbilled=$0.00
```

```json
{"charges": 360, "invoices": 360, "duplicate_invoices": 0, "extra_charges": 0, "overbilled_usd": 0}
```

Next, try a worse fault that's too slow even for the fixed timeouts: `slow_ms=6000` (each charge takes 3.2 to 9.2 s) for 60 s. Attempts do time out and retry this time, so deadlines and idempotency have to do the work:

```
03:19:46 payments in=10.0/s charged= 0.8/s nobody-listening= 0.0/s deadline-rejected= 3.4/s deduped= 5.4/s p50=4376ms | LEDGER charges=400 invoices=400 DUPLICATES=0 overbilled=$0.00
03:20:21 payments in= 9.4/s charged= 1.0/s nobody-listening= 0.0/s deadline-rejected= 3.4/s deduped= 4.8/s p50=4438ms | LEDGER charges=446 invoices=446 DUPLICATES=0 overbilled=$0.00
gateway requests= 4.0/s attempts=10.2/s ok= 1.4/s failed= 3.2/s attempt-timeouts= 3.2/s
03:20:17 billrun sent=580 paid_ok=433 | last 5s: ok=6 errors=16 {'ok': 6, 'http_504': 16}
```

```json
{"charges": 509, "invoices": 509, "duplicate_invoices": 0, "extra_charges": 0, "overbilled_usd": 0}
```

Payments really is too slow now, and billrun sees failures (`http_504`), but nobody gets charged twice. `deadline-rejected` means payments didn't charge because the caller had already stopped waiting. `deduped` means it had already seen that request, so it returned the original answer (or said it was still working on it). `nobody-listening` stays at 0, and every invoice was charged at most once. You can retry a failed payment tomorrow, but a double charge means a refund, a complaint, and possibly a regulator.
</details>

### Before / after (measured, 60 s of slow card authorization)

| | Broken | Fixed, same fault (2.5 s) | Fixed, worse fault (6 s) |
|---|---|---|---|
| Payments attempts per invoice | ~2.4 | **1.0** | ~2.4 (retries, but safe) |
| Billrun success during the fault | ~40% | **100%** | ~35% |
| Charges committed after the caller hung up | **~7/s** | **0** | **0** |
| Invoices charged more than once | **184 / 370** (139 three times) | **0** / 360 | **0** / 509 |
| Overbilled | **$153,699.84** | $0 | $0 |

The exact numbers depend on your laptop, but you'll keep getting duplicates until the fix is in.

## Takeaways

- **Timeouts must shrink as you go down the stack.** Outer caller > sum of inner attempts > a single attempt > the callee's realistic slow-day latency. If a layer gives up before the one below it, the work below is wasted or, worse, completes without anyone knowing.
- **A timeout doesn't cancel the work.** It only stops the caller from waiting. Propagate a deadline (gRPC does this natively; with HTTP use a header) and have the callee check it before any side effect.
- **Never retry a non-idempotent operation without an idempotency key.** Generate the key once per logical operation, reuse it on every retry, and store it in the same transaction as the side effect (here: a `UNIQUE` column on the ledger).
- **A timeout doesn't tell you whether the operation happened.** Design every write so that it's safe to try again.
- **At-least-once delivery + idempotent handling ≈ exactly-once effects.** In a distributed system, that's as close to exactly-once as you'll get.
- **Reconcile regularly.** A periodic `GROUP BY invoice HAVING COUNT(*) > 1` against the ledger would have caught this within minutes, well before the call center did.

## Seen in the wild

Double charges from client retries are common enough that payment APIs (Stripe, Adyen, Square, PayPal and others) all support an idempotency-key header, and their docs explain this same failure. The same pattern shows up wherever a write is retried by a gateway, service mesh, or SDK with default retry settings: duplicate orders, duplicate emails, duplicate ledger entries. Teams usually find out from customers or from finance reconciliation, because each service's own dashboard looked fine apart from "some timeouts."

## Clean up

```bash
kubectl delete namespace practice-x08
```
