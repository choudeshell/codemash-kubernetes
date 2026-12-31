# M 07: Hardened Into a Crash Loop

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** securityContext, runAsNonRoot, readOnlyRootFilesystem, emptyDir for writable paths, fsGroup

> **Signature:** `CrashLoopBackOff`, `Exit Code: 1` (the app itself quit, no OOM and no probe), and `logs --previous` ending in `OSError: [Errno 30] Read-only file system`. Turn off the read-only filesystem and the error changes to `PermissionError: [Errno 13] Permission denied`.

## The story

A security audit flagged the invoice renderer because it runs as root with a writable filesystem. The fix PR was small and looked right: `runAsNonRoot`, a numeric UID, `readOnlyRootFilesystem: true`, drop all capabilities. CI passed, because CI doesn't run the container.

In the cluster, the renderer crash-loops before it renders a single invoice. A teammate's first instinct is to revert the PR. The next idea is to flip `readOnlyRootFilesystem` back to `false`, which doesn't work either.

## Break it

```bash
kubectl apply -f practice/medium/m07-readonly-rootfs/broken.yaml
kubectl -n practice-m07 get pods -w              # Error -> CrashLoopBackOff, Ctrl-C
```

## Investigate

```bash
kubectl -n practice-m07 describe pod -l app=invoice-renderer          # Last State: Reason? Exit Code?
kubectl -n practice-m07 logs deploy/invoice-renderer --previous      # "unable to retrieve container logs"? Try again after the next restart
kubectl -n practice-m07 get deploy invoice-renderer -o jsonpath='{.spec.template.spec.securityContext}'
kubectl -n practice-m07 get deploy invoice-renderer -o jsonpath='{.spec.template.spec.containers[0].securityContext}'
kubectl -n practice-m07 get deploy invoice-renderer -o jsonpath='{.spec.template.spec.containers[0].volumeMounts}'
```

<details>
<summary>What you should find</summary>

```
    Last State:     Terminated
      Reason:       Error
      Exit Code:    1
```

The exit code is 1, not 137. The app ran and gave up on its own, so the answer is in its logs:

```
invoice-renderer starting as uid 10001
Traceback (most recent call last):
  File "/app/render.py", line 3, in <module>
    os.makedirs("/var/cache/invoices", exist_ok=True)
  File "<frozen os>", line 225, in makedirs
OSError: [Errno 30] Read-only file system: '/var/cache/invoices'
```

```
{"runAsGroup":10001,"runAsNonRoot":true,"runAsUser":10001}
{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"readOnlyRootFilesystem":true}
```

With `readOnlyRootFilesystem: true`, every path that isn't a volume mount is read-only. The only mount is `/app` (a ConfigMap, which is read-only too). The app writes to `/var/cache/invoices` at startup and to `/tmp` for every batch.
</details>

## Try the tempting fix

```bash
kubectl apply -f practice/medium/m07-readonly-rootfs/naive-fix.yaml
kubectl -n practice-m07 get pods -w                         # Ctrl-C once the new pod errors
kubectl -n practice-m07 logs -l app=invoice-renderer --tail=6
```

<details>
<summary>What you should find</summary>

```
  File "/app/render.py", line 3, in <module>
    os.makedirs("/var/cache/invoices", exist_ok=True)
  File "<frozen os>", line 225, in makedirs
PermissionError: [Errno 13] Permission denied: '/var/cache/invoices'
```

The filesystem is writable now, but the app runs as UID 10001 and the image's directories belong to root:

```
drwxr-xr-x    1 root     root          4096 Oct  3 02:15 /var/cache
```

The two settings give two different errors, but the root cause is the same: the app needs somewhere it's allowed to write. `Read-only file system` means the mount is read-only. `Permission denied` means the mount is writable but your user isn't allowed to write there, which is a file ownership problem.
</details>

## Fix it

Keep all the hardening. Mount `emptyDir` volumes exactly where the app writes, and set `fsGroup` so mounted volumes are group-writable by the pod's group.

```bash
kubectl apply -f practice/medium/m07-readonly-rootfs/fixed.yaml
kubectl -n practice-m07 rollout status deploy/invoice-renderer
kubectl -n practice-m07 logs deploy/invoice-renderer --tail=3
kubectl -n practice-m07 exec deploy/invoice-renderer -- id
kubectl -n practice-m07 exec deploy/invoice-renderer -- touch /etc/x          # still read-only? good
kubectl -n practice-m07 exec deploy/invoice-renderer -- ls -ld /var/cache/invoices /tmp
```

<details>
<summary>What you should see</summary>

```
invoice-renderer starting as uid 10001
template cache ready
rendered invoice batch 1

uid=10001 gid=10001 groups=10001
touch: /etc/x: Read-only file system
drwxrwsrwx    2 root     10001         4096 Oct  3 02:15 /tmp
drwxrwsrwx    2 root     10001         4096 Oct  3 02:15 /var/cache/invoices
```

The root filesystem is still read-only. Only the two paths the app needs are writable, and they're group-owned by `10001`. That comes from `fsGroup`, and the `s` bit makes new files inherit the group.
</details>

## Takeaways

- Exit code 1 with CrashLoopBackOff means the app quit on its own. Read `logs --previous`; the answer is almost always the last line.
- `readOnlyRootFilesystem: true` is worth keeping. Pair it with `emptyDir` mounts for the specific paths the app writes (`/tmp`, caches, pid files). You can find those paths the way you did here, by running the app and reading the errors.
- `Read-only file system` (EROFS) is about the mount, and `Permission denied` (EACCES) is about ownership. A non-root user with root-owned image directories gets EACCES.
- `runAsNonRoot: true` with an image whose default user is root fails at create time (`CreateContainerConfigError: container has runAsNonRoot and image will run as root`). That's why `broken.yaml` sets a numeric `runAsUser`.
- `fsGroup` makes volumes writable for the pod's group. emptyDir happens to be world-writable, but PVCs usually aren't, so it's a good habit to set it.

## Clean up

```bash
kubectl delete namespace practice-m07
```
