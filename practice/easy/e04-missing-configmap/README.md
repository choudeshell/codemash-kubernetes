# E04: The ConfigMap Nobody Copied

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** `envFrom` / `configMapKeyRef`, `CreateContainerConfigError`, `optional: true`

> **Signature:** `CreateContainerConfigError`, `READY 0/1`, 0 restarts. Events repeat `Error: configmap "<name>" not found`. `kubectl logs` refuses with `is waiting to start: CreateContainerConfigError`.

## The story

The meter-reading poller, which pulls interval data from utility APIs, is being moved from the old cluster to this one. Its Deployment YAML is in git. Its ConfigMap (API URL, polling interval) was created by hand on the old cluster two years ago and never made it into git. The pod has been "creating" for an hour.

## Break it

```bash
kubectl apply -f practice/easy/e04-missing-configmap/broken.yaml
kubectl get pods -n practice-e04
```

## Investigate

```bash
kubectl logs -n practice-e04 deploy/meter-poller
kubectl describe pod -n practice-e04 -l app=meter-poller       # State, then Events
kubectl get configmaps -n practice-e04
kubectl get deploy meter-poller -n practice-e04 -o yaml        # find envFrom / configMapRef
```

<details>
<summary>What you should find</summary>

```
NAME                            READY   STATUS                       RESTARTS   AGE
meter-poller-6ffc947cc6-7zltc   0/1     CreateContainerConfigError   0          23s
```

```
Error from server (BadRequest): container "poller" in pod "meter-poller-6ffc947cc6-7zltc" is waiting to start: CreateContainerConfigError
```

`describe`:

```
    State:          Waiting
      Reason:       CreateContainerConfigError
Events:
  Normal   Scheduled  81s               default-scheduler  Successfully assigned practice-e04/meter-poller-… to k3d-hardparts-agent-0
  Normal   Pulled     3s (x8 over 81s)  kubelet            spec.containers{poller}: Container image "busybox:1.36" already present on machine
  Warning  Failed     3s (x8 over 81s)  kubelet            spec.containers{poller}: Error: configmap "meter-poller-config" not found
```

`get configmaps` shows only `kube-root-ca.crt`, which every namespace gets automatically.

The pod was scheduled and the image was pulled. Then the kubelet tried to build the container's environment and couldn't, so it **never created the container**. That's why there are no restarts and no logs. This isn't a crash loop, just the kubelet retrying over and over (`x8`).

ConfigMaps and Secrets are **namespaced**, so one with the right name in another namespace doesn't count.

You'll get the same status for a missing Secret in `env`/`envFrom`, or a missing **key** in an existing ConfigMap/Secret (`couldn't find key … in ConfigMap`). Lab 05 uses that one.
</details>

## Fix it

```bash
kubectl apply -f practice/easy/e04-missing-configmap/fixed.yaml
kubectl get pods -n practice-e04 -w                     # same pod goes Running by itself, Ctrl-C
kubectl logs -n practice-e04 deploy/meter-poller
```

```
polling http://meter-gateway.practice-e04:9898 every 60s
```

You didn't have to restart anything. On its next retry the kubelet found the ConfigMap and started the **same pod**. A pod in `CreateContainerConfigError` recovers on its own once the missing piece exists.

### What about `optional: true`?

```yaml
envFrom:
  - configMapRef:
      name: meter-poller-config
      optional: true
```

With that one line (tested with the broken manifest), the pod starts right away, but it logs:

```
polling  every s
```

`optional: true` is right for config that really is optional, such as feature flags with sane defaults in code. For a required setting, it swaps an obvious failure for an app that's quietly wrong, so it's better to let the pod fail to start.

## Takeaways

- `CreateContainerConfigError` means the kubelet couldn't assemble env vars or config for the container. The events name the missing object or key.
- There are no logs without a container, so go straight to `describe`.
- ConfigMaps and Secrets must be in the **same namespace** as the pod.
- The pod recovers once the object exists, with no restart needed. (That's different from a **change** to an existing ConfigMap, which env vars never see without a restart. That's Lab 03.)
- `optional: true` trades a startup failure for a surprise at runtime. Use it on purpose, not to make an error go away.

## Clean up

```bash
kubectl delete namespace practice-e04
```
