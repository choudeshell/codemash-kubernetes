# Kubernetes: The Hard Parts, Learned the Easy Way

This is the repo for a four-hour, hands-on workshop about debugging Kubernetes.

Plenty of people deploy to Kubernetes every day without ever having to debug it. Somebody else wrote the manifests, the pipeline works, and life is good until a pod goes `Pending` and nobody on the team knows where to look.

The way to get better at that is practice, so we'll spend the workshop breaking a cluster on purpose and working out what happened. We'll look at pods that won't schedule, probes that kill healthy services, ConfigMap changes that don't seem to do anything, stuck rollouts, and DNS problems that look like app bugs. I've run into all of these in production. They're confusing the first time, but pretty easy to spot once you've seen them.

*CodeMash 2026 PreCompiler · DevOps · Intermediate · 4 hours*

## What you'll leave with

- A routine for the first five minutes of any cluster problem
- Practice with `kubectl describe`, `kubectl get events`, and `kubectl logs --previous`
- A feel for what the common failures look like, so you recognize them next time
- This repo: [11 labs](labs/), [72 practice exercises](practice/), and scripts so you can run them again with your team

## Setup

**Please do this before the workshop.** Conference wifi won't hold up well with a whole room pulling container images at once. Set aside about 20 minutes. You're done when `kubectl get nodes` shows three `Ready` nodes.

### What you need

| Tool | Version | Why |
|---|---|---|
| Docker | Docker Desktop, Rancher Desktop (dockerd mode), OrbStack, Colima, or Docker Engine on Linux | k3d runs Kubernetes nodes as containers |
| **k3d** | **v5.9.0 or newer.** v5.6 and older fail on Docker 29: the server node restarts forever | Builds the cluster |
| kubectl | v1.32 or newer | Talks to the cluster |
| git | anything | Gets you this repo |

You'll also need 4 GB of RAM free for Docker and about 3 GB of disk. Apple Silicon and x86 both work.

### macOS

```bash
brew install --cask docker          # or: brew install orbstack, or colima
brew install k3d kubectl
k3d version                          # v5.9.0 or newer
```

### Windows

You can use PowerShell or WSL2. Pick one and use it for the whole workshop.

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

### Pre-pull the images

**Do this at home, or anywhere with good wifi.** It's about 650 MB in total. With Docker running, paste this into bash or PowerShell:

```bash
docker pull rancher/k3s:v1.34.1-k3s1
docker pull ghcr.io/k3d-io/k3d-proxy:5.9.0
docker pull ghcr.io/k3d-io/k3d-tools:5.9.0
docker pull ghcr.io/stefanprodan/podinfo:6.7.1
docker pull python:3.12-alpine
docker pull busybox:1.36
```

The first three build the cluster. The last three are what the labs and practice exercises run. If `k3d version` shows something newer than v5.9.0, use that number for the `k3d-proxy` and `k3d-tools` tags.

Run `docker images` to check that all six are there. Then build the cluster while you're still on good wifi, because Kubernetes downloads a few system images of its own the first time it starts.

### Build the cluster

```bash
git clone https://github.com/choudeshell/codemash-kubernetes.git
cd codemash-kubernetes
./setup/setup.sh                     # Windows: .\setup\setup.ps1
```

That creates a k3d cluster called `hardparts` (one control plane, two workers, one of them tainted for Lab 01), copies the three lab images you just pulled onto its nodes so you don't need the network later, and makes `workshop` your default namespace.

```bash
kubectl apply -f labs/00-baseline/
kubectl rollout status deploy/web    # "successfully rolled out" means you're ready
```

Stop it until the workshop with `k3d cluster stop hardparts`. Start it again with `k3d cluster start hardparts`. Don't delete it, or you'll have to download the system images again.

### When setup goes sideways

| What you see | What to do |
|---|---|
| `node ... is running=true in status=restarting` | k3d is too old for your Docker. Upgrade to v5.9.0+. |
| `Cannot connect to the Docker daemon` | Start Docker. On Linux, make sure you're in the `docker` group. |
| `WARN: preload failed` | Not fatal. Pods will pull images the first time. [Pre-pull the images](#pre-pull-the-images) on better wifi, then re-run setup. |
| kubectl is talking to some other cluster | `kubectl config use-context k3d-hardparts` |
| `kubectl top` says metrics aren't available | Give it a minute after the cluster starts. |
| `x509` errors pulling images on a work laptop | Your company's proxy is in the way. Do setup at home or on a personal machine. |

### bash and PowerShell

Every `kubectl` command in the labs is the same in both. The differences are in the scripts and the shell syntax around them:

| bash | PowerShell |
|---|---|
| `./setup/reset.sh` | `.\setup\reset.ps1` |
| `./scripts/first-five.sh -n workshop` | `.\scripts\first-five.ps1 -Namespace workshop` |
| `... \| grep stock` | `... \| Select-String stock` |
| `... \| tail -5` | `... \| Select-Object -Last 5` |
| line continuation `\` | line continuation `` ` `` |

## The labs

Plan on about 15 minutes per lab. Each one has a README that sets up the problem, tells you what to run, and shows the output you should see (copied from a real cluster), followed by the fix and a few takeaways.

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

When something's wrong, go through these steps before you change anything. They're all read-only, so you can't make things worse.

1. **Nodes.** `kubectl get nodes` and `kubectl top nodes`. If a node is unhealthy, start there, because it's probably causing the other problems you're seeing.
2. **Pods.** `kubectl get pods -A`. Read `READY`, `STATUS`, and `RESTARTS` together. A pod can say `Running` and still be broken.
3. **Warnings.** `kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp`
4. **Details.** `kubectl describe pod <pod>`. Start at the bottom with the events, then work up to Last State and the exit code.
5. **Logs.** `kubectl logs <pod> --previous` shows what the container logged before it last died.

There's also a script that does all five: `./scripts/first-five.sh -n <namespace>` (Windows: `.\scripts\first-five.ps1 -Namespace <namespace>`).

Try not to delete the pod just to see if that helps. The replacement will usually fail the same way, and you'll have lost the `--previous` logs from the original.

## Failure signatures

| STATUS | What it means | Look at |
|---|---|---|
| `Pending` | The scheduler can't place it on a node | `describe` → Events |
| `ContainerCreating` (stuck) | Volumes or networking aren't ready | `describe` → Events (`FailedMount`) |
| `ImagePullBackOff` | Can't get the image | `describe` → Events |
| `CreateContainerConfigError` | A Secret, ConfigMap, or key is missing | `describe` → Events |
| `Init:0/1` | An init container hasn't finished | `logs <pod> -c <init-container>` |
| `CrashLoopBackOff` | It started and died, more than once | `describe` → Last State, then `logs --previous` |
| `Running`, `0/1` | Started, never got Ready | `describe` → Events (`Unhealthy`) |
| `Running`, `1/1`, wrong behavior | The pod is healthy, so the problem is probably something it depends on | Config, DNS, endpoints |
| Deployment `0/N`, no pods | The ReplicaSet can't create them | `describe rs` (quota, ServiceAccount, PodSecurity) |

| Exit code | Meaning |
|---|---|
| `1`, `2` | The app exited with an error. The logs will probably say why. |
| `128` | It never started. Bad command or binary. Logs are empty. |
| `137` + `OOMKilled` | The kernel killed it at the memory limit. |
| `137` + `Error` | Something sent SIGKILL. Usually a liveness probe. |
| `143` | Clean SIGTERM shutdown. Usually fine. |

| Error text | Meaning |
|---|---|
| `bad address`, `no such host`, `NXDOMAIN` | DNS. The name doesn't resolve from the caller's namespace. |
| `connection refused` | It reached the IP but nothing was listening. Check for missing endpoints, a wrong port, or an app that isn't up yet. |
| `i/o timeout`, `context deadline exceeded` | Packets are being dropped, or the app is too slow to answer. |
| `Insufficient cpu` / `Insufficient memory` | The pod's requests don't fit on a node. This is based on requests, not actual usage. |
| `untolerated taint` | The node has a taint that the pod doesn't tolerate. |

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
slides/             the deck (.pptx)
```

The labs only use three small public images, `ghcr.io/stefanprodan/podinfo:6.7.1`, `python:3.12-alpine`, and `busybox:1.36`. Setup loads them into the cluster so everything works offline.

## Run it again with your team

These work well as a short team exercise, maybe one per sprint retro. Read the story out loud and have everyone guess what `get pods` will show. Then investigate together using only `describe`, `get events`, and `logs --previous`, with whoever has the least debugging experience at the keyboard. There's more on this in [practice/README.md](practice/README.md).
