# Medium Exercises

In the main labs, one `describe` usually gets you to the answer. These exercises take a bit more digging, because the cause is split across two objects or comes from a setting you wouldn't think to check: a policy in the namespace, a default injected at admission, a quota shared with another team, or two settings that are each fine on their own.

M01 (NetworkPolicy default-deny) and M05 (CPU throttling) are now part of the main workshop as [Lab 07](../../labs/07-network-policy/) and [Lab 08](../../labs/08-cpu-throttle/).

Every exercise was run on the workshop cluster (k3d, k8s 1.34), and the output under "What you should find" is copied from those runs. Pod names, IPs, and timestamps will differ on your cluster.

| ID | Exercise | Signature | Concepts |
|---|---|---|---|
| [M02](m02-pdb-drain/) | The Drain That Never Finishes | `drain` loops on `Cannot evict pod as it would violate the pod's disruption budget`; `ALLOWED DISRUPTIONS 0` | PodDisruptionBudget, eviction API, cordon/uncordon |
| [M03](m03-anti-affinity/) | High Availability, Zero Availability | 1/3 Running, rest Pending: `didn't match pod anti-affinity rules`; the fix's pods are Pending too: `didn't satisfy existing pods anti-affinity rules` | Required vs preferred anti-affinity, topologySpreadConstraints |
| [M04](m04-limitrange-defaults/) | The Limit Nobody Set | `OOMKilled` at `64Mi` when the Deployment has no `resources:` at all; annotation `kubernetes.io/limit-ranger` | LimitRange, admission defaults, manifest vs live pod |
| [M06](m06-graceful-shutdown/) | Every Deploy Drops Requests | Caller errors (`RemoteDisconnected`, refused, timeout) only during `rollout restart`; server logs `SIGTERM received, exiting immediately` | Termination sequence, preStop, draining, readiness |
| [M07](m07-readonly-rootfs/) | Hardened Into a Crash Loop | Exit 1 CrashLoop, `Read-only file system`; flip the flag and it becomes `Permission denied` | securityContext, readOnlyRootFilesystem, emptyDir, fsGroup |
| [M08](m08-statefulset-dns/) | The Cluster That Can't Find Itself | StatefulSet 3/3 Ready, but `ledger-1.ledger-headless...` is `NXDOMAIN`; the governing Service doesn't exist | StatefulSet serviceName, headless Services, per-pod DNS |
| [M09](m09-ephemeral-eviction/) | Evicted for Hoarding | Pile of dead pods with 0 restarts; `Reason: Evicted`, `Pod ephemeral local storage usage exceeds the total limit of containers 50Mi` | ephemeral-storage limits, kubelet eviction, emptyDir sizeLimit |
| [M10](m10-cronjob-pileup/) | The CronJob That Ate the Namespace | CronJob `ACTIVE 3`; an unrelated Deployment's rollout fails with `exceeded quota: team-budget` | concurrencyPolicy, Job deadlines, ResourceQuota |
| [M11](m11-hostnetwork-dns/) | On the Node's Network, Off the Cluster's DNS | hostNetwork pod: `Try again` / `bad address` for `*.svc.cluster.local`, reaches the ClusterIP by IP; resolv.conf has the node's nameserver | hostNetwork, dnsPolicy, ClusterFirstWithHostNet, host ports |
| [M12](m12-tmpfs-emptydir/) | The RAM Disk Counts as RAM | `OOMKilled` with process RSS 14MiB; restarts die instantly; `df` shows tmpfs = memory limit | emptyDir `medium: Memory`, cgroup shmem, sizeLimit |
| [M13](m13-cpu-count-workers/) | The App Counted the Node's CPUs | `OOMKilled` at startup; log says `os.cpu_count()=8` under a 2-CPU limit | CPU quota vs visible cores, worker sizing, downward API |
| [M14](m14-configmap-shadows-app/) | The Config File Ate the Binary | `StartError` exit 128: `exec: "./podinfo": … no such file or directory` | volume mounts shadow image dirs, `kubectl debug --copy-to`, subPath |
| [M15](m15-pod-security-restricted/) | Created, Forbidden, and Quiet About It | Deployment 0/N, no pods, RS `FailedCreate … violates PodSecurity "restricted:latest"`, then `non-numeric user` | Pod Security Admission, securityContext, runAsNonRoot |
| [M16](m16-publish-not-ready/) | Ready or Not, Here Comes Traffic | 503s during rollouts while new pods are 0/1; EndpointSlice `ready=true serving=false` | publishNotReadyAddresses, EndpointSlice conditions, readiness |
| [M17](m17-expired-tls-cert/) | The Certificate Expired at Midnight | client `certificate has expired`, server logs clean; error persists after Secret update until restart | TLS Secrets, `openssl x509`, SANs, Secrets don't reload |
| [M18](m18-hpa-vs-gitops-replicas/) | Two Owners for One Number | HPA 6 → sync → Deployment 2/2 → 4 → 6; RS scale-down events the HPA didn't make | HPA, GitOps re-apply, last-applied, field ownership |
| [M19](m19-volume-node-affinity/) | The Data Stayed Behind | Pending: `didn't match PersistentVolume's node affinity` after a nodeSelector/toleration change | PV nodeAffinity, local-path, WaitForFirstConsumer |
| [M20](m20-service-link-env/) | Kubernetes Set My Environment Variable | `invalid literal for int(): 'tcp://10.43.x.x:80'` from an env var nobody set | Service env vars, enableServiceLinks, env collisions |

## How to run an exercise

1. **Pick one and read only the top of its README**, meaning the Signature and The story. Leave the `<details>` blocks closed for now.
2. **Break it.** `broken.yaml` creates a separate namespace for each exercise, `practice-mNN`. Run the commands from the repo root.
3. **Investigate before you peek.** Run the listed commands in order, and say or write down what each one tells you and what it rules out. All the commands are plain `kubectl` and work the same in bash, zsh, and PowerShell.
4. **Open "What you should find"** and compare. If your output is different, try to work out why. That's often where you learn the most.
5. **Fix it** with `fixed.yaml`. Some exercises need an extra step, like deleting stuck Jobs, scaling to 0 first, or uncordoning a node. The README tells you when.
6. **Clean up** with `kubectl delete namespace practice-mNN`.

Some exercises involve waiting. M10, for example, needs about 4 minutes for the CronJob to pile up, which is a good time to read ahead in the README's Takeaways.

> **M02 cordons your only general-purpose worker node.** Follow its instructions exactly, and run `kubectl uncordon k3d-hardparts-agent-0` after every drain attempt. If pods across the cluster suddenly go Pending, check `kubectl get nodes` for `SchedulingDisabled` first.

> **Stuck?** The commands in each Investigate section start with the symptom and work toward the cause. If you're lost, go back to the first one and read its output again, slowly. The answer is usually already on your screen.
