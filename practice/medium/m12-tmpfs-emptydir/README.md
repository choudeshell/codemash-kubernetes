# M 12: The RAM Disk Counts as RAM

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** emptyDir `medium: Memory`, tmpfs, cgroup memory accounting (shmem), OOMKilled, pod-lifetime volumes, `sizeLimit`

> **Signature:** `OOMKilled`, `Exit Code: 137`, while the app's own logs report a **small, flat** process RSS (14MiB under a 64Mi limit). After the first kill, every restart dies **within the same second** it starts (`Started` = `Finished`), often before it logs anything. `df -h` on the volume shows `tmpfs` sized to the pod's memory limit.

## The story

The statement spooler renders utility-bill PDFs into a spool directory, and an uploader ships them out in batches of 40. A developer profiled it locally: about 14MiB of RSS, flat, no leak. The limit was set to 64Mi, "generous". Then someone noticed the spool was on slow disk and switched it to `emptyDir: { medium: Memory }`, "a RAM disk, way faster".

Now the spooler is OOMKilled a minute after every deploy, and then crash-loops so fast it never logs a line. The heap profile still says 14MiB.

## Break it

```bash
kubectl apply -f practice/medium/m12-tmpfs-emptydir/broken.yaml
kubectl -n practice-m12 logs deploy/statement-spooler -f        # watch spool= vs process_rss=; it dies after ~1 minute
```

## Investigate

Move quickly for the first three commands; you have about a minute before the first kill.

```bash
kubectl -n practice-m12 exec deploy/statement-spooler -- df -h /spool
kubectl -n practice-m12 exec deploy/statement-spooler -- du -sh /spool
kubectl -n practice-m12 exec deploy/statement-spooler -- cat /sys/fs/cgroup/memory.current /sys/fs/cgroup/memory.max
kubectl -n practice-m12 exec deploy/statement-spooler -- grep -E "^(anon|file|shmem) " /sys/fs/cgroup/memory.stat
kubectl -n practice-m12 top pod                                   # compare with memory.current
```

Then, after it dies:

```bash
kubectl -n practice-m12 get pods -w                               # Ctrl-C after 2-3 restarts
kubectl -n practice-m12 describe pod -l app=statement-spooler     # State, Last State, Started/Finished, Limits
kubectl -n practice-m12 get deploy statement-spooler -o jsonpath='{.spec.template.spec.volumes}'
```

<details>
<summary>What you should find</summary>

The app's own view, right up to the kill:

```
spooled statement 25: spool=50MiB process_rss=14MiB
spooled statement 26: spool=52MiB process_rss=14MiB
spooled statement 27: spool=54MiB process_rss=14MiB
```

The volume is `tmpfs`, and the kubelet sized it to the pod's memory limit (64Mi):

```
Filesystem                Size      Used Available Use% Mounted on
tmpfs                    64.0M     36.0M     28.0M  56% /spool
38.0M	/spool
```

The cgroup (what the kernel enforces the limit against) sees the spool as memory. `shmem` is tmpfs pages:

```
49389568          <- memory.current: ~47MiB
67108864          <- memory.max: 64Mi
anon 8118272      <- the Python heap: ~8MiB
file 40292352
shmem 39845888    <- the spool: ~38MiB, and it can't be reclaimed or swapped
```

And `kubectl top` at the same moment said `24Mi`, because metrics-server samples every ~15s and lags behind. Don't trust `top` alone for fast-growing memory.

`describe` after a couple of restarts:

```
    State:          Terminated
      Reason:       OOMKilled
      Exit Code:    137
      Started:      Fri, 02 Oct 2026 22:55:10 -0400
      Finished:     Fri, 02 Oct 2026 22:55:10 -0400
    Last State:     Terminated
      Reason:       OOMKilled
      Exit Code:    137
      Started:      Fri, 02 Oct 2026 22:54:56 -0400
      Finished:     Fri, 02 Oct 2026 22:54:56 -0400
    Restart Count:  2
    Limits:
      memory:  64Mi
```

`logs --previous` gives `unable to retrieve container logs`: the restarted container died before it wrote anything.

Two mechanisms combine:

1. **Pages written to tmpfs are charged to the pod's memory cgroup.** A 14MiB process plus a 54MiB spool is 68MiB, over the 64Mi limit. The kernel can't evict tmpfs pages (they have nowhere else to live), so it kills the process.
2. **An emptyDir lives as long as the pod, not the container.** When the container restarts, the ~50MiB of spool files are still in RAM and still charged to the pod. The new Python process needs a few MiB to start and immediately crosses the line. That's why restarts after the first die in the same second.
</details>

## Fix it

Put the spool back on disk. It's still an `emptyDir` (scratch space that's wiped with the pod), but disk-backed, with a `sizeLimit` so a runaway spool gets the pod evicted instead of filling the node (see M09). The memory limit stays at 64Mi.

```bash
kubectl apply -f practice/medium/m12-tmpfs-emptydir/fixed.yaml
kubectl -n practice-m12 rollout status deploy/statement-spooler
kubectl -n practice-m12 logs deploy/statement-spooler -f          # wait for statement 50, then Ctrl-C
kubectl -n practice-m12 get pods
kubectl -n practice-m12 exec deploy/statement-spooler -- du -sh /spool
kubectl -n practice-m12 exec deploy/statement-spooler -- grep -E "^(anon|file|shmem) " /sys/fs/cgroup/memory.stat
kubectl -n practice-m12 top pod
```

<details>
<summary>What you should see</summary>

```
NAME                                 READY   STATUS    RESTARTS   AGE
statement-spooler-74869fb494-57k76   1/1     Running   0          99s

spooled statement 50: spool=80MiB process_rss=14MiB
80.0M	/spool

anon 8114176
file 55758848
shmem 0

NAME                                 CPU(cores)   MEMORY(bytes)
statement-spooler-74869fb494-57k76   2m           9Mi
```

The spool settles at 80MiB (40 files × 2MiB), **more than the whole memory limit**, and nothing dies. Writes to disk still go through the page cache (`file` above), and that's charged to the cgroup too, but page cache is reclaimable: the kernel flushes it to disk and frees it when the cgroup nears its limit. `kubectl top` reports the **working set**, which excludes inactive cache, so it reads 9Mi.

> `df -h /spool` on a disk-backed emptyDir shows the node's disk (busybox may label it with another mount on the same device, such as `/app`). That's expected: a disk emptyDir is a directory on the node's filesystem.

If you really need tmpfs speed, keep `medium: Memory` and **budget for it**: memory limit = process peak + maximum spool size + headroom (here 14 + 80 + ~30 → 128Mi), and set `sizeLimit` on the emptyDir so the spool can't exceed what you budgeted.
</details>

## Takeaways

- **`emptyDir.medium: Memory` is RAM, charged to the pod's memory limit.** Your process profile won't show it; `memory.stat` shows it as `shmem`.
- tmpfs pages can't be reclaimed, so filling a RAM disk past the limit ends in OOMKilled, exactly like a heap leak.
- emptyDir outlives container restarts. A full tmpfs makes every restart die instantly, which looks like a crash at startup.
- Disk-backed page cache is charged too, but it's reclaimable, so it doesn't cause OOM kills. That's the difference between `file` and `shmem`.
- `kubectl top` lags and shows working set. For fast-moving memory, read `/sys/fs/cgroup/memory.current` and `memory.stat` from inside the container.

## Seen in the wild

Memory-backed emptyDirs get added for speed (build caches, image processing scratch, SQLite or queue spools) or because a Helm chart offers a `useMemory: true` toggle, and the memory limit isn't updated to match. A related version: mounting a `medium: Memory` emptyDir at `/dev/shm` for browsers or ML frameworks, then watching pods OOM under load as shared memory grows. The process-level metrics look healthy throughout, so teams often chase a leak that doesn't exist.

## Clean up

```bash
kubectl delete namespace practice-m12
```
