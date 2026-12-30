# M 06: Every Deploy Drops Requests

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** pod termination sequence, SIGTERM, preStop hooks, readiness probes, endpoint propagation

> **Signature:** zero errors in steady state. Then, **only while a rollout is running**, a burst of `RemoteDisconnected`, `ConnectionResetError`, `ConnectionRefusedError`, or `TimeoutError` on the caller side, about 10 per deploy here. The server's last log line is `SIGTERM received, exiting immediately`. No pod restarts, no warning events, and the rollout reports success.

## The story

The billing service calls the meter-read API thousands of times an hour. Every time meter-api deploys, billing logs a handful of failed calls, and a few invoices go out with "estimated" reads instead of actual ones. The deploy dashboard shows `successfully rolled out` and zero restarts. The meter-api team says, "Our service never went down, we have three replicas and a rolling update."

They're right that it never went down. But three times per deploy, it stopped answering some requests for a fraction of a second.

## Break it

```bash
kubectl apply -f practice/medium/m06-graceful-shutdown/broken.yaml -f practice/medium/m06-graceful-shutdown/client.yaml
kubectl -n practice-m06 rollout status deploy/meter-api
kubectl -n practice-m06 logs deploy/billing-client -f          # leave this running in its own terminal
```

Wait until you see a couple of `err=0` lines, then in another terminal:

```bash
kubectl -n practice-m06 rollout restart deploy/meter-api
kubectl -n practice-m06 rollout status deploy/meter-api
```

Compare `total_err` before and after. Do it twice, and you'll have a decent idea of your errors per deploy.

## Investigate

```bash
kubectl -n practice-m06 get pods -w                                    # during a rollout: watch Terminating vs Running
kubectl -n practice-m06 logs <a-terminating-meter-api-pod>             # grab one while it's Terminating
kubectl -n practice-m06 get endpointslices -w                          # during a rollout, in another terminal
kubectl -n practice-m06 describe deploy meter-api                      # probes? lifecycle hooks? strategy?
kubectl -n practice-m06 get cm meter-api -o yaml                       # what does the app do on SIGTERM?
```

<details>
<summary>What you should find</summary>

The client log, showing steady state and then one rollout:

```
02:25:41 last 5s: ok=488 err=0  total_err=6
02:25:46 last 5s: ok=492 err=0  total_err=6
02:25:51 last 5s: ok=490 err=0  total_err=6
02:25:56 last 5s: ok=452 err=11 (RemoteDisconnected x10, TimeoutError x1)  total_err=17
02:26:01 last 5s: ok=488 err=0  total_err=17
02:26:06 last 5s: ok=457 err=11 (ConnectionResetError x1, RemoteDisconnected x9, TimeoutError x1)  total_err=28
```

(The first 6 errors, before any rollout, are `ConnectionRefusedError`. The client started while the pods were `Running` but before Python had bound its port. There's no readiness probe, so Kubernetes sent traffic anyway. It's the same kind of bug at the other end of a pod's life.)

The server log from a pod being replaced:

```
02:20:11 meter-api listening on :8080
02:21:00 SIGTERM received, exiting immediately
```

`describe deploy` shows no readiness probe, no `lifecycle`, and the default 30s grace period, which the app never uses.

This is a race. When a pod is deleted, two things start at the same time, and nothing orders them:

1. The kubelet runs the `preStop` hook (if any), then sends SIGTERM to the container.
2. The endpoints controller removes the pod from the Service's EndpointSlices, and only then does every node's kube-proxy rewrite its rules.

Step 2 takes longer than step 1, sometimes a lot longer on a busy cluster. This app exits the instant SIGTERM arrives, so:

| Error | What happened |
|---|---|
| `RemoteDisconnected` / `ConnectionResetError` | a request was in flight, or a keep-alive connection was reused, when the process died |
| `ConnectionRefusedError` | a new connection reached the pod IP after the process was gone (or before a new pod was listening) |
| `TimeoutError` | a new connection was routed to an IP that no longer exists at all |
</details>

## Fix it

```bash
kubectl apply -f practice/medium/m06-graceful-shutdown/fixed.yaml
kubectl -n practice-m06 rollout status deploy/meter-api
```

This first rollout still drops requests, because the old pods being replaced are the broken ones. Now measure again:

```bash
kubectl -n practice-m06 rollout restart deploy/meter-api
kubectl -n practice-m06 rollout status deploy/meter-api
kubectl -n practice-m06 logs deploy/billing-client --tail=8
```

<details>
<summary>What you should see</summary>

This is from a separate run, with the fix applied and then three graceful rollouts:

```
03:12:52 last 5s: ok=473 err=1 (RemoteDisconnected x1)  total_err=18                    <- applying fixed.yaml (old pods still broken)
03:12:57 last 5s: ok=456 err=8 (RemoteDisconnected x7, TimeoutError x1)  total_err=26
03:13:02 last 5s: ok=484 err=0  total_err=26                                            <- graceful rollout 1 (03:13:01)
03:13:07 last 5s: ok=485 err=0  total_err=26
03:13:12 last 5s: ok=495 err=0  total_err=26
03:13:17 last 5s: ok=486 err=0  total_err=26                                            <- graceful rollout 2 (03:13:15)
03:13:22 last 5s: ok=488 err=0  total_err=26
03:13:27 last 5s: ok=489 err=0  total_err=26
03:13:32 last 5s: ok=486 err=0  total_err=26                                            <- graceful rollout 3 (03:13:30)
03:13:37 last 5s: ok=487 err=0  total_err=26
03:13:42 last 5s: ok=485 err=0  total_err=26
03:13:47 last 5s: ok=480 err=0  total_err=26
```

`total_err` stays at 26 through all three graceful rollouts, so none of them dropped a request. A pod being replaced now logs:

```
03:13:20 meter-api listening on :8080
03:13:37 SIGTERM received, draining for 3s
03:13:40 drained, exiting
```

The `Killing` event for that pod was at 03:13:32. The 5 seconds between `Killing` and `SIGTERM` is the `preStop` sleep. You'll also see harmless `Readiness probe failed: HTTP probe failed with statuscode: 503` events on terminating pods, which is the app deliberately reporting that it's on its way out.
</details>

What `fixed.yaml` changes:

1. **`preStop: sleep 5`** makes the kubelet wait 5s before sending SIGTERM, which gives endpoint removal time to reach every node. This one change does most of the work.
2. **Draining on SIGTERM** means the app fails `/readyz`, answers in-flight and keep-alive requests with `Connection: close` for 3s, then exits cleanly.
3. **The readinessProbe** keeps traffic away from new pods until they actually answer.
4. `terminationGracePeriodSeconds: 20` covers preStop + drain with room to spare. If they ran past the grace period, the pod would get SIGKILL anyway.

## Takeaways

- Kubernetes doesn't wait for traffic to stop before sending SIGTERM. Removing a pod from endpoints and signaling it happen in parallel, and a `preStop` sleep is the standard way to close that gap.
- An app that exits immediately on SIGTERM drops requests on every deploy, scale-down, and node drain. "Rolled out successfully with zero restarts" doesn't mean zero errors.
- Measure errors per deploy from the caller's side, because the server never sees the requests it dropped.
- You need protection at both ends of a pod's life: a readiness probe for the start, and preStop plus draining for the end.
- Python as PID 1 ignores SIGTERM by default (Lab 02). This app does handle it, but by quitting on the spot. What the handler does matters as much as having one.

## Clean up

```bash
kubectl delete namespace practice-m06
```
