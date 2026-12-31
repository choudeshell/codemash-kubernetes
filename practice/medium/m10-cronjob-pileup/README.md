# M 10: The CronJob That Ate the Namespace

**Difficulty:** Medium · **Time:** ~20-25 min (includes ~4 min of waiting) · **Concepts:** CronJob `concurrencyPolicy`, `activeDeadlineSeconds`, `startingDeadlineSeconds`, ResourceQuota

> **Signature:** `kubectl get cronjob` shows `ACTIVE 3` on an every-minute schedule. Overlapping `tariff-sync-*` Jobs are all `Running`. Meanwhile an **unrelated** Deployment in the same namespace can't roll out: its new ReplicaSet is `0/1 created`, with `FailedCreate ... forbidden: exceeded quota: team-budget, requested: requests.memory=64Mi, used: requests.memory=256Mi, limited: requests.memory=256Mi`.

## The story

`tariff-sync` pulls new utility rates every minute and used to finish in 20 seconds. Last week the utility's rates API slowed down, and each run now takes about 3 minutes. Nobody noticed, because the job still succeeds every time.

Then the invoice-api team tries to ship a hotfix, and their deploy just sits there. Nothing crashed and nothing is Pending, because there's no new pod at all. The two teams share one namespace, and one resource budget.

## Break it

```bash
kubectl apply -f practice/medium/m10-cronjob-pileup/broken.yaml
kubectl -n practice-m10 get cronjob,jobs -w        # watch for ~3-4 minutes, Ctrl-C once ACTIVE hits 3
```

Then ship the "hotfix":

```bash
kubectl -n practice-m10 rollout restart deploy/invoice-api
kubectl -n practice-m10 rollout status deploy/invoice-api --timeout=30s
```

## Investigate

```bash
kubectl -n practice-m10 get pods                         # where's the new invoice-api pod?
kubectl -n practice-m10 get rs                           # the new ReplicaSet: DESIRED 1, CURRENT 0
kubectl -n practice-m10 describe deploy invoice-api      # Conditions
kubectl -n practice-m10 describe rs <the-new-rs>         # Events
kubectl -n practice-m10 describe quota
kubectl -n practice-m10 get cronjob tariff-sync
kubectl -n practice-m10 get jobs
kubectl -n practice-m10 logs job/<oldest-running-job> --tail=3
kubectl -n practice-m10 get cronjob tariff-sync -o jsonpath='{.spec.concurrencyPolicy}'
```

<details>
<summary>What you should find</summary>

The rollout can't create a pod at all. A quota rejection happens at the API server, so there's never a pod object to describe. The error is on the ReplicaSet:

```
NAME                     DESIRED   CURRENT   READY   AGE
invoice-api-67b765b4f5   1         0         0       30s
invoice-api-7bdd48fbf    1         1         1       3m20s
```

```
Conditions:
  Type             Status  Reason
  Available        True    MinimumReplicasAvailable
  Progressing      True    NewReplicaSetCreated
  ReplicaFailure   True    FailedCreate
```

```
Warning  FailedCreate  replicaset-controller  Error creating: pods "invoice-api-67b765b4f5-2zbf9" is forbidden: exceeded quota: team-budget, requested: requests.memory=64Mi, used: requests.memory=256Mi, limited: requests.memory=256Mi
```

So who's using the budget?

```
Resource         Used   Hard
--------         ----   ----
requests.memory  256Mi  256Mi
```

```
NAME                        SCHEDULE    TIMEZONE   SUSPEND   ACTIVE   LAST SCHEDULE   AGE
cronjob.batch/tariff-sync   * * * * *   <none>     False     3        2s              2m50s

NAME                   STATUS    COMPLETIONS   DURATION   AGE
tariff-sync-29849919   Running   0/1           2m36s      2m36s
tariff-sync-29849920   Running   0/1           96s        96s
tariff-sync-29849921   Running   0/1           36s        36s
```

```
02:41:10 waiting on utility rates API... (140s)
02:41:20 waiting on utility rates API... (150s)
02:41:30 waiting on utility rates API... (160s)
```

One invoice-api pod (64Mi) plus 3 overlapping syncs (3 × 64Mi) comes to 256Mi, which is the whole quota. `concurrencyPolicy` is `Allow` (the default), so a 3-minute job on a 1-minute schedule always has 3 copies running.

It gets worse if you wait for the next minute. When the oldest sync finishes, the CronJob's next run grabs the freed 64Mi first, because the ReplicaSet controller is backing off after its failures:

```
Warning  FailedCreate      job/tariff-sync-29849922   Error creating: pods "tariff-sync-29849922-ppmgk" is forbidden: exceeded quota: team-budget, ...
Normal   Completed         job/tariff-sync-29849919   Job completed
Normal   SuccessfulCreate  job/tariff-sync-29849922   Created pod: tariff-sync-29849922-2f7zz
```

The batch job keeps winning that race, so the API deploy never gets its memory.
</details>

## Fix it

```bash
kubectl apply -f practice/medium/m10-cronjob-pileup/fixed.yaml
kubectl -n practice-m10 delete jobs --all                  # Forbid doesn't stop runs that are already going
kubectl -n practice-m10 rollout restart deploy/invoice-api # skips the old ReplicaSet's retry backoff
kubectl -n practice-m10 rollout status deploy/invoice-api
kubectl -n practice-m10 describe quota
```

The restart is there to save you a wait. The ReplicaSet controller doubles its delay after every failed create, so if you just freed the memory and waited, the next try could be as far off as the time you've already spent investigating. A new ReplicaSet starts with no backoff.

Then watch a couple of schedule ticks:

```bash
kubectl -n practice-m10 get cronjob,jobs -w                # ACTIVE never goes above 1
kubectl -n practice-m10 get events --field-selector reason=JobAlreadyActive
```

<details>
<summary>What you should see</summary>

```
NAME                        SCHEDULE    TIMEZONE   SUSPEND   ACTIVE   LAST SCHEDULE   AGE
cronjob.batch/tariff-sync   * * * * *   <none>     False     1        10s             7m58s

NAME                             STATUS     COMPLETIONS   DURATION   AGE
job.batch/tariff-sync-29849923   Complete   1/1           3m4s       3m10s
job.batch/tariff-sync-29849926   Running    0/1           6s         6s
```

Runs 29849924 and 29849925 were skipped, not queued:

```
Normal   JobAlreadyActive   cronjob/tariff-sync   Not starting job because prior execution is running and concurrency policy is Forbid
```
</details>

## Takeaways

- `concurrencyPolicy` defaults to `Allow`. Any job that can run longer than its interval will overlap, and the overlap grows as the job slows down. Decide deliberately between `Forbid` (skip) and `Replace` (kill the old run).
- `activeDeadlineSeconds` on the Job template caps a single run, so a hung run doesn't hold resources forever. `startingDeadlineSeconds` stops a burst of catch-up runs after an outage.
- A ResourceQuota rejection never creates a pod. Look at the ReplicaSet (or Job) events for `FailedCreate ... exceeded quota`, and at the Deployment's `ReplicaFailure` condition.
- Batch and serving workloads in the same namespace share its quota, so a noisy batch job can block deploys of things customers use. Give each its own namespace (or quota).
- Changing a CronJob's policy doesn't touch Jobs that are already running. You have to clean those up yourself.

## Clean up

```bash
kubectl delete namespace practice-m10
```
