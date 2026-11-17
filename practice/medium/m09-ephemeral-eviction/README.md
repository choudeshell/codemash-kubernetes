# M 09: Evicted for Hoarding

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** ephemeral-storage requests/limits, kubelet eviction, pod phase vs container state, emptyDir sizeLimit

> **Signature:** a growing pile of dead pods from the same ReplicaSet, all with `RESTARTS 0`. `get pods` shows `Error` (newer kubectl) or `Evicted` (older kubectl). `describe` shows `Status: Failed`, `Reason: Evicted`, `Message: Pod ephemeral local storage usage exceeds the total limit of containers 50Mi.` Logs from the dead pods are gone.

## The story

The month-end report exporter builds one CSV per site and "uploads" it to object storage. Every 30 seconds or so the pod vanishes, and a new one starts from site 1 again. Finance has received the first eight site reports eleven times and has never received site nine.

No OOMKilled, no CrashLoopBackOff, no restarts. The Deployment keeps quietly replacing the pod, so `kubectl get deploy` mostly looks fine.

## Break it

```bash
kubectl apply -f practice/medium/m09-ephemeral-eviction/broken.yaml
kubectl -n practice-m09 get pods -w              # watch for ~90s, Ctrl-C
```

## Investigate

```bash
kubectl -n practice-m09 get pods                                   # count them. RESTARTS?
kubectl -n practice-m09 logs deploy/report-exporter --tail=3       # the current pod
kubectl -n practice-m09 describe pod <a-dead-pod>                  # top section: Status / Reason / Message
kubectl -n practice-m09 logs <a-dead-pod>                          # can you still read it?
kubectl -n practice-m09 get pods -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,REASON:.status.reason
kubectl -n practice-m09 get events --sort-by=.lastTimestamp
```

<details>
<summary>What you should find</summary>

```
NAME                               READY   STATUS              RESTARTS   AGE
report-exporter-579d5f7499-bv764   0/1     Error               0          66s
report-exporter-579d5f7499-cdm6q   0/1     Error               0          33s
report-exporter-579d5f7499-dmcdg   0/1     ContainerCreating   0          0s
report-exporter-579d5f7499-z7ns4   0/1     Error               0          90s
```

`RESTARTS 0` on every pod. These aren't containers restarting. They're **whole pods being killed and replaced**. That's the kubelet evicting them, not the container crashing.

The current pod's logs show the leak:

```
exported site 6: /tmp/export-site-0006.csv (total 30MB on local disk)
exported site 7: /tmp/export-site-0007.csv (total 35MB on local disk)
exported site 8: /tmp/export-site-0008.csv (total 40MB on local disk)
```

`describe` on a dead one:

```
Status:           Failed
Reason:           Evicted
Message:          Pod ephemeral local storage usage exceeds the total limit of containers 50Mi.
...
    State:          Terminated
      Reason:       Error
      Exit Code:    137
Events:
  Warning  Evicted    8s    kubelet  Pod ephemeral local storage usage exceeds the total limit of containers 50Mi.
  Normal   Killing    8s    kubelet  spec.containers{exporter}: Stopping container exporter
```

```
NAME                               PHASE     REASON
report-exporter-579d5f7499-bv764   Failed    Evicted
report-exporter-579d5f7499-cdm6q   Failed    Evicted
report-exporter-579d5f7499-dmcdg   Running   <none>
report-exporter-579d5f7499-z7ns4   Failed    Evicted
```

And the dead pod's logs:

```
unable to retrieve container logs for containerd://55b7e97e…
```

Evicted pods keep their **status** (so `describe` works) but their containers are removed, so `logs` usually fails. Read `describe` first.

> **kubectl version gotcha:** the `STATUS` column is computed by kubectl, not stored. Older clients print `Evicted`. Newer ones (the 1.37 client used to write this exercise, for example) print the container's terminated reason, `Error`. The pod's `status.reason` is `Evicted` either way. Use `describe` or the custom-columns command above, not the STATUS column.

**Ephemeral storage** covers the container's writable layer (files written anywhere not backed by a volume, like `/tmp` here), its logs, and `emptyDir` volumes. It isn't memory, so there's no OOM. The kubelet checks usage periodically, and when a pod goes over its limit, the kubelet **evicts the entire pod.**
</details>

## Fix it

```bash
kubectl apply -f practice/medium/m09-ephemeral-eviction/fixed.yaml
kubectl -n practice-m09 rollout status deploy/report-exporter
kubectl -n practice-m09 delete pod --field-selector=status.phase==Failed     # evicted pods don't clean themselves up
kubectl -n practice-m09 logs deploy/report-exporter --tail=2                 # wait a minute: still the same pod?
kubectl -n practice-m09 get pods
```

```
exported site 33: /tmp/export-site-0033.csv uploaded and removed
exported site 34: /tmp/export-site-0034.csv uploaded and removed
```

The real fix is in the code (delete after upload). The manifest change makes `/tmp` an explicit `emptyDir` with a `sizeLimit` and gives the container a limit that covers it, so the scratch-space budget is written down instead of discovered.

## Takeaways

- **Evicted ≠ crashed.** Restarts stay at 0 and the pod is replaced. Look for `Reason: Evicted` and read the `Message`. It tells you which resource.
- Ephemeral storage = writable layer + container logs + emptyDir. Writing to "just /tmp" counts. So does an app that logs too much.
- Set `ephemeral-storage` requests and limits on anything that writes local files. Without them, one leaky pod can fill the node's disk, and then the kubelet starts evicting **other** pods under `DiskPressure`.
- Evicted pods stay around as `Failed` until you delete them. A namespace with dozens of them is a symptom, not noise.
- Logs from evicted pods are usually gone. Ship logs off the node if you need forensics.

## Clean up

```bash
kubectl delete namespace practice-m09
```
