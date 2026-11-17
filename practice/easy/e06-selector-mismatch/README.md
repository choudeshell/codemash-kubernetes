# E06: The Selector That Doesn't Select

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** Deployment `selector` vs template labels, API server validation, immutable fields, `--dry-run=server`

> **Signature:** `kubectl apply` fails right away with ``The Deployment "<name>" is invalid: spec.template.metadata.labels: Invalid value: …: `selector` does not match template `labels` ``. Nothing is created. Later, changing the selector of an existing Deployment fails with `spec.selector: … field is immutable`.

## The story

The site-sync worker pulls building metadata (square footage, address, meter list) from the customer's facilities system. A developer renamed the pod label to `site-sync-worker` "to be more descriptive," but only in the template. The CI job printed a red error that nobody read, because the pipeline step was marked "allow failure."

## Break it

```bash
kubectl apply -f practice/easy/e06-selector-mismatch/broken.yaml
kubectl get all -n practice-e06
```

## Investigate

This one fails at the door, so the investigation is **reading the error**:

```bash
kubectl apply -f practice/easy/e06-selector-mismatch/broken.yaml
kubectl apply -f practice/easy/e06-selector-mismatch/broken.yaml --dry-run=server     # same check, nothing written
kubectl get namespace practice-e06                                                     # did ANYTHING get created?
```

Then open `broken.yaml` and compare `spec.selector.matchLabels` with `spec.template.metadata.labels`.

<details>
<summary>What you should find</summary>

```
namespace/practice-e06 created
The Deployment "site-sync" is invalid: spec.template.metadata.labels: Invalid value: {"app":"site-sync-worker"}: `selector` does not match template `labels`
```

Read it left to right:

| Part | Meaning |
|---|---|
| `The Deployment "site-sync" is invalid` | The API server rejected the object. It was never stored. |
| `spec.template.metadata.labels` | The exact field path to look at |
| `Invalid value: {"app":"site-sync-worker"}` | What you sent |
| `` `selector` does not match template `labels` `` | The rule you broke |

`get all -n practice-e06` → `No resources found`. No Deployment, no ReplicaSet, no events. **When apply fails, there's nothing in the cluster to describe.** The error message is all you get, so don't scroll past it.

Notice the first line, though: `namespace/practice-e06 created`. **`kubectl apply -f` is not a transaction.** Each object in the file is sent separately. The ones before (and after) the bad one still get applied. A half-applied file is a real state you can end up in.

`--dry-run=server` runs the full server-side validation and writes nothing. It's a cheap CI gate that would have caught this:

```
namespace/practice-e06 unchanged (server dry run)
The Deployment "site-sync" is invalid: spec.template.metadata.labels: Invalid value: {"app":"site-sync-worker"}: `selector` does not match template `labels`
```

Why the rule exists: a Deployment finds "its" pods by the selector. If its own template made pods the selector couldn't see, it would keep creating pods forever, because none of them would ever count.
</details>

## Fix it

```bash
kubectl apply -f practice/easy/e06-selector-mismatch/fixed.yaml
kubectl rollout status deploy/site-sync -n practice-e06
kubectl get pods -n practice-e06 --show-labels
```

```
NAME                        READY   STATUS    RESTARTS   AGE   LABELS
site-sync-9cb7bb4c5-5ck8v   1/1     Running   0          1s    app=site-sync,pod-template-hash=9cb7bb4c5,role=worker
site-sync-9cb7bb4c5-kzlbn   1/1     Running   0          1s    app=site-sync,pod-template-hash=9cb7bb4c5,role=worker
```

The template may carry **extra** labels (`role=worker`). The selector only has to match a subset.

## Part 2: "Let's just rename the label everywhere"

Now the selector and template agree with each other, but they use a new value:

```bash
kubectl apply -f practice/easy/e06-selector-mismatch/change-selector.yaml
```

<details>
<summary>What you should find</summary>

```
The Deployment "site-sync" is invalid: spec.selector: Invalid value: {"matchLabels":{"app":"site-sync-worker"}}: field is immutable
```

In `apps/v1`, a Deployment's **selector can't change after creation**. Changing it would orphan every existing pod and ReplicaSet. The running Deployment is untouched: still `2/2`, still `app=site-sync`.

If you really need a new selector, you have to replace the Deployment, which means a short outage unless you plan for it:

- **Delete and recreate**: `kubectl delete deploy site-sync -n practice-e06`, then apply. Simple, with downtime.
- **Side by side**: create a new Deployment with a new name and the new labels, point the Service at it, then delete the old one. No downtime.
</details>

## Takeaways

- Some mistakes never reach the cluster. **The apply error is the whole investigation.** Read the field path and the `Invalid value`.
- Template labels must include everything in `spec.selector`. Extra template labels are fine.
- `spec.selector` is immutable on Deployments, ReplicaSets, StatefulSets, DaemonSets and Jobs. Choose labels like you'd choose a primary key.
- `kubectl apply -f` applies objects one at a time. A failure halfway through leaves the earlier ones applied.
- `kubectl apply --dry-run=server` (or `kubectl diff`) in CI catches validation errors before they block a deploy.

## Clean up

```bash
kubectl delete namespace practice-e06
```
