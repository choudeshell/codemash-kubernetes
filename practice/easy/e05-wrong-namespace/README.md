# E05: "It's Not There"

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** namespaces, `-n` vs context namespace, `kubectl config view --minify`, `-A`

> **Signature:** `apply` said `created`. `kubectl get` says `No resources found in <ns> namespace.` No error, no event, no failed pod. The object is healthy, just **somewhere else**.

## The story

The invoice export service was deployed this morning. The runbook says `apply ... -n practice-e05-other`, a line copied from a staging runbook that nobody updated. The manifest has no `namespace:` field, so it went exactly where it was told. Now the on-call engineer is looking in `practice-e05`, where the service is supposed to be, and finds nothing. "Did the deploy even run?"

## Break it

Follow the runbook, including the stale line:

```bash
kubectl apply -f practice/easy/e05-wrong-namespace/broken.yaml -n practice-e05-other
```

Now look for it the way the on-call engineer would:

```bash
kubectl get deploy -n practice-e05
kubectl get pods -n practice-e05
```

## Investigate

```bash
kubectl config view --minify -o jsonpath='{..namespace}'            # what namespace does MY kubectl default to?
kubectl get deploy -A --field-selector metadata.name=invoice-export  # look everywhere, by exact name
kubectl get all -n practice-e05-other
kubectl get deploy invoice-export -n practice-e05-other -o yaml          # look at metadata.namespace
```

Also open `broken.yaml` and look for `namespace:` on the Deployment.

<details>
<summary>What you should find</summary>

```
$ kubectl get deploy -n practice-e05
No resources found in practice-e05 namespace.
```

`config view --minify` prints your context's default namespace, the one kubectl uses when you don't pass `-n`. If it prints nothing, your default is `default`. It can be different for everyone, which is how "works on my machine" happens with kubectl. (On the test cluster it printed `workshop`.)

Searching all namespaces finds it right away:

```
NAMESPACE         NAME             READY   UP-TO-DATE   AVAILABLE   AGE
practice-e05-other   invoice-export   1/1     1            1           11s
```

```
NAME                                 READY   STATUS    RESTARTS   AGE
pod/invoice-export-bbfcdf76b-7njl4   1/1     Running   0          11s

NAME                             READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/invoice-export   1/1     1            1           11s

NAME                                       DESIRED   CURRENT   READY   AGE
replicaset.apps/invoice-export-bbfcdf76b   1         1         1       11s
```

The Deployment in `broken.yaml` has **no `metadata.namespace`**. An object without a namespace goes to:

1. the `-n` flag, if you passed one, otherwise
2. your kubeconfig context's namespace, otherwise
3. `default`.

So the same file lands in different places for different people. (If the manifest *had* said `namespace: practice-e05` and you passed `-n practice-e05-other`, kubectl would have refused: `error: the namespace from the provided object "practice-e05" does not match the namespace "practice-e05-other". You must pass '--namespace=practice-e05' to perform this operation.` That's a good reason to pin the namespace in the file.)

> `--field-selector metadata.name=...` works the same on every shell. On macOS/Linux you'll also see people use `kubectl get deploy -A | grep invoice` (PowerShell: `kubectl get deploy -A | Select-String invoice`).
>
> `kubectl get all` doesn't really mean all. It skips ConfigMaps, Secrets, Ingresses, PVCs, and more, so treat it as a quick look and not an inventory.
</details>

## Fix it

Pin the namespace in the manifest, apply it, and remove the stray copy:

```bash
kubectl apply -f practice/easy/e05-wrong-namespace/fixed.yaml
kubectl delete deployment invoice-export -n practice-e05-other
kubectl get deploy -A --field-selector metadata.name=invoice-export
```

```
NAMESPACE   NAME             READY   UP-TO-DATE   AVAILABLE   AGE
practice-e05   invoice-export   1/1     1            1           1s
```

Applying the fixed file doesn't move anything. It creates a **second** Deployment in the right namespace, because Kubernetes has no "move". Until you delete the stray one, both run, and both would be doing exports. In real life that means duplicate invoices.

## Takeaways

- "Not found" in kubectl almost always means "not found in this namespace." Try `-A` before anything else.
- `kubectl config view --minify` shows your current context, cluster and default namespace. Check it when your results don't match a teammate's.
- Put `metadata.namespace` in manifests (or set it in Kustomize/Helm) so `-n` can't silently redirect them.
- Changing your default (`kubectl config set-context --current --namespace=<ns>`) is convenient but easy to forget about, since your prompt doesn't show it unless you set that up.
- Objects don't move between namespaces. To fix a wrong-namespace deploy, create it in the right one **and** delete the stray.

## Clean up

```bash
kubectl delete namespace practice-e05 practice-e05-other
```
