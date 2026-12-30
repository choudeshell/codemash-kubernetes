# E16: The Midnight Export That Ran at 8 PM

**Difficulty:** Easy · **Time:** ~10-15 min (includes a ~3 minute wait) · **Concepts:** CronJob schedules, `spec.timeZone`, `LAST SCHEDULE`, Job timestamps, UTC everywhere

> **Signature:** Nothing fails. The Job ran, `Complete 1/1`, but at the wrong time. `kubectl get cronjob` shows `TIMEZONE <none>`. Job `creationTimestamp`s are in UTC (`…T00:00:00Z`). The container's clock says `UTC`. `describe cronjob` says `Time Zone: <unset>`.

## The story

The nightly invoice export is supposed to run at **midnight Eastern**, after the last meter reads of the day arrive. It was moved from a Linux box (whose crontab ran on Eastern time) to a CronJob, keeping `0 0 * * *`. The next morning the finance team asks why every invoice is missing the evening's usage. It turns out the export ran at **8:00 PM** Eastern, four hours early, and it will run at 7:00 PM once daylight saving time ends.

## Break it

```bash
kubectl apply -f practice/easy/e16-cronjob-timezone/broken.yaml
kubectl get cronjob -n practice-e16
```

Rather than wait for midnight, run it on demand to see what time the Job thinks it is:

```bash
kubectl create job manual-run --from=cronjob/invoice-export -n practice-e16
kubectl logs -n practice-e16 job/manual-run
```

## Investigate

```bash
kubectl describe cronjob invoice-export -n practice-e16                     # Schedule and Time Zone
kubectl get jobs -n practice-e16 -o custom-columns='NAME:.metadata.name,CREATED:.metadata.creationTimestamp'
kubectl explain cronjob.spec.timeZone
```

### Stage 2: watch it happen (about 3 minutes)

`watch-it.yaml` has two CronJobs with the same schedule. One has no `timeZone`, and the other has `timeZone: "America/New_York"`.

1. Open `practice/easy/e16-cronjob-timezone/watch-it.yaml`.
2. Look at your **local** clock. Edit **both** `schedule:` lines to `"MINUTE HOUR * * *"` about 3 minutes from now, in 24-hour time. For example, if it's 14:32, use `"35 14 * * *"`.
3. If you're not in US Eastern time, change `timeZone:` to your IANA zone (`America/Chicago`, `Europe/London`, …). If your local time is currently the same as UTC (London in winter, for example), both will fire and you won't see a difference.
4. Apply and watch:

```bash
kubectl apply -f practice/easy/e16-cronjob-timezone/watch-it.yaml
kubectl get cronjob,jobs -n practice-e16 -w        # Ctrl-C a minute after your chosen time
```

<details>
<summary>What you should find</summary>

Stage 1:

```
NAME             SCHEDULE    TIMEZONE   SUSPEND   ACTIVE   LAST SCHEDULE   AGE
invoice-export   0 0 * * *   <none>     False     0        <none>          0s
```

```
invoice-export: container clock says 2026-10-03 02:53:43 UTC
invoice-export: exporting invoices for meter reads up to now
```

This was run at 10:53 PM Eastern on Oct 2, and the container thinks it's 02:53 **UTC on Oct 3**. `TIMEZONE <none>` means the schedule is interpreted in the kube-controller-manager's local time zone, which is **UTC** on k3s and every managed Kubernetes service you'll use. `0 0 * * *` = 00:00 UTC = 20:00 EDT (19:00 EST).

Stage 2, a minute after the chosen time (scheduled for 22:56 Eastern):

```
NAME                           SCHEDULE      TIMEZONE           SUSPEND   ACTIVE   LAST SCHEDULE   AGE
cronjob.batch/export-no-tz     56 22 * * *   <none>             False     0        <none>          5m15s
cronjob.batch/export-with-tz   56 22 * * *   America/New_York   False     0        3m15s           5m15s

NAME                                STATUS     COMPLETIONS   DURATION   AGE
job.batch/export-with-tz-29849936   Complete   1/1           3s         3m15s
```

The schedule string is the same, but the results aren't. `export-with-tz` fired at 22:56 Eastern. `export-no-tz` didn't fire, because it's waiting for 22:56 **UTC**, which is 6:56 PM Eastern tomorrow. Its `LAST SCHEDULE` stays `<none>` and `describe` shows `Time Zone: <unset>` and `Events: <none>`. When a CronJob "never runs" and has no events, it's often just waiting on a different clock than yours.

`LAST SCHEDULE` is relative ("3m15s ago"). For the real time, read the Job's timestamp:

```
NAME                      CREATED
export-with-tz-29849936   2026-10-03T02:56:00Z
```

The `Z` means UTC, so 02:56Z = 22:56 EDT. Kubernetes timestamps are always UTC, so convert before you tell someone "it ran at 2:56."

And the log from the Job that ran on Eastern time:

```
export-with-tz ran at 02:56:00 UTC
```

**`spec.timeZone` changes when the Job is created, not the container's clock.** The container is still on UTC. If your app formats "today's date" for a file name, it needs its own `TZ` env var (if the image has zone data) or should work in UTC on purpose.
</details>

## Fix it

```bash
kubectl apply -f practice/easy/e16-cronjob-timezone/fixed.yaml
kubectl get cronjob invoice-export -n practice-e16
```

```
NAME             SCHEDULE    TIMEZONE           SUSPEND   ACTIVE   LAST SCHEDULE   AGE
invoice-export   0 0 * * *   America/New_York   False     0        <none>          5m45s
```

These don't work (tested on this cluster with `--dry-run=server`):

```
schedule: "CRON_TZ=America/New_York 0 0 * * *"
The CronJob "invoice-export" is invalid: spec.schedule: Invalid value: "CRON_TZ=America/New_York 0 0 * * *": cannot use TZ or CRON_TZ in schedule, use timeZone field instead

timeZone: "Eastern"
The CronJob "invoice-export" is invalid: spec.timeZone: Invalid value: "Eastern": unknown time zone Eastern
```

There's also one that's accepted but wrong. `timeZone: "EST"` is valid, but it's a fixed UTC-5 offset with no daylight saving time, so from March to November your "midnight" job runs at 1:00 AM. Use a city-based IANA name like `America/New_York`.

## Seen in the wild

Usually it's a crontab moved from a server set to local time, or a schedule written by someone who thought in local time and never checked what zone the controller uses. It's often not noticed until a report is short or a job overlaps business hours, and then it shifts by an hour twice a year when DST changes. The `timeZone` field only became stable in Kubernetes 1.27, so many older manifests and blog posts "fix" this by doing UTC math in the schedule, which breaks again at the next DST change.

## Takeaways

- A CronJob without `spec.timeZone` runs on the controller's clock, which is UTC in practice. Check the `TIMEZONE` column.
- Set `timeZone:` with an IANA city name (`America/New_York`) and DST is handled for you. Avoid `EST`/`PST` style names.
- Kubernetes timestamps (`creationTimestamp`, `lastScheduleTime`) are UTC (`…Z`).
- `kubectl create job --from=cronjob/<name>` runs a CronJob's template right now. That's great for testing the Job, but it says nothing about the schedule.
- `timeZone` affects scheduling only. The container's clock is still UTC.

## Clean up

```bash
kubectl delete namespace practice-e16
```
