# Kubernetes: The Hard Parts, Learned the Easy Way

**Come in able to deploy. Leave able to diagnose.**

Most people who use Kubernetes can't debug it. They can deploy to it, because somebody else wrote the manifests and the pipeline works. Then one day a pod goes `Pending` and stays there, and the whole team is lost.

So we spend four hours breaking a cluster on purpose. A pod that won't schedule. A probe that kills a healthy service. A ConfigMap change that does nothing. A process the kernel kills without a word. A rollout stuck at 1 of 3. DNS that looks like an app bug. I've hit every one of these in production, and every one of them is boring once you know what it looks like. None of them are obvious the first time.

*CodeMash 2026 PreCompiler · DevOps · Intermediate · 4 hours*

## What you'll leave with

- A repeatable first five minutes for any misbehaving cluster
- Real comfort with `kubectl describe`, `kubectl get events`, and `kubectl logs --previous`
- A set of failure signatures you'll recognize the next time you see them
- This repo: [11 labs](labs/), [72 practice exercises](practice/), and the scripts to run them again with your team

## Setup

**Do this before you show up.** Conference wifi plus sixty people pulling images at once is its own failure mode, and it's not one of ours. Give it 20 minutes. You're done when `kubectl get nodes` shows three `Ready` nodes.

### What you need

| Tool | Version | Why |
|---|---|---|
| Docker | Docker Desktop, Rancher Desktop (dockerd mode), OrbStack, Colima, or Docker Engine on Linux | k3d runs Kubernetes nodes as containers |
| **k3d** | **v5.9.0 or newer.** v5.6 and older fail on Docker 29: the server node restarts forever | Builds the cluster |
| kubectl | v1.32 or newer | Talks to the cluster |
| git | anything | Gets you this repo |

4 GB of RAM free for Docker and about 3 GB of disk. Apple Silicon and x86 both work.

### macOS

```bash
brew install --cask docker          # or: brew install orbstack, or colima
brew install k3d kubectl
k3d version                          # v5.9.0 or newer
```

### Windows

Pick one and stick with it all day.

**PowerShell (easiest):**

```powershell
winget install -e --id Docker.DockerDesktop
winget install -e --id Kubernetes.kubectl
choco install k3d                    # or: scoop install k3d
```

No package manager? Grab `k3d-windows-amd64.exe` from the [k3d releases](https://github.com/k3d-io/k3d/releases), rename it `k3d.exe`, and put it on your `PATH`. If PowerShell won't run the scripts, use `powershell -ExecutionPolicy Bypass -File .\setup\setup.ps1`.

**WSL2:** `wsl --install -d Ubuntu`, install Docker Desktop with WSL integration turned on for Ubuntu, then follow the Linux steps inside Ubuntu (skip installing Docker). Clone the repo into `~/`, not `/mnt/c/`.

### Linux

```bash
curl -fsSL https://get.docker.com | sh && sudo usermod -aG docker "$USER"    # then log out and back in
curl -LO "https://dl.k8s.io/release/$(curl -Ls https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl"
sudo install -m 0755 kubectl /usr/local/bin/kubectl && rm kubectl            # use arm64 on ARM
curl -s https://raw.githubusercontent.com/k3d-io/k3d/main/install.sh | bash
docker info                                                                  # has to work without sudo
```

### Build the cluster

```bash
git clone https://github.com/choudeshell/codemash_2026_wip.git
cd codemash_2026_wip/kubernetes
./setup/setup.sh                     # Windows: .\setup\setup.ps1
```

That creates a k3d cluster called `hardparts` (one control plane, two workers, one of them tainted for Lab 01), loads the three images the labs use so you don't need the network later, and makes `workshop` your default namespace.

```bash
kubectl apply -f labs/00-baseline/
kubectl rollout status deploy/web    # "successfully rolled out" means you're ready
```

Stop it until the workshop with `k3d cluster stop hardparts`. Start it again with `k3d cluster start hardparts`.

### When setup goes sideways

| What you see | What to do |
|---|---|
| `node ... is running=true in status=restarting` | k3d is too old for your Docker. Upgrade to v5.9.0+. |
| `Cannot connect to the Docker daemon` | Start Docker. On Linux, make sure you're in the `docker` group. |
| `WARN: preload failed` | Not fatal. Pods will pull images the first time. Re-run setup on better wifi. |
| kubectl is talking to some other cluster | `kubectl config use-context k3d-hardparts` |
| `kubectl top` says metrics aren't available | Give it a minute after the cluster starts. |
| `x509` errors pulling images on a work laptop | Your company's proxy is in the way. Do setup at home or on a personal machine. |

### bash and PowerShell

Every `kubectl` command in the labs is the same in both. Only the glue changes.

| bash | PowerShell |
|---|---|
| `./setup/reset.sh` | `.\setup\reset.ps1` |
| `./scripts/first-five.sh -n workshop` | `.\scripts\first-five.ps1 -Namespace workshop` |
| `... \| grep stock` | `... \| Select-String stock` |
| `... \| tail -5` | `... \| Select-Object -Last 5` |
| line continuation `\` | line continuation `` ` `` |

## The labs

Each lab is 15 minutes of hands-on time. Every one has a README with the story, what to run, what you should find (real output from a real cluster), the fix, and what to take away.

| Lab | What breaks | What it looks like |
|---|---|---|
| [00](labs/00-baseline/) | Nothing. This is what healthy looks like. | `1/1 Running`, 0 restarts, boring events |
| [01](labs/01-pending/) | A pod that won't schedule | `FailedScheduling: 0/3 nodes are available` |
| [02](labs/02-liveness/) | A probe that kills a healthy app | Restarts climb, logs stop mid-sentence, exit 137 |
| [03](labs/03-configmap/) | A ConfigMap change that does nothing | `configured`, 0 restarts, old value |
| [04](labs/04-oomkilled/) | The kernel kills your process | `OOMKilled`, exit 137, logs look fine |
| [05](labs/05-rollout-hang/) | A rollout stuck at 1 of 3 | `1 out of 3 new replicas have been updated...` |
| [06](labs/06-dns/) | DNS, then a bad selector | `bad address`, then `Connection refused` |
| [07](labs/07-network-policy/) | A "secure by default" NetworkPolicy | DNS and calls fail from one namespace only |
| [08](labs/08-cpu-throttle/) | A CPU limit that strangles the app | Exit 137 without OOM, probe timeouts |
| [09](labs/09-hpa/) | An autoscaler that can't see | `TARGETS: <unknown>/50%` |
| [10](labs/10-retry-storm/) | A retry storm that outlives its cause | One slow service, 16x the traffic, stays down |

Run `./setup/reset.sh` between labs if things get messy.

## Agenda

| Time | |
|---|---|
| 0:00 | Welcome, setup check |
| 0:15 | Lab 00: what healthy looks like |
| 0:30 | The first five minutes |
| 0:40 | Lab 01, Lab 02, Lab 03 |
| 1:25 | ☕ |
| 1:35 | Lab 04, Lab 05, Lab 06, Lab 07 |
| 2:35 | ☕ |
| 2:45 | Lab 08, Lab 09, Lab 10 |
| 3:30 | Practice round |
| 3:50 | Wrap-up |

## The first five minutes

When something's wrong, do this before you touch anything. All of it is read-only. You can't make it worse.

1. **Nodes.** `kubectl get nodes` and `kubectl top nodes`. If a node is sick, everything else is a symptom.
2. **What's unhappy.** `kubectl get pods -A`. Read `READY`, `STATUS`, and `RESTARTS` together. `Running` by itself means nothing.
3. **What the cluster's been saying.** `kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp`
4. **Describe it.** `kubectl describe pod <pod>`. Read it from the bottom up. Events first, then Last State and the exit code.
5. **Its last words.** `kubectl logs <pod> --previous`

Or run all five at once: `./scripts/first-five.sh -n <namespace>` (Windows: `.\scripts\first-five.ps1 -Namespace <namespace>`).

Don't delete the pod to see if that helps. The new one fails the same way, and you just threw away its `--previous` logs.

## Failure signatures

| STATUS | What it means | Look at |
|---|---|---|
| `Pending` | The scheduler said no | `describe` → Events |
| `ContainerCreating` (stuck) | Volumes or networking aren't ready | `describe` → Events (`FailedMount`) |
| `ImagePullBackOff` | Can't get the image | `describe` → Events |
| `CreateContainerConfigError` | A Secret, ConfigMap, or key is missing | `describe` → Events |
| `Init:0/1` | An init container hasn't finished | `logs <pod> -c <init-container>` |
| `CrashLoopBackOff` | It started and died, more than once | `describe` → Last State, then `logs --previous` |
| `Running`, `0/1` | Started, never got Ready | `describe` → Events (`Unhealthy`) |
| `Running`, `1/1`, wrong behavior | It's fine. Its inputs aren't. | Config, DNS, endpoints |
| Deployment `0/N`, no pods | The ReplicaSet can't create them | `describe rs` (quota, ServiceAccount, PodSecurity) |

| Exit code | Meaning |
|---|---|
| `1`, `2` | The app quit on purpose. It probably told you why. Read the logs. |
| `128` | It never started. Bad command or binary. Logs are empty. |
| `137` + `OOMKilled` | The kernel killed it at the memory limit. |
| `137` + `Error` | Something sent SIGKILL. Usually a liveness probe. |
| `143` | Clean SIGTERM shutdown. Usually fine. |

| Error text | Meaning |
|---|---|
| `bad address`, `no such host`, `NXDOMAIN` | DNS. The name doesn't exist from where the caller is standing. |
| `connection refused` | Got to the IP, nothing was listening. No endpoints, wrong port, app not up yet. |
| `i/o timeout`, `context deadline exceeded` | Packets went nowhere, or the app is too slow. |
| `Insufficient cpu` / `Insufficient memory` | Requests don't fit. Has nothing to do with actual usage. |
| `untolerated taint` | The node is reserved and the pod isn't invited. |

## What's in here

```
setup/              k3d cluster config, setup / reset / teardown (.sh and .ps1)
labs/00..10/        the workshop labs: README, broken, fixed
practice/
  quick/            25 five-minute scenarios for the practice round + ANSWERS.md
  easy/ medium/ extreme/   47 more, each in its own namespace
scripts/
  first-five.sh|.ps1    the first five minutes, as a script
  practice.sh|.ps1      deploy a random practice scenario
slides/             the deck (.pptx), built from build-deck.js
```

The labs only use three small public images, `ghcr.io/stefanprodan/podinfo:6.7.1`, `python:3.12-alpine`, and `busybox:1.36`. Setup loads them into the cluster so everything works offline.

## Run it again with your team

Pick one lab or practice exercise per sprint retro. Read the story out loud, everybody guesses what `get pods` will show, investigate with only the three commands, and have the person who's debugged the fewest clusters drive. [practice/README.md](practice/README.md) has the details.
