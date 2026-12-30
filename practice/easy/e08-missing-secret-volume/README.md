# E08: Stuck in ContainerCreating

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** Secret volumes, `FailedMount`, pod startup phases

> **Signature:** `ContainerCreating` that never ends, `READY 0/1`, 0 restarts. Events repeat `FailedMount … MountVolume.SetUp failed for volume "<vol>" : secret "<name>" not found`. `kubectl logs` says `is waiting to start: ContainerCreating`.

## The story

Invoices are PDF-signed so customers' AP departments can verify them. The signer reads its certificate from a Secret mounted as files. On the new cluster, the secrets operator was supposed to sync that Secret, but its config still lists the old namespace name. The signer pod has said `ContainerCreating` for 40 minutes, and someone suggests "maybe the node is slow pulling the image?"

## Break it

```bash
kubectl apply -f practice/easy/e08-missing-secret-volume/broken.yaml
kubectl get pods -n practice-e08 -w          # Ctrl-C after ~20 seconds
```

## Investigate

```bash
kubectl logs -n practice-e08 deploy/invoice-signer
kubectl describe pod -n practice-e08 -l app=invoice-signer      # Events at the bottom
kubectl get secrets -n practice-e08
kubectl get deploy invoice-signer -n practice-e08 -o yaml       # find volumes: → secret: → secretName
```

<details>
<summary>What you should find</summary>

```
NAME                              READY   STATUS              RESTARTS   AGE
invoice-signer-6bcfd7886d-wdmsx   0/1     ContainerCreating   0          10s
```

```
Error from server (BadRequest): container "signer" in pod "invoice-signer-6bcfd7886d-wdmsx" is waiting to start: ContainerCreating
```

```
Events:
  Type     Reason       Age               From               Message
  ----     ------       ----              ----               -------
  Normal   Scheduled    10s               default-scheduler  Successfully assigned practice-e08/invoice-signer-… to k3d-hardparts-agent-0
  Warning  FailedMount  2s (x5 over 10s)  kubelet            MountVolume.SetUp failed for volume "signing-cert" : secret "invoice-signing-cert" not found
```

`ContainerCreating` covers everything between "scheduled onto a node" and "container started": pulling the image, setting up the network, and **mounting volumes**. When a pod is stuck there, the reason is almost always in Events. Here there's no `Pulling`/`Pulled` event at all. The kubelet sets up volumes **before** it starts the container, so it never got that far, and the image is not the problem.

Compare this with E04. A missing ConfigMap/Secret used as **env vars** gives `CreateContainerConfigError`, while one used as a **volume** gives `ContainerCreating` + `FailedMount`. The root cause is the same, but it fails at a different step, so you see a different status.

Other things that show up as `FailedMount` / `FailedAttachVolume` here: a PVC that isn't bound, a ConfigMap volume that's missing, an NFS server that's unreachable, a volume still attached to another node.
</details>

## Fix it

```bash
kubectl apply -f practice/easy/e08-missing-secret-volume/fixed.yaml
kubectl get pods -n practice-e08 -w           # same pod goes Running (can take up to ~1 min: mount retries back off)
kubectl logs -n practice-e08 deploy/invoice-signer
```

```
total 0
lrwxrwxrwx    1 root     root            14 Oct  3 02:16 tls.crt -> ..data/tls.crt
lrwxrwxrwx    1 root     root            14 Oct  3 02:16 tls.key -> ..data/tls.key
signer ready
```

It's the same pod with 0 restarts, because the kubelet's next mount retry succeeded. The symlinks into `..data/` are how Secret and ConfigMap volumes are updated atomically later. They're also why `subPath` mounts never update (Lab 03).

## Takeaways

- When a pod is stuck in `ContainerCreating`, run `describe pod` and read the Events. Look for `FailedMount`, `FailedAttachVolume`, `FailedCreatePodSandBox`.
- A missing Secret/ConfigMap **volume** blocks the pod before the container exists. A missing **env** reference fails one step later as `CreateContainerConfigError`.
- Secrets are namespaced, and a secret-sync tool pointed at the wrong namespace looks exactly like this.
- The pod recovers once the Secret exists, but the kubelet's retries back off, so give it a minute or delete the pod to retry right away.
- Secret volumes have `optional: true` too, and the same caution from E04 applies.

## Clean up

```bash
kubectl delete namespace practice-e08
```
