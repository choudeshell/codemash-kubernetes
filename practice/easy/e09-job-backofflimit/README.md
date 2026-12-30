# E09: The Nightly Import That Gave Up

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** Jobs, `backoffLimit`, `BackoffLimitExceeded`, `restartPolicy: Never`, `ttlSecondsAfterFinished`

> **Signature:** `kubectl get jobs` shows `STATUS Failed`, `COMPLETIONS 0/1`. There are `backoffLimit + 1` pods, all in `Error` (exit code 1). The Job's events end with `BackoffLimitExceeded: Job has reached the specified backoff limit`. The logs show the real cause.

## The story

Every night a Job imports the latest utility tariffs (rates per kWh) so tomorrow's invoices are priced correctly. This morning, invoices for every Lakeshore Electric site are priced at the old rate. Nobody got paged, because a failed Job doesn't page anyone unless you set that up. The pods aren't crash-looping either. They just stopped.

## Break it

```bash
kubectl apply -f practice/easy/e09-job-backofflimit/broken.yaml
kubectl get jobs,pods -n practice-e09 -w        # takes ~1 minute to give up; Ctrl-C when STATUS says Failed
```

## Investigate

```bash
kubectl get jobs -n practice-e09
kubectl describe job tariff-import -n practice-e09               # Backoff Limit, Pods Statuses, Events
kubectl get pods -n practice-e09
kubectl logs -n practice-e09 job/tariff-import                   # logs from one of the Job's pods
kubectl describe pod -n practice-e09 -l job-name=tariff-import   # Exit Code
```

<details>
<summary>What you should find</summary>

```
NAME                      STATUS   COMPLETIONS   DURATION   AGE
job.batch/tariff-import   Failed   0/1           65s        65s

NAME                      READY   STATUS   RESTARTS   AGE
pod/tariff-import-bll5n   0/1     Error    0          34s
pod/tariff-import-ppx4r   0/1     Error    0          54s
pod/tariff-import-wk26g   0/1     Error    0          65s
```

There are three pods: the first try plus `backoffLimit: 2` retries. With `restartPolicy: Never`, every retry is a **new pod**, and the failed ones stay around so you can read their logs. (With `OnFailure`, the same pod restarts in place and older logs are gone.) The AGE gaps are ~10s, then ~20s, because retries back off exponentially.

`describe job`:

```
Backoff Limit:    2
Pods Statuses:    0 Active (0 Ready) / 0 Succeeded / 3 Failed
Events:
  Normal   SuccessfulCreate      70s   job-controller  Created pod: tariff-import-wk26g
  Normal   SuccessfulCreate      59s   job-controller  Created pod: tariff-import-ppx4r
  Normal   SuccessfulCreate      39s   job-controller  Created pod: tariff-import-bll5n
  Warning  BackoffLimitExceeded  37s   job-controller  Job has reached the specified backoff limit
```

`BackoffLimitExceeded` tells you that it gave up, but not why. For that you need the logs:

```
Found 3 pods, using pod/tariff-import-wk26g
tariff-import: loading /app/tariffs.csv
  RES-STD-01   Keystone Power   0.1412 $/kWh
  COM-TOU-02   Keystone Power   0.1187 $/kWh
Traceback (most recent call last):
  File "/app/import_tariffs.py", line 6, in <module>
    rate = float(row["rate_per_kwh"])   # blows up on anything that isn't a number
           ^^^^^^^^^^^^^^^^^^^^^^^^^^
ValueError: could not convert string to float: 'TBD'
```

```
      Reason:       Error
      Exit Code:    1
```

Exit code 1 with reason `Error` means the **app** exited non-zero. Kubernetes didn't kill it (that would be 137). This is a data problem: one row has `TBD` where a rate should be. Retrying won't help when the failure is the same every time, so you end up with three copies of the same traceback.
</details>

## Fix it

The data is fixed in `fixed.yaml`. First, see what happens if you just apply it:

```bash
kubectl apply -f practice/easy/e09-job-backofflimit/fixed.yaml
kubectl get jobs -n practice-e09
```

```
configmap/tariff-import configured
job.batch/tariff-import configured
NAME            STATUS   COMPLETIONS   DURATION   AGE
tariff-import   Failed   0/1           73s        73s
```

It says `configured`, and the Job is still `Failed`. **A finished Job never runs again.** Apply only updated the fields it's allowed to change (the ConfigMap, and `ttlSecondsAfterFinished` on the Job). The pod template of a Job is immutable, so to rerun it you have to delete it and create it again:

```bash
kubectl delete job tariff-import -n practice-e09
kubectl apply -f practice/easy/e09-job-backofflimit/fixed.yaml
kubectl wait --for=condition=complete job/tariff-import -n practice-e09 --timeout=60s
kubectl logs -n practice-e09 job/tariff-import
```

```
job.batch/tariff-import condition met
tariff-import: loading /app/tariffs.csv
  RES-STD-01   Keystone Power   0.1412 $/kWh
  COM-TOU-02   Keystone Power   0.1187 $/kWh
  COM-DEM-03   Lakeshore Electric 0.1034 $/kWh
  IND-HV-04    Lakeshore Electric 0.0893 $/kWh
tariff-import: imported 4 tariffs
```

`fixed.yaml` also sets `ttlSecondsAfterFinished: 600`. Ten minutes after the Job finishes (succeeded **or** failed), Kubernetes deletes the Job and its pods. Without it, finished Jobs pile up forever. CronJobs handle this with `successfulJobsHistoryLimit` / `failedJobsHistoryLimit` instead. Make the TTL long enough that someone can still read the logs of a failed run.

## Takeaways

- Start with `kubectl get jobs`, then use `describe job` to see how many tries it made and whether it gave up, and `logs job/<name>` to see why. `BackoffLimitExceeded` is only the symptom.
- `backoffLimit` counts retries, so N means N+1 attempts, with exponential backoff (10s, 20s, 40s, …) between them.
- `restartPolicy: Never` keeps each failed pod and its logs. `OnFailure` reuses one pod and keeps less history.
- Once a Job is Failed (or Complete), re-applying won't rerun it. Delete and recreate it, or create a new one with a new name.
- `ttlSecondsAfterFinished` cleans up finished Jobs for you. Pick a TTL that leaves time to debug.

## Clean up

```bash
kubectl delete namespace practice-e09
```
