# E19: The Script That Succeeded Itself Into a Crash Loop

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** workload kinds (Deployment vs Job/CronJob), `restartPolicy`, `CrashLoopBackOff` with exit code 0

> **Signature:** `STATUS` flips between `Completed` and `CrashLoopBackOff`, `RESTARTS` climbing, Deployment `0/1`. `describe`: `Last State: Terminated, Reason: Completed, Exit Code: 0`, and `Back-off restarting failed container`. The logs end with `done`. Nothing is wrong with the script.

## The story

The monthly usage rollup totals every meter's interval reads into the report finance uses to true up estimated bills. It's a 40-line Python script, but the team's deploy template only has Deployments, so it went out as one. The on-call engineer gets paged for `CrashLoopBackOff`, opens the logs, and finds a perfect run: `wrote report`, `done`. Meanwhile the report has been rewritten a dozen times.

## Break it

```bash
kubectl apply -f practice/easy/e19-oneshot-deployment/broken.yaml
kubectl get pods -n practice-e19 -w          # Ctrl-C after a minute
```

## Investigate

```bash
kubectl describe pod -n practice-e19 -l app=monthly-rollup        # State, Last State, Exit Code, Events
kubectl logs -n practice-e19 deploy/monthly-rollup --previous
kubectl get deploy monthly-rollup -n practice-e19 -o jsonpath='{.spec.template.spec.restartPolicy}'
```

<details>
<summary>What you should find</summary>

```
monthly-rollup-b98c49c66-2m688   0/1   Completed          1 (5s ago)    8s
monthly-rollup-b98c49c66-2m688   0/1   Completed          2 (19s ago)   25s
monthly-rollup-b98c49c66-2m688   0/1   CrashLoopBackOff   2 (18s ago)   41s
monthly-rollup-b98c49c66-2m688   0/1   Completed          3 (34s ago)   57s
monthly-rollup-b98c49c66-2m688   0/1   CrashLoopBackOff   3 (12s ago)   65s
```

```
    State:          Waiting
      Reason:       CrashLoopBackOff
    Last State:     Terminated
      Reason:       Completed
      Exit Code:    0
      Started:      Fri, 02 Oct 2026 23:04:53 -0400
      Finished:     Fri, 02 Oct 2026 23:04:55 -0400
    Restart Count:  3
Events:
  Normal   Started    17s (x4 over 67s)  kubelet  spec.containers{rollup}: Started container rollup
  Warning  BackOff    4s (x5 over 61s)   kubelet  spec.containers{rollup}: Back-off restarting failed container rollup in pod monthly-rollup-b98c49c66-2m688_practice-e19(…)
```

```
monthly-rollup: aggregating interval reads for 2026-09
monthly-rollup: 1284 meters, 3.92 GWh total, 0 gaps
monthly-rollup: wrote report usage-rollup-2026-09.csv
monthly-rollup: done
```

`Exit Code: 0` and `Reason: Completed` mean the process succeeded. The restart policy is `Always`, which is the only value a Deployment allows:

```
Always
```

A Deployment's job is to keep N copies of something **running**. When the process exits, for any reason including success, the kubelet restarts it. Exits that happen right after startup get the usual back-off (10s, 20s, 40s… up to 5 minutes), and the status says `CrashLoopBackOff`. The event even calls it a "failed container." **`CrashLoopBackOff` describes the restart back-off. It doesn't mean the app crashed**, so always read `Last State` and the exit code before you start debugging the code.

You might wonder if you can just set `restartPolicy: Never` on the Deployment. You can't (tested with `--dry-run=server`):

```
The Deployment "monthly-rollup" is invalid: spec.template.spec.restartPolicy: Unsupported value: "Never": supported values: "Always"
```

That's the API server telling you this is the wrong kind of workload.

Running the rollup again and again isn't harmless either. In real life each run rewrites the report, re-sends notifications, or double-counts into a database.
</details>

## Fix it

A script that's meant to finish should be a **Job** (or a **CronJob**, if it runs on a schedule). A Job is a different kind, so applying it doesn't replace the Deployment. You have to delete the Deployment yourself:

```bash
kubectl delete deployment monthly-rollup -n practice-e19
kubectl apply -f practice/easy/e19-oneshot-deployment/fixed.yaml
kubectl get job,pods -n practice-e19
kubectl logs -n practice-e19 job/monthly-rollup
```

```
NAME                       STATUS     COMPLETIONS   DURATION   AGE
job.batch/monthly-rollup   Complete   1/1           5s         16s

NAME                       READY   STATUS      RESTARTS   AGE
pod/monthly-rollup-xml5w   0/1     Completed   0          16s
```

You now have `Completed`, 0 restarts and `COMPLETIONS 1/1`. For a Job, exit 0 means it's done, and it won't be started again.

(If you apply `fixed.yaml` first and forget the delete, you'll have both: a `Complete` Job, and the Deployment's pod still looping in `CrashLoopBackOff` right next to it. We tested it to be sure.)

A Job also gives you what a one-shot task needs: `backoffLimit` (retry a real failure a limited number of times, see E09) and `ttlSecondsAfterFinished` (clean up afterwards). For the "monthly" part, wrap the same pod template in a CronJob, and set `timeZone` (see E16).

## Seen in the wild

It usually comes from a deploy template, Helm chart or platform that only supports Deployments, so every container gets one: migrations, cache warmers, report generators, "seed the database" scripts. Sometimes the team "fixes" the `CrashLoopBackOff` alert by adding `sleep infinity` at the end of the script, which hides it and leaves an idle pod holding resources. A container that runs `tail -f /dev/null` is usually the same mistake.

## Takeaways

- `CrashLoopBackOff` with `Last State: Terminated, Reason: Completed, Exit Code: 0` means the process succeeded and is being restarted because it's in the wrong kind of workload.
- Deployments (and StatefulSets, DaemonSets) are for things that run forever. They only allow `restartPolicy: Always`.
- Things that finish belong in a Job (once) or a CronJob (on a schedule), with `restartPolicy: Never` or `OnFailure`.
- Changing an object's kind means deleting the old one and creating the new one. If you only apply the new kind, the old object keeps running.
- Don't work around it with `sleep infinity`.

## Clean up

```bash
kubectl delete namespace practice-e19
```
