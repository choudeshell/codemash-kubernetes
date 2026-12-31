# Practice Round: Answer Key

> **Spoilers.** Don't open this until you've run the First Five Minutes and written down your diagnosis.

These 25 scenarios aren't in the labs, but the signatures will look familiar. Every one was verified on the workshop cluster, and the "Where the answer is" column quotes the real output.

```bash
./scripts/practice.sh            # random one          (Windows: .\scripts\practice.ps1)
./scripts/practice.sh 17         # a specific one      (.\scripts\practice.ps1 17)
./scripts/practice.sh --chaos    # six at once         (.\scripts\practice.ps1 -Chaos)
./scripts/practice.sh --reveal   # which did I get?    (.\scripts\practice.ps1 -Reveal)
```

| # | Workload | What you see | Where the answer is | Root cause | Fix | Echoes |
|---|---|---|---|---|---|---|
| 1 | `billing-sync` | `ErrImagePull` → `ImagePullBackOff` | describe → Events: `Failed to pull image ... :6.7.1-hotfix ... not found` | Image tag doesn't exist | Correct the tag (`6.7.1`) | 05 |
| 2 | `usage-report` | Pod `Pending`, PVC `Pending` | Pod: `pod has unbound immediate PersistentVolumeClaims`. PVC: `storageclass "fast-ssd" not found` | StorageClass doesn't exist here | `kubectl get storageclass` → use `local-path` or omit | 01 |
| 3 | `invoice-render` | `CrashLoopBackOff`, `Exit Code: 1` | logs: `FATAL: required setting INVOICE_BUCKET is not set` | Env var name typo `INVOICE_BUKCET` | Fix the name | 02/04 (but exit 1: the app told you) |
| 4 | `tariff-loader` | `0/1 Running`, **0 restarts** | Events: `Readiness probe failed: ... :8080/readyz: connection refused` | Readiness probe on wrong port (app is on 9898) | `port: 9898` | 02 + 06 |
| 5 | `weather-normalizer` | `Init:0/1` forever | `logs <pod> -c wait-for-db`: `NXDOMAIN ... waiting for weather-db...` | Init container waits for a Service that doesn't exist | Deploy `weather-db` or fix the name | 06 |
| 6 | `meter-gateway` | `Pending` | Events: `didn't match Pod's node affinity/selector` | `nodeSelector: disktype=ssd` matches no node | Remove it, or label a node | 01b |
| 7 | `rate-cache` | `CrashLoopBackOff`, restarts climbing | Events: `Liveness probe failed: HTTP probe failed with statuscode: 404` | Probe path typo `/healtz` | `path: /healthz` | 02 |
| 8 | `bill-printer` | `OOMKilled`, restarts | describe → `Last State: Reason: OOMKilled`; logs stop at `loading tariff tables into memory...` | Loads ~96MB at startup with a 64Mi limit | Raise the limit to measured usage (~160Mi), or load lazily | 04 |
| 9 | `meter-api` + `meter-dashboard` | All pods `1/1 Running`; dashboard logs `Connection refused` | `get endpointslices -l kubernetes.io/service-name=meter-api` → no endpoints; Service selects `tier: api`, pods are `tier: backend` | Service selector doesn't match | `tier: backend` | 06 stage 2 |
| 10 | `usage-export` | `CreateContainerConfigError` | Events: `Error: secret "usage-export-sftp" not found` | The Secret was never created in this namespace | Create the Secret (it recovers by itself) | 05 |
| 11 | `rate-engine` | `Pending` | Events: `0/3 nodes are available: 1 Insufficient memory, ...` | Requests 48Gi of memory | Request what it uses | 01 |
| 12 | `reporting-batch` | `Pending` | Events: `1 node(s) had untolerated taint {dedicated: batch}, 1 didn't match ... selector` | Toleration says `value: reports`, the taint is `dedicated=batch` | `value: batch` | 01b |
| 13 | `invoice-mailer` | `RunContainerError` → `CrashLoopBackOff`, exit 128 | Events: `exec: "pyhton": executable file not found in $PATH` | Typo in `command` | `python` | the container never ran, so logs are empty |
| 14 | `weather-sync` | `CrashLoopBackOff`, **exit 2** | `logs --previous`: `error: argument --interval-seconds: invalid int value: '5m'` | Args written for a different CLI version (`--interval 5m`) | `--interval-seconds 300` | exit 2 = usage error |
| 15 | `tariff-api` | `0/1 Running`, 0 restarts, **no Unhealthy events at all** | describe → `Readiness: http-get ... delay=600s` | `initialDelaySeconds: 600`, so Kubernetes hasn't started checking yet | Use a `startupProbe` or a sane delay | 02 |
| 16 | `demand-forecast` | `ContainerCreating` (stuck) | Events: `FailedMount ... configmap references non-existent config key: forecast.yml` | `items.key` says `.yml`, the ConfigMap key is `.yaml` | `key: forecast.yaml` | 03 |
| 17 | `site-sync` | `Init:Error` → `Init:CrashLoopBackOff` | `logs <pod> -c migrate`: `ERROR: column "timezone" of relation "sites" already exists` | Non-idempotent migration in an init container | Make migrations idempotent / run them as a Job | 05 |
| 18 | `budget-alerts` | Deployment `0/0`, no pods, **no errors anywhere** | `get deploy` → READY `0/0`; annotation `incident-note: scaled down during INC-2207` | Someone scaled it to zero during an incident and never scaled back | `kubectl scale deploy budget-alerts --replicas=1` | 03 (nothing failed) |
| 19 | `anomaly-detector` | Deployment `0/2`, **no pods exist** | `describe rs`: `exceeded quota: workshop-pods, requested: pods=1, used: pods=2, limited: pods=2` | Namespace ResourceQuota is full | Raise the quota or free capacity | 01 (but pods never get created) |
| 20 | `ingest-backfill` (Job) | Job `Failed`, pod killed mid-work | `describe job`: `DeadlineExceeded: Job was active longer than specified deadline` | `activeDeadlineSeconds: 10` for a ~36s job | Raise the deadline | 04 (killed from outside) |
| 21 | `portal-web` + `portal-smoke-test` | All pods `Running`; smoke test `Connection refused` | `get endpointslices`: endpoints exist but `PORTS <unset>`; Service `targetPort: http`, container port is named `web` | Named `targetPort` doesn't match the container port name | `targetPort: web` (or rename the port) | 06 stage 2 |
| 22 | `audit-log` | `CrashLoopBackOff`, exit 1 | `logs --previous`: `PermissionError: [Errno 13] Permission denied: '/var/log/audit'` | Runs as UID 1000 but writes to a root-owned path | Mount an `emptyDir` at `/var/log/audit` | 03/04 |
| 23 | `fx-rates` | `1/1 Running`, **restarts climbing** | Events: `Liveness probe failed: dial tcp ...:8080: connect: connection refused` | Liveness `tcpSocket` on 8080; app listens on 9898 | `port: 9898` | 02 |
| 24 | `ledger-sync` (CronJob) | No Jobs ever, nothing failing | `get cronjob` → `SUSPEND True`, `LAST SCHEDULE <none>` | CronJob was suspended | `kubectl patch cronjob ledger-sync -p '{"spec":{"suspend":false}}'` | 03 (nothing failed) |
| 25 | `customer-portal` | Deployment `0/2`, **no pods exist** | `describe rs`: `error looking up service account workshop/customer-portal: serviceaccount "customer-portal" not found` | ServiceAccount missing | Create the ServiceAccount, then `kubectl rollout restart deploy/customer-portal` (the ReplicaSet does retry by itself, but it waits longer each time) | 19 (the ReplicaSet holds the error) |

## Debrief: the patterns that matter

- **Use the exit code to sort out restart loops.** With `1` or `2`, the app told you why in its logs (#3, #14, #22). `137 + OOMKilled` is the kernel (#8), and `137 + Error` is often a probe (Lab 02). Probe kills don't always look like that, though: the app in #7 and #23 shuts down cleanly on SIGTERM, so you'll see `Completed` and exit `0`. The `Killing` event tells you it was the probe. `128` means the container never started (#13).
- **If there are no pods at all, look one level up.** When a Deployment shows `0/N` and `get pods` is empty, the error is on the **ReplicaSet** (#19, #25): `kubectl describe rs -l app=<name>`.
- **Running, Ready, and healthy are three different things.** #4 and #15 are `Running` with `0/1`. #23 is `1/1 Running` but keeps restarting. #9 and #21 look completely green and are still broken.
- **Something can be wrong without any errors.** #18 and #24 don't show a single error, because someone turned them off. Check annotations and the `SUSPEND` column.
- **Init container logs need `-c`.** By default, `kubectl logs <pod>` shows the main container, which never started (#5, #17).
- **Pending isn't always about CPU** (#2, #6, #11, #12). Read the reason in the event.
- **An EndpointSlice tells you which part is broken.** No addresses points to the selector (#9). Addresses with no port means a named port mismatch (#21). Addresses with `ready: false` means a readiness problem (#4).
