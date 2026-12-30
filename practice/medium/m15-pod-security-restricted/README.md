# M 15: Created, Forbidden, and Quiet About It

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** Pod Security Admission (PSA), namespace labels `enforce`/`warn`, `restricted` profile, securityContext, `FailedCreate`, `runAsNonRoot` with non-numeric image users

> **Signature:** `deployment.apps/rates-api created`, then `READY 0/2` and **no pods at all**. The ReplicaSet shows `DESIRED 2, CURRENT 0` and `FailedCreate … is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false …`. Add the four settings it lists and the error moves to the pod: `CreateContainerConfigError: container has runAsNonRoot and image has non-numeric user (app), cannot verify user is non-root`.

## The story

Over the weekend the platform team labeled the billing namespaces with the Pod Security `restricted` profile. The rates-api manifest hasn't changed in a year. Monday's deploy prints `created`, the pipeline goes green, and rates-api never comes up.

The pipeline log did contain a yellow `Warning:` line, but nobody reads those.

## Break it

```bash
kubectl apply -f practice/medium/m15-pod-security-restricted/broken.yaml      # read ALL of the output
kubectl -n practice-m15 get deploy,rs,pods
```

## Investigate

```bash
kubectl -n practice-m15 get pods                                  # nothing to describe...
kubectl -n practice-m15 describe rs                               # ...so describe who creates pods
kubectl get ns practice-m15 --show-labels
kubectl -n practice-m15 get events --field-selector reason=FailedCreate
```

<details>
<summary>What you should find</summary>

Thanks to the `warn` label, the apply itself told you:

```
namespace/practice-m15 created
Warning: would violate PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "podinfo" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "podinfo" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "podinfo" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "podinfo" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
deployment.apps/rates-api created
```

Notice that the Deployment was still created. PSA checks pods, and for workload objects (Deployments, Jobs…) it only warns. The rejection happens later, when the ReplicaSet tries to create pods:

```
NAME                        READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/rates-api   0/2     0            0           5s

NAME                                  DESIRED   CURRENT   READY   AGE
replicaset.apps/rates-api-9bf9d87f8   2         0         0       5s
```

```
  Warning  FailedCreate  5s    replicaset-controller  Error creating: pods "rates-api-9bf9d87f8-xvn44" is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "podinfo" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "podinfo" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "podinfo" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "podinfo" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

```
practice-m15   Active   5s    kubernetes.io/metadata.name=practice-m15,pod-security.kubernetes.io/enforce-version=latest,pod-security.kubernetes.io/enforce=restricted,pod-security.kubernetes.io/warn=restricted
```

The policy is on the namespace, the failure shows up on the ReplicaSet, and the manifest you're editing is the Deployment, so you won't get the full picture from any one of them. The error message does double as a checklist of what's missing.
</details>

## Investigate: stage 2

Now do exactly what the message says and add the four settings, nothing more.

```bash
kubectl apply -f practice/medium/m15-pod-security-restricted/naive-fix.yaml
kubectl -n practice-m15 get deploy,rs,pods
kubectl -n practice-m15 describe pod -l app=rates-api            # Events
```

<details>
<summary>What you should find</summary>

This is progress. There's no apply warning, and a pod exists now. But:

```
NAME                           READY   STATUS                       RESTARTS   AGE
pod/rates-api-6f4989d5-87xkw   0/1     CreateContainerConfigError   0          8s
```

```
  Warning  Failed     7s (x2 over 8s)  kubelet            spec.containers{podinfo}: Error: container has runAsNonRoot and image has non-numeric user (app), cannot verify user is non-root (pod: "rates-api-6f4989d5-87xkw_practice-m15(acb417a2-866e-42c6-87e5-f7c3db5a2ca6)", container: podinfo)
```

Admission passed, because the API server only checks that `runAsNonRoot: true` is set. Now the kubelet has to enforce it, and it can't: the image says `USER app`, a name, and the kubelet won't look inside the image's `/etc/passwd` to translate it. A name could map to UID 0, so it refuses. The podinfo image does run as non-root; it just doesn't say so in a way the kubelet can verify.

You can find the number with a compliant throwaway pod:

```bash
kubectl -n practice-m15 run uid-check --image=ghcr.io/stefanprodan/podinfo:6.7.1 --restart=Never --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":65534,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"uid-check","image":"ghcr.io/stefanprodan/podinfo:6.7.1","command":["grep","app","/etc/passwd","/etc/group"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'
kubectl -n practice-m15 logs uid-check
kubectl -n practice-m15 delete pod uid-check
```

> **PowerShell:** the single-quoted `--overrides` JSON works as-is in PowerShell 7.3+ (`pwsh`). Older Windows PowerShell 5.1 can strip the embedded double quotes when passing arguments to native programs; use `pwsh` for this one.

```
/etc/passwd:app:x:100:101:Linux User,,,:/home/app:/sbin/nologin
/etc/group:app:x:101:app
```

(Even the throwaway pod had to be compliant. In this namespace, `kubectl run` without overrides is rejected the same way.)
</details>

## Fix it

```yaml
securityContext:                   # pod level
  runAsNonRoot: true
  runAsUser: 100                   # numeric, so the kubelet can verify it
  runAsGroup: 101
  seccompProfile:
    type: RuntimeDefault
containers:
  - securityContext:               # container level
      allowPrivilegeEscalation: false
      capabilities:
        drop: ["ALL"]
```

```bash
kubectl apply -f practice/medium/m15-pod-security-restricted/fixed.yaml
kubectl -n practice-m15 rollout status deploy/rates-api
kubectl -n practice-m15 get deploy,pods
kubectl -n practice-m15 exec deploy/rates-api -- id
kubectl -n practice-m15 exec deploy/rates-api -- wget -qO- localhost:9898/healthz
```

<details>
<summary>What you should see</summary>

```
deployment "rates-api" successfully rolled out
deployment.apps/rates-api   2/2     2            2           44s

uid=100(app) gid=101(app) groups=101(app)
{
  "status": "OK"
}
```

This is the same UID the image always used. The difference is that it's now declared, so the kubelet can verify it.
</details>

## Takeaways

- Pod Security Admission is configured with namespace labels: `enforce` (reject pods), `warn` (warning at apply time), `audit` (audit log). Check `kubectl get ns <ns> --show-labels` whenever pods mysteriously don't exist.
- PSA rejects pods, not Deployments. The Deployment is created, and the error is a `FailedCreate` on the ReplicaSet (same place as quota rejections in E07).
- `restricted` requires: `runAsNonRoot: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: ["ALL"]`, and `seccompProfile` `RuntimeDefault` or `Localhost`, plus no host namespaces, hostPath, or privileged mode.
- `runAsNonRoot: true` with an image that has a named `USER` gives you `CreateContainerConfigError`. Set a numeric `runAsUser` (or build images with `USER 10001`).
- Before tightening a namespace, preview it with a server-side dry run. It lists existing pods that would violate the new level:

  ```
  $ kubectl label --dry-run=server --overwrite ns practice-m15 pod-security.kubernetes.io/enforce=restricted
  Warning: existing pods in namespace "practice-m15" violate the new PodSecurity enforce level "restricted:latest"
  Warning: plain: allowPrivilegeEscalation != false, unrestricted capabilities, runAsNonRoot != true, seccompProfile
  namespace/practice-m15 labeled (server dry run)
  ```

  Existing pods keep running when you change `enforce`, and only new pods are rejected. That's why the breakage shows up at the next deploy, not when the label goes on.

## Seen in the wild

PSA rollouts usually go namespace by namespace, and the first sign of trouble is a deploy that "succeeds" with zero pods, because CI tools often treat `kubectl apply` warnings as success. Teams then add the listed fields and hit the non-numeric-user error, especially with images that use named users (many official images do). Charts that set `runAsUser` already pass; hand-written manifests and older charts are the usual casualties.

## Clean up

```bash
kubectl delete namespace practice-m15
```
