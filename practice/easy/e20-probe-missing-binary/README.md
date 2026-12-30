# E20: The Health Check That Needed curl

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** `exec` vs `httpGet` probes, probe "errored" vs "failed", what's actually inside an image

> **Signature:** `0/1 Running`, `RESTARTS` climbing, `Last State: Terminated, Exit Code: 137`. Events: `Readiness probe errored and resulted in unknown state: … exec: "curl": executable file not found in $PATH` and `Liveness probe failed: sh: curl: not found`, then `failed liveness probe, will be restarted`. The app's log is one clean line.

## The story

The interval-data ingest service receives 15-minute meter reads from the utilities' AMI head-end systems. It had no health checks, so a reviewer asked for some. The developer copied the probes from the customer portal team's manifest, `curl -fsS http://localhost:…/healthz`, which work fine there. Since the deploy, the ingest pod has never been Ready and restarts every 20 seconds, and meter reads are piling up upstream.

## Break it

```bash
kubectl apply -f practice/easy/e20-probe-missing-binary/broken.yaml
kubectl get pods -n practice-e20 -w          # Ctrl-C after ~2 restarts
```

## Investigate

```bash
kubectl describe pod -n practice-e20 -l app=interval-ingest          # Last State, Events
kubectl logs -n practice-e20 deploy/interval-ingest --previous       # did the app complain?
kubectl exec -n practice-e20 deploy/interval-ingest -- curl -fsS http://localhost:8080/healthz    # run the probe yourself
kubectl exec -n practice-e20 deploy/interval-ingest -- wget -qO- http://127.0.0.1:8080/healthz   # is the app actually healthy?
```

<details>
<summary>What you should find</summary>

```
NAME                              READY   STATUS    RESTARTS     AGE
interval-ingest-7d7bf974f-9nzqs   0/1     Running   4 (2s ago)   79s
```

```
    Last State:     Terminated
      Reason:       Error
      Exit Code:    137
    Ready:          False
    Restart Count:  4
Events:
  Warning  Unhealthy  79s                kubelet  spec.containers{ingest}: Readiness probe errored and resulted in unknown state: rpc error: code = Unknown desc = failed to exec in container: failed to start exec "04ef4a99…": OCI runtime exec failed: exec failed: unable to start container process: exec: "curl": executable file not found in $PATH
  …
  Warning  Unhealthy  24s (x9 over 74s)  kubelet  spec.containers{ingest}: Liveness probe failed: sh: curl: not found
  Normal   Killing    4s (x4 over 64s)   kubelet  spec.containers{ingest}: Container ingest failed liveness probe, will be restarted
```

`--previous` logs:

```
interval-ingest listening on 0.0.0.0:8080
```

The app didn't log an error, because it was killed from outside (exit **137** = SIGKILL; see Lab 02).

Running the probe yourself gives the same error the readiness probe got:

```
error: Internal error occurred: … OCI runtime exec failed: exec failed: unable to start container process: exec: "curl": executable file not found in $PATH
```

and checking with a tool the image does have shows the app is fine:

```
ok
```

**`exec` probes run inside your container, with your container's binaries.** `python:3.12-alpine` has `sh` and busybox `wget` but no `curl`. The portal team's image (podinfo) happens to ship curl, which is why the same probe works there.

The two probes broke in different ways, and the difference matters:

| Probe | Command | Event | Effect |
|---|---|---|---|
| readiness | `["curl", …]` | `Readiness probe **errored** and resulted in unknown state` | The runtime couldn't start `curl` at all. The result is "unknown," so the pod never becomes Ready |
| liveness | `["sh", "-c", "curl … \|\| exit 1"]` | `Liveness probe **failed**: sh: curl: not found` | `sh` started fine and couldn't find `curl` (127), so `\|\| exit 1` made the probe exit with 1. That's a real failure, so after 3 the kubelet kills the container |

We tested the readiness form on liveness too. With a bare `["curl", …]` liveness probe, the kubelet logged "errored … unknown state" every 5 seconds for over 3 minutes and **never restarted the pod**. It just sat at `0/1 Running`, 0 restarts. So depending on how the command is written, a missing binary gives you either a restart loop or a pod that's silently never Ready. In both cases the Service gets no endpoints.
</details>

## Fix it

Use `httpGet` probes. The kubelet makes the HTTP request itself, so nothing has to exist inside the image:

```bash
kubectl apply -f practice/easy/e20-probe-missing-binary/fixed.yaml
kubectl rollout status deploy/interval-ingest -n practice-e20
kubectl get pods -n practice-e20
kubectl describe pod -n practice-e20 -l app=interval-ingest
```

```
NAME                               READY   STATUS    RESTARTS   AGE
interval-ingest-559db45687-4lkjd   1/1     Running   0          42s
```

```
    Restart Count:  0
    Liveness:     http-get http://:8080/healthz delay=5s timeout=1s period=5s successThreshold=1 failureThreshold=3
    Readiness:    http-get http://:8080/readyz delay=0s timeout=1s period=5s successThreshold=1 failureThreshold=3
```

If you really need an `exec` probe (for example, a check that isn't HTTP), use something the image has and test it with `kubectl exec` first. Here, `wget -q -O /dev/null http://127.0.0.1:8080/healthz` exits `0` (tested).

## Seen in the wild

Probes get copied between services the same way Dockerfiles do, and `curl` is the most common hidden dependency. It's in many full Debian/Ubuntu-based images but missing from Alpine, distroless and "slim" images. This outage often happens later on: an image is slimmed down or switched to a distroless base to fix security findings, curl disappears, and every pod starts failing its exec probe on the next deploy, even though nothing about the app changed.

## Takeaways

- `exec` probes depend on what's inside the image. Prefer `httpGet` / `tcpSocket` / `grpc` probes, which the kubelet runs itself.
- `probe errored … unknown state` means the command couldn't even start. `probe failed` means it ran and returned non-zero (or a bad HTTP status). Only real failures count toward `failureThreshold`.
- `executable file not found in $PATH` in a probe event means the same thing as in E02: that binary isn't in this image.
- Run the probe command yourself with `kubectl exec` before trusting it.
- Slimming down an image can break probes even though the app code didn't change.

## Clean up

```bash
kubectl delete namespace practice-e20
```
