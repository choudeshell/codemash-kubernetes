# M 20: Kubernetes Set My Environment Variable

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** Service environment variables (docker-link style), `enableServiceLinks`, env var precedence, naming collisions, debugging env from a sibling pod

> **Signature:** `CrashLoopBackOff`, `Exit Code: 1`, and `ValueError: invalid literal for int() with base 10: 'tcp://10.43.45.44:80'` reading `TARIFF_PORT`, a variable **nobody set** in the manifest. Any pod in the namespace shows `TARIFF_PORT=tcp://<ClusterIP>:80` in `printenv`. Same code runs fine locally and in namespaces without a `tariff` Service.

## The story

The tariff service follows twelve-factor habits, taking its config from the environment with sensible defaults. Its listen port comes from `TARIFF_PORT`, default `8080`. The manifest doesn't set it, because the default is right. It ran for weeks in the dev namespace under the name `tariff-svc`.

For production the platform team tidied up the names, so the Deployment and Service are now both called `tariff`. The first production pod crash-loops, complaining that its port is `tcp://10.43.45.44:80`. Nobody wrote that string anywhere, and `grep -r tcp:// .` in the repo finds nothing.

## Break it

```bash
kubectl apply -f practice/medium/m20-service-link-env/broken.yaml
kubectl -n practice-m20 get pods -w              # Error / CrashLoopBackOff, Ctrl-C
```

## Investigate

```bash
kubectl -n practice-m20 logs deploy/tariff --tail=5
kubectl -n practice-m20 describe pod -l app=tariff                  # Last State, Environment
kubectl -n practice-m20 get deploy tariff -o jsonpath='{.spec.template.spec.containers[0].env}'
```

The crashing container dies too fast to `exec` into, but any other pod in the namespace will show you what Kubernetes injects:

```bash
kubectl -n practice-m20 run envcheck --image=busybox:1.36 --restart=Never -- sleep 3600
kubectl -n practice-m20 wait --for=condition=Ready pod/envcheck
kubectl -n practice-m20 exec envcheck -- printenv | grep TARIFF
kubectl -n practice-m20 get svc tariff
```

PowerShell: `kubectl -n practice-m20 exec envcheck -- printenv | Select-String TARIFF`

<details>
<summary>What you should find</summary>

```
Traceback (most recent call last):
  File "/app/server.py", line 2, in <module>
    port = int(os.environ.get("TARIFF_PORT", "8080"))      # "PREFIX_PORT" for the listen port
           ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
ValueError: invalid literal for int() with base 10: 'tcp://10.43.45.44:80'
```

```
    Last State:     Terminated
      Reason:       Error
      Exit Code:    1
```

`describe` shows `Environment: <none>` and the Deployment's `env` is empty. The variable isn't in the spec, but it's in every container anyway:

```
TARIFF_SERVICE_HOST=10.43.45.44
TARIFF_PORT=tcp://10.43.45.44:80
TARIFF_PORT_80_TCP_PORT=80
TARIFF_PORT_80_TCP=tcp://10.43.45.44:80
TARIFF_PORT_80_TCP_ADDR=10.43.45.44
TARIFF_PORT_80_TCP_PROTO=tcp
TARIFF_SERVICE_PORT=80
```

`10.43.45.44` is the `tariff` Service's ClusterIP. For every Service in the namespace, the kubelet injects variables into every container that starts after the Service exists: `<NAME>_SERVICE_HOST`, `<NAME>_SERVICE_PORT`, and a set of Docker-links-compatible ones, including `<NAME>_PORT=tcp://<ip>:<port>`. The name is the Service name uppercased with dashes turned into underscores, so a Service called `tariff` collides with an app setting called `TARIFF_PORT`. Under its old name, `tariff-svc`, the injected variable was `TARIFF_SVC_PORT`, so nothing broke in dev.

`describe` doesn't show them because they're added by the kubelet when the container starts, not stored in the pod spec. You only see them by running `printenv` inside a container.

There's a well-known version of this with Redis: a Service named `redis` injects `REDIS_PORT=tcp://…`, which some Redis client libraries and images read as their port setting.
</details>

## Fix it

Nothing in this namespace uses those variables, since pods find Services through DNS (`http://tariff/`). You can turn them off for the pod:

```yaml
spec:
  enableServiceLinks: false
```

```bash
kubectl apply -f practice/medium/m20-service-link-env/fixed.yaml
kubectl -n practice-m20 rollout status deploy/tariff
kubectl -n practice-m20 logs deploy/tariff
kubectl -n practice-m20 exec deploy/tariff -- printenv | grep -c TARIFF
kubectl -n practice-m20 exec deploy/tariff -- printenv | grep KUBERNETES_SERVICE
kubectl -n practice-m20 exec envcheck -- wget -qO- http://tariff/
```

PowerShell: replace `| grep -c TARIFF` with `| Select-String TARIFF | Measure-Object`, and `| grep KUBERNETES_SERVICE` with `| Select-String KUBERNETES_SERVICE`.

<details>
<summary>What you should see</summary>

```
tariff service listening on 0.0.0.0:8080

0

KUBERNETES_SERVICE_HOST=10.43.0.1
KUBERNETES_SERVICE_PORT=443
KUBERNETES_SERVICE_PORT_HTTPS=443

{"tariff":"COM-TOU-2026","peak_rate":0.187,"offpeak_rate":0.094}
```

There are no `TARIFF_*` variables, so the default of 8080 applies. `KUBERNETES_SERVICE_HOST/PORT` are still there. They're always injected, because in-cluster client libraries use them to find the API server.
</details>

There are other valid fixes, each with a trade-off:

- **Set the variable explicitly** (`env: - name: TARIFF_PORT, value: "8080"`). Variables in the pod spec override the injected ones. That works, but the next variable that collides (`TARIFF_SERVICE_HOST`?) will surprise you again.
- **Rename the app's setting** to something Kubernetes never generates, such as `TARIFF_LISTEN_PORT` or `LISTEN_PORT`. Avoid `<SERVICE>_PORT`, `<SERVICE>_SERVICE_HOST` and `<SERVICE>_SERVICE_PORT` patterns.
- Renaming the Service also works, but the same problem can come back under the new name.

## Takeaways

- Every Service in a namespace becomes environment variables in every new pod there: `<SVC>_SERVICE_HOST`, `<SVC>_SERVICE_PORT`, and `<SVC>_PORT=tcp://<ip>:<port>`, plus a few more.
- `describe pod` doesn't list them. Use `printenv` in the container, or in any sibling pod if the broken one won't stay up.
- `enableServiceLinks: false` removes them for a pod. Unless something genuinely relies on them (very old apps written for Docker links), it's a safe default, and it also keeps environments small in namespaces with hundreds of Services.
- Variables are only injected for Services that exist when the container starts. So a collision can appear only after a restart, or only in the environment where both names exist.
- Use DNS to find Services. The env vars are a legacy compatibility feature.

## Seen in the wild

The classic case is an app or image that reads `<NAME>_PORT` or `<NAME>_HOST` deployed next to a Service with the same name: `REDIS_PORT`, `POSTGRES_PORT`, `MYSQL_PORT`, `KAFKA_PORT` and the like, often only in one environment where the names line up. The error looks like a config parsing bug (`invalid literal for int()`, `strconv.Atoi: parsing "tcp://…"`, `NumberFormatException`), so teams search their own config for a value that Kubernetes added. Large namespaces have a related problem: thousands of injected variables can slow container start-up or overflow argument limits, which is another reason platforms set `enableServiceLinks: false`.

## Clean up

```bash
kubectl delete namespace practice-m20
```
