# M 19: The Data Stayed Behind

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** PersistentVolume `nodeAffinity`, node-local storage (local-path), `WaitForFirstConsumer`, nodeSelector + tolerations, `Recreate` strategy

> **Signature:** After a "harmless" scheduling change (nodeSelector/toleration to a different node pool), the pod is `Pending` and the old one is already gone. `FailedScheduling: 0/3 nodes are available: 1 node(s) didn't match PersistentVolume's node affinity, 1 node(s) didn't match Pod's node affinity/selector, …`. (Older Kubernetes versions word it `1 node(s) had volume node affinity conflict`.) The PV's `spec.nodeAffinity` pins it to the node the pod used to run on.

## The story

meter-archive has run quietly for months, writing compacted meter readings to a PersistentVolumeClaim. FinOps wants batch-style workloads moved to the cheaper batch pool, and the PR is two small blocks: a `nodeSelector: tier=batch` and a toleration for the pool's taint. The reviewer checks that the label and taint match the batch nodes, and they do.

The deploy kills the running archive pod (it uses `Recreate`, since only one pod can write the volume) and the new one never schedules. The archive is down, and the error mentions a PersistentVolume, which the PR didn't touch.

## Break it

Step 1 is the service as it has been running. Let it archive a few files.

```bash
kubectl apply -f practice/medium/m19-volume-node-affinity/app.yaml
kubectl -n practice-m19 rollout status deploy/meter-archive
kubectl -n practice-m19 get pods,pvc -o wide
kubectl -n practice-m19 logs deploy/meter-archive -f            # wait for 3 files, Ctrl-C
```

Step 2 is the FinOps PR.

```bash
kubectl apply -f practice/medium/m19-volume-node-affinity/broken.yaml
kubectl -n practice-m19 get deploy,pods -o wide
```

## Investigate

```bash
kubectl -n practice-m19 describe pod -l app=meter-archive                 # Node-Selectors, Tolerations, Events
kubectl -n practice-m19 get events --field-selector reason=FailedScheduling
kubectl -n practice-m19 get pvc meter-archive-data -o jsonpath='{.spec.volumeName}'
kubectl get pv <volume-name-from-above> -o yaml                        # look at spec
kubectl -n practice-m19 get pvc meter-archive-data -o jsonpath='{.metadata.annotations.volume\.kubernetes\.io/selected-node}'
kubectl get storageclass local-path                                    # VOLUMEBINDINGMODE
```

<details>
<summary>What you should find</summary>

Before the change, the pod ran on agent-0 and the claim was bound:

```
pod/meter-archive-857495749b-529l5   1/1     Running   0   25s   10.42.0.24   k3d-hardparts-agent-0

persistentvolumeclaim/meter-archive-data   Bound    pvc-e53c2d9d-83a6-4c89-a18b-5a3deaab482c   100Mi   RWO   local-path
```

After:

```
deployment.apps/meter-archive   0/1     1            0           41s
pod/meter-archive-86b68646b9-kzt2r   0/1     Pending   0          15s   <none>   <none>
```

```
Node-Selectors:              tier=batch
Tolerations:                 dedicated=batch:NoSchedule

Warning  FailedScheduling  0/3 nodes are available: 1 node(s) didn't match PersistentVolume's node affinity, 1 node(s) didn't match Pod's node affinity/selector, 1 node(s) had untolerated taint {node-role.kubernetes.io/control-plane: }. no new claims to deallocate, preemption: 0/3 nodes are available: 3 Preemption is not helpful for scheduling.
```

Go through it node by node (as in Lab 01):

- control-plane is tainted, and the pod doesn't tolerate it.
- agent-0 (where the data is) says `didn't match Pod's node affinity/selector`, because it isn't `tier=batch`.
- agent-1 (the batch node the PR asked for) says `didn't match PersistentVolume's node affinity`.

Each node is ruled out by a different constraint. The pod's own constraints say "batch node only", and the volume's constraint says "agent-0 only":

```yaml
spec:
  local:
    path: /var/lib/rancher/k3s/storage/pvc-e53c2d9d-83a6-4c89-a18b-5a3deaab482c_practice-m19_meter-archive-data
  nodeAffinity:
    required:
      nodeSelectorTerms:
      - matchExpressions:
        - key: kubernetes.io/hostname
          operator: In
          values:
          - k3d-hardparts-agent-0
```

```
k3d-hardparts-agent-0      <- the PVC's volume.kubernetes.io/selected-node
```

The `local-path` StorageClass is `WaitForFirstConsumer`. It doesn't create the volume until the first pod is scheduled, and then it creates it on that pod's node, as a directory on that node's disk. The resulting PV gets a `nodeAffinity` to that node, permanently. The PR changed where the pod may run, but the data can't move. The same applies to cloud block disks, which are pinned to one zone, with the message about zone affinity instead of hostname.

The `Recreate` strategy made it worse, because the old pod was stopped before the scheduler found out the new one had nowhere to go.
</details>

## Fix it

The immediate fix is to roll back the move, because a pod with node-local data has to run where its data is:

```bash
kubectl apply -f practice/medium/m19-volume-node-affinity/fixed.yaml
kubectl -n practice-m19 rollout status deploy/meter-archive
kubectl -n practice-m19 get pods -o wide
kubectl -n practice-m19 logs deploy/meter-archive | head -2
```

<details>
<summary>What you should see</summary>

```
meter-archive-857495749b-nh4q7   1/1     Running   0          5s    10.42.0.25   k3d-hardparts-agent-0

meter-archive on node k3d-hardparts-agent-0; 3 archive files already on disk
archived /data/reads-20261003-032551.csv (4 files)
```

The pod is back on agent-0, and the files are still there.
</details>

If the workload really must move, the volume has to move with it, and Kubernetes won't do that for you. The options, roughly in order of preference:

1. **Use storage that isn't node-local.** Network storage (NFS, a cloud file service, a distributed storage system) can be attached from any node. Cloud block disks can follow a pod to any node in the same zone.
2. **Migrate the data.** Scale to 0, create a new PVC, start a temporary pod on the target node that mounts it (it gets provisioned there), copy the data across the network from a pod on the old node (for example `kubectl exec <old> -- tar cf - /data | kubectl exec -i <new> -- tar xf - -C /`), then point the Deployment at the new claim. This is only an outline and isn't part of the exercise, so test it before you trust it with real data.
3. **Treat it as a cache.** If the data can be rebuilt, delete the PVC and let a new one be provisioned on the new node. Be aware that this **deletes the data** (`reclaimPolicy: Delete`).

## Takeaways

- A PersistentVolume can have a node (or zone) affinity, and the pod has to satisfy it. Changing a pod's nodeSelector, affinity or tolerations doesn't move its volume.
- `FailedScheduling` lists a reason per node. If the reasons are all different, you have conflicting constraints, not a shortage. Look for the one coming from the PV.
- With `WaitForFirstConsumer` and node-local storage, the volume lives wherever the first pod landed, possibly by accident.
- To see exactly where a volume can be used, run `kubectl get pv <name> -o yaml` and look at `spec.nodeAffinity`.
- `Recreate` plus an unschedulable replacement is a full outage. Check that the new pod can schedule first (`--dry-run=server` won't tell you; a test in another namespace or a canary will).

## Seen in the wild

This appears when teams move workloads between node pools (cost moves, new instance types, spot vs on-demand pools, OS upgrades with new node groups) and one of them has a PVC. On cloud providers it's usually the zonal version: a pod is pinned to a new zone or node group, and its block disk lives in another. It's also common after a node is replaced: a pod using local storage on the old node can never be scheduled again, because the PV still points at a hostname that no longer exists.

## Clean up

```bash
kubectl delete namespace practice-m19
```
