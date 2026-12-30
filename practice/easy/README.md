# Easy Exercises

These are twenty short, self-contained failures of the kind you'll meet in your first month running anything on Kubernetes. Each one takes 10-15 minutes, and the goal is to learn what the problem looks like and which command will show you the answer.

| ID | Exercise | Signature | Concepts |
|---|---|---|---|
| [E01](e01-wrong-registry/) | Right Tag, Wrong Repository | `ImagePullBackOff`; event ends `403 Forbidden` / `pull access denied` / `no such host` / `not found` | Image references, reading pull errors |
| [E02](e02-command-not-found/) | The Command That Isn't There | `RunContainerError` → `CrashLoopBackOff`, empty logs, `StartError` exit `128`, `executable file not found in $PATH` | `command` vs entrypoint, exit codes |
| [E03](e03-targetport-mismatch/) | Endpoints Exist, Nobody Answers | Caller gets `Connection refused`; pods Ready; EndpointSlice has addresses on the wrong port | `port` vs `targetPort`, EndpointSlices |
| [E04](e04-missing-configmap/) | The ConfigMap Nobody Copied | `CreateContainerConfigError`, `configmap "x" not found` | `envFrom`, `optional: true` |
| [E05](e05-wrong-namespace/) | "It's Not There" | `apply` said `created`, `get` says `No resources found` | Namespaces, context, `-A` |
| [E06](e06-selector-mismatch/) | The Selector That Doesn't Select | `apply` rejected: `selector` does not match template `labels`; later `field is immutable` | API validation, immutable fields |
| [E07](e07-resourcequota/) | Zero Pods, Zero Errors | Deployment `0/3`, **no pods**; ReplicaSet `FailedCreate … exceeded quota` / `must specify limits.memory` | ResourceQuota, ReplicaSet events |
| [E08](e08-missing-secret-volume/) | Stuck in ContainerCreating | `ContainerCreating` forever, `FailedMount … secret "x" not found` | Secret volumes, startup phases |
| [E09](e09-job-backofflimit/) | The Nightly Import That Gave Up | Job `Failed`, pods `Error`, `BackoffLimitExceeded`; logs have the traceback | Jobs, `backoffLimit`, TTL |
| [E10](e10-finalizer-stuck/) | The Pod That Won't Die | `delete` says `deleted` and hangs; `deletionTimestamp` + `finalizers` set; namespace stuck `Terminating` | Finalizers, `kubectl patch` |
| [E11](e11-unquoted-env-value/) | The Port Number That Wasn't a String | `apply` rejected: `cannot unmarshal number into Go struct field EnvVar…value of type string`; on update `cannot convert int64 to string` | YAML types, `--dry-run=server`, `kubectl explain` |
| [E12](e12-misplaced-resources/) | The Limits That Weren't There | `strict decoding error: unknown field "…env[1].resources"`; with `--validate=false` it runs with `resources: {}`, QoS `BestEffort` | Field validation, warnings, `jsonpath` |
| [E13](e13-env-vs-envfrom/) | The ConfigMap Change That Changed Nothing | All healthy; ConfigMap says `PJM-EAST`, `printenv` says `ERCOT`; `describe` shows the name under both `Environment Variables from:` and `Environment:` | `env` vs `envFrom` precedence, `exec printenv` |
| [E14](e14-localhost-bind/) | Works in the Container, Refused from Outside | `0/1`, restarts; probes `dial tcp 10.42.x.y:8080: connect: connection refused`; `exec wget 127.0.0.1` works; `netstat` shows `127.0.0.1:8080` | Listen address, pod networking |
| [E15](e15-nodeport-collision/) | The NodePort Somebody Already Has | `nodePort: Invalid value: 31847: provided port is already allocated`; `8443: provided port is not in the valid range` (passes `--dry-run=server`) | NodePort allocation and range |
| [E16](e16-cronjob-timezone/) | The Midnight Export That Ran at 8 PM | No error; `TIMEZONE <none>`; Job timestamps and container clock in UTC; only the CronJob with `timeZone` fires at your local time | CronJob `timeZone`, UTC timestamps |
| [E17](e17-secret-trailing-newline/) | The Password With an Invisible Character | Login fails; `describe secret` says `password: 15 bytes` for a 14-char password; decoded ends in `\n` | Secret encoding, `stringData`, decoding |
| [E18](e18-init-never-exits/) | The Migration That Finished but Never Left | `Init:0/1` forever, 0 restarts, no warnings; `logs -c migrate` shows success then `serving … on :8081`; init `State: Running` | Init containers, native sidecars |
| [E19](e19-oneshot-deployment/) | The Script That Succeeded Itself Into a Crash Loop | `Completed` ↔ `CrashLoopBackOff`; `Last State: Terminated, Reason: Completed, Exit Code: 0` | Deployment vs Job, `restartPolicy` |
| [E20](e20-probe-missing-binary/) | The Health Check That Needed curl | `Readiness probe errored … exec: "curl": executable file not found in $PATH` (never Ready); `Liveness probe failed: sh: curl: not found` → restarts | Exec vs `httpGet` probes |

## How to run an exercise

All commands run from the **repo root**. Each exercise lives in its own namespace (`practice-eNN`), so exercises don't interfere with each other or with the workshop labs.

1. **Read "The story"** in the exercise's README, and guess what you'll see before you run anything.
2. **Break it**: `kubectl apply -f practice/easy/eNN-…/broken.yaml`
3. **Investigate**: run the commands in order and try to name the problem before you open "What you should find." Always pass `-n practice-eNN`.
4. **Fix it**: `kubectl apply -f practice/easy/eNN-…/fixed.yaml`, then confirm it's healthy. Some exercises add a step, such as deleting a Job or removing a stray Deployment, and the README will tell you when that's the case.
5. **Clean up**: `kubectl delete namespace practice-eNN`

Every command works as-is in bash, zsh and PowerShell. Where an exercise shows an optional `grep`, the PowerShell equivalent is next to it. There's one quoting difference, with Windows PowerShell 5.1 and `kubectl patch` JSON, and E10 covers it.

### The first three commands, for every exercise

```bash
kubectl get pods -n practice-eNN                         # what state is it in?
kubectl describe pod -n practice-eNN <pod>               # Events, at the bottom: Kubernetes explains itself here
kubectl logs -n practice-eNN <pod> [--previous]          # only useful if the container actually started
```

In about half of these exercises the logs are empty. Sometimes the container never started (E01, E02, E04, E08), sometimes there was never a pod at all (E06, E07), and once it was somewhere else (E05). Part of what you're practicing is telling when logs can't help you. See [README.md#failure-signatures](../../README.md#failure-signatures) for the status quick reference.
