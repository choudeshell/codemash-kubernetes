# E10: The Pod That Won't Die

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** finalizers, `deletionTimestamp`, `kubectl patch`, stuck namespaces

> **Signature:** `kubectl delete pod` prints `pod "<name>" deleted` and then hangs (or times out with `--timeout`). The pod shows `Terminating` for a few seconds, then a finished status like `Error`, **and stays there forever**. It has a `deletionTimestamp` **and** a non-empty `metadata.finalizers`. Deleting its namespace leaves the namespace stuck in `Terminating` too.

## The story

The meter-archive operator puts a finalizer on every meter-reader pod. That way, when a reader is deleted, the operator can first copy its buffered readings to cold storage, then remove the finalizer so the deletion completes. The operator was uninstalled last week during a cleanup, and nobody noticed until someone tried to delete a reader pod, and then its namespace. Both are still there.

## Break it

```bash
kubectl apply -f practice/easy/e10-finalizer-stuck/broken.yaml
kubectl get pod -n practice-e10                                   # Running
kubectl delete pod meter-reader-0 -n practice-e10 --timeout=15s   # watch what it says, and what it does
kubectl get pod -n practice-e10
```

## Investigate

```bash
kubectl get pod meter-reader-0 -n practice-e10 -o jsonpath='{.metadata.finalizers}'
kubectl get pod meter-reader-0 -n practice-e10 -o jsonpath='{.metadata.deletionTimestamp}'
kubectl get pods -n practice-e10 -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,DELETING-SINCE:.metadata.deletionTimestamp,FINALIZERS:.metadata.finalizers
kubectl get pod meter-reader-0 -n practice-e10 -o yaml            # metadata: section
```

<details>
<summary>What you should find</summary>

```
pod "meter-reader-0" deleted from practice-e10 namespace
error: timed out waiting for the condition on pods/meter-reader-0
```

When kubectl says `deleted`, it means the deletion was requested, not that the pod is gone. The API server accepted the request and set a `deletionTimestamp`, but the object stays until its finalizer list is empty.

For the first couple of seconds (the 2s grace period), the pod shows `Terminating`:

```
NAME             READY   STATUS        RESTARTS   AGE
meter-reader-0   1/1     Terminating   0          3s
```

Then the kubelet stops the container, and the pod reaches a terminal phase:

```
NAME             READY   STATUS   RESTARTS   AGE
meter-reader-0   0/1     Error    0          104s
```

Recent kubectl versions only print `Terminating` for pods that are still running. Once the containers have stopped, they show the final status (`Error` / `Completed`) even though the pod is being deleted, so **STATUS alone won't tell you a pod is stuck.** (Older kubectl shows `Terminating` the whole time.) These fields will tell you:

```
$ kubectl get pod meter-reader-0 -n practice-e10 -o jsonpath='{.metadata.finalizers}'
["example.com/meter-archive"]

NAME             PHASE    DELETING-SINCE         FINALIZERS
meter-reader-0   Failed   2026-10-03T02:17:52Z   [example.com/meter-archive]
```

A `deletionTimestamp` plus a finalizer means something was supposed to clean up and then remove the finalizer, and that hasn't happened. Kubernetes is behaving correctly here. It won't delete the pod until `example.com/meter-archive` is removed, and the controller that would remove it is gone.

### It gets worse: delete the namespace

```bash
kubectl delete namespace practice-e10 --wait=false
kubectl get namespace practice-e10
kubectl get pod -n practice-e10
```

```
NAME        STATUS        AGE
practice-e10   Terminating   2m12s

NAME             READY   STATUS   RESTARTS   AGE
meter-reader-0   0/1     Error    0          2m30s
```

A namespace can't finish deleting while any object inside it still exists, so one forgotten finalizer on one pod blocks the whole namespace. (On the test cluster the namespace's `status.conditions` claimed `All content successfully removed` while the pod was clearly still there. Trust `get pod`, not the summary.)
</details>

## Fix it

First, ask whether the cleanup that the finalizer protects **still needs to happen**. If the operator is only down temporarily, fix the operator and let it remove the finalizer. Here, the operator is gone for good and the readings are already archived, so remove the finalizer by hand:

macOS / Linux / PowerShell 7.3+:

```bash
kubectl patch pod meter-reader-0 -n practice-e10 --type=merge -p '{"metadata":{"finalizers":null}}'
```

Windows PowerShell 5.1 (it drops the inner double quotes when calling .exe files, so escape them):

```powershell
kubectl patch pod meter-reader-0 -n practice-e10 --type=merge -p '{\"metadata\":{\"finalizers\":null}}'
```

If you use the unescaped version in 5.1, you get `Error from server (BadRequest): error decoding patch: invalid character 'm' looking for beginning of object key string`. (Not sure which PowerShell you have? `$PSVersionTable.PSVersion`.)

```
pod/meter-reader-0 patched
```

```bash
kubectl get pod -n practice-e10
kubectl get namespace practice-e10
```

The pod disappears immediately. If you deleted the namespace, it finishes deleting a moment later (`NotFound`). If you didn't, bring the reader back without the finalizer:

```bash
kubectl apply -f practice/easy/e10-finalizer-stuck/fixed.yaml
kubectl delete pod meter-reader-0 -n practice-e10                  # returns in ~2s, actually gone
```

> **Side note:** applying `fixed.yaml` over the stuck pod also works. Apply notices the finalizer was in the last-applied config and is now missing, so it removes it (`Warning: Detected changes to resource meter-reader-0 which is currently being deleted.`). That only works because *you* added the finalizer with `apply`. Finalizers added by controllers aren't in your last-applied config, so for those you need `kubectl patch`.

## Takeaways

- When a deletion is stuck, check `metadata.finalizers` and `metadata.deletionTimestamp`. If both are set, the object is waiting for a controller to finish cleanup.
- `kubectl delete` printing `deleted` means the request was accepted, not that the object is gone.
- Don't rely on STATUS alone. A stuck pod can show `Error` or `Completed`, not just `Terminating`.
- Removing a finalizer by hand skips the cleanup it guarded (orphaned volumes, cloud load balancers, DNS records, unarchived data). Find out who owns it first. The finalizer name usually tells you (`kubernetes.io/pvc-protection`, `service.kubernetes.io/load-balancer-cleanup`, …).
- A stuck namespace is almost always caused by a stuck object inside it. Find and fix that object, and don't patch the namespace's own finalizers.

## Clean up

```bash
kubectl delete namespace practice-e10
```

If the namespace hangs in `Terminating`, the patch above wasn't applied. Run it and the namespace will finish deleting.
