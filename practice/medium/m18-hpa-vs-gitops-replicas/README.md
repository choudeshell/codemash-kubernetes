# M 18: Two Owners for One Number

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** HorizontalPodAutoscaler, declarative apply and `last-applied-configuration`, GitOps/CD re-sync, ReplicaSet scaling events, field ownership

> **Signature:** Under load, the HPA says `REPLICAS 6`, then right after a deploy/sync the Deployment shows `2/2`, then a few seconds later it's back to `4`, then `6`. The Deployment's events alternate `Scaled down replica set … from 6 to 2` and `Scaled up … from 2 to 4 … from 4 to 6`. Latency spikes line up with your CD sync schedule, not with traffic.

## The story

usage-api serves the month-end bill run, so it has an HPA: 2 to 6 replicas at 50% CPU. It's deployed by a GitOps tool that re-applies the repo every few minutes, which is the whole point of GitOps: the cluster should match git.

Git says `replicas: 2`. The HPA says 6. Every sync, the CD tool "fixes the drift" by snapping usage-api back to 2 pods in the middle of the bill run. The HPA notices, scales back up, and the new pods start cold. The latency graph has a sawtooth with a period that exactly matches the sync interval. Nobody looks at the sync interval.

## Break it

```bash
kubectl apply -f practice/medium/m18-hpa-vs-gitops-replicas/broken.yaml
kubectl -n practice-m18 rollout status deploy/usage-api
kubectl apply -f practice/medium/m18-hpa-vs-gitops-replicas/load.yaml
kubectl -n practice-m18 get hpa -w            # wait for REPLICAS 6 (about a minute), Ctrl-C
```

Now be the CD tool. Apply the manifest again, as a sync would:

```bash
kubectl apply -f practice/medium/m18-hpa-vs-gitops-replicas/broken.yaml
kubectl -n practice-m18 get hpa,deploy
```

Optional: run a "sync every 60s" loop in a second terminal and watch the sawtooth (Ctrl-C to stop):

```bash
while true; do kubectl apply -f practice/medium/m18-hpa-vs-gitops-replicas/broken.yaml; sleep 60; done
```

```powershell
while ($true) { kubectl apply -f practice/medium/m18-hpa-vs-gitops-replicas/broken.yaml; Start-Sleep 60 }
```

## Investigate

```bash
kubectl -n practice-m18 get hpa,deploy
kubectl -n practice-m18 get events --field-selector involvedObject.kind=Deployment --sort-by=.lastTimestamp
kubectl -n practice-m18 describe hpa usage-api                         # Events
kubectl -n practice-m18 get pods                                       # look at AGE
kubectl -n practice-m18 get deploy usage-api -o jsonpath='{.metadata.annotations.kubectl\.kubernetes\.io/last-applied-configuration}'
```

<details>
<summary>What you should find</summary>

HPA ramping up under load:

```
cpu: 187%/50%   2     6     2     36s
cpu: 132%/50%   2     6     4     51s
cpu: 85%/50%    2     6     6     66s
```

Immediately after the "sync":

```
NAME                                            REFERENCE              TARGETS        MINPODS   MAXPODS   REPLICAS
horizontalpodautoscaler.autoscaling/usage-api   Deployment/usage-api   cpu: 75%/50%   2         6         6

NAME                        READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/usage-api   2/2     2            2           2m13s
```

The HPA still believes 6. The Deployment has 2. Ten and twenty seconds later:

```
usage-api   4/4   4     4     2m23s
usage-api   6/6   6     6     2m33s
```

The Deployment's events tell the story in order:

```
61s   Normal   ScalingReplicaSet   deployment/usage-api   Scaled down replica set usage-api-5b847c84c8 from 6 to 2
58s   Normal   ScalingReplicaSet   deployment/usage-api   Scaled up replica set usage-api-5b847c84c8 from 2 to 4
43s   Normal   ScalingReplicaSet   deployment/usage-api   Scaled up replica set usage-api-5b847c84c8 from 4 to 6
```

The HPA only logs its own decisions (`New size: 4`, `New size: 6`, now `(x2 over …)`); the scale-down to 2 came from someone else. The `last-applied-configuration` annotation contains `"replicas":2`: that's what `kubectl apply` (and most GitOps tools) enforce on every run.

**Two controllers write the same field.** The HPA writes `spec.replicas` through the scale subresource. The CD tool writes `spec.replicas` from git. Whoever wrote last wins until the other one runs again. Four pods were killed mid-traffic, and four cold ones replaced them.
</details>

## Fix it

Take `replicas` out of the manifest. When an HPA targets a Deployment, the HPA is the only owner of the count.

Before you apply, a warning that this exercise confirmed the hard way:

```bash
kubectl apply -f practice/medium/m18-hpa-vs-gitops-replicas/fixed.yaml     # DON'T, yet
```

```
usage-api   6/6   6     6     3m25s
deployment.apps/usage-api configured
usage-api   1/1   1     1     3m25s

Scaled down replica set usage-api-5b847c84c8 from 6 to 1
```

The first apply without the field dropped usage-api to **1** pod (below the HPA's minimum of 2). `kubectl apply` saw `replicas` in the last-applied annotation but not in the new file, so it **deleted** the field, and a Deployment with no `replicas` defaults to 1. The HPA restores it within a scaling interval, but in production that's a one-pod outage under load. It only happens once, on the transition.

The safe migration: first update the annotation so kubectl forgets it ever managed `replicas`, **then** apply:

```bash
kubectl apply set-last-applied -f practice/medium/m18-hpa-vs-gitops-replicas/fixed.yaml
kubectl -n practice-m18 get deploy usage-api            # unchanged: set-last-applied only edits the annotation
kubectl apply -f practice/medium/m18-hpa-vs-gitops-replicas/fixed.yaml
kubectl -n practice-m18 get hpa,deploy
```

<details>
<summary>What you should see</summary>

```
usage-api   6/6   6     6     4m35s       <- before
usage-api   6/6   6     6     4m35s       <- after set-last-applied
usage-api   6/6   6     6     4m37s       <- after apply fixed.yaml
```

Re-run the apply (or the 60s sync loop with `fixed.yaml`) as often as you like. The replica count is left alone:

```
horizontalpodautoscaler.autoscaling/usage-api   Deployment/usage-api   cpu: 83%/50%   2         6         6

deployment.apps/usage-api   6/6     6            6           5m5s
```
</details>

Stop the load and clean up when you're done:

```bash
kubectl -n practice-m18 delete -f practice/medium/m18-hpa-vs-gitops-replicas/load.yaml
```

## Takeaways

- **One field, one owner.** If an HPA (or KEDA, or any autoscaler) scales a workload, remove `replicas` from the manifest, Helm values and Kustomize patches.
- The signature is in the **Deployment's** events: a scale-down that the HPA's events don't explain, followed by HPA scale-ups. Line it up with your sync/deploy times.
- Removing `replicas` from a live, kubectl-applied object drops it to 1 on the first apply. Migrate with `kubectl apply set-last-applied` (or `edit-last-applied`) first.
- GitOps tools have their own knobs for this (for example, telling the tool to ignore differences in `/spec/replicas`). The cleanest fix is still not declaring it.
- Every scale-down kills warm pods and every scale-up adds cold ones. Flapping costs latency even when the final count is right.

## Seen in the wild

This is one of the most common problems right after a team adds an HPA to a service that's already deployed by Helm or a GitOps tool: the chart's default `replicaCount` keeps being rendered into the Deployment. It hides well because every individual state looks valid, and it's only visible as periodic latency spikes or pods with suspiciously young ages. The "drops to 1 when we removed replicas" surprise is common enough that the Kubernetes docs describe the migration steps for it.

## Clean up

```bash
kubectl delete namespace practice-m18
```
