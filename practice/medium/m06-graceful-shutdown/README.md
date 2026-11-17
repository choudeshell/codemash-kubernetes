# M 06: Every Deploy Drops Requests

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** pod termination sequence, SIGTERM, preStop hooks, readiness probes, endpoint propagation

> **Signature:** zero errors in steady state. Then, **only while a rollout is running**, a burst of `RemoteDisconnected`, `ConnectionResetError`, `ConnectionRefusedError`, or `TimeoutError` on the caller side, about 10 per deploy here. The server's last log line is `SIGTERM received, exiting immediately`. No pod restarts, no warning events, and the rollout reports success.

## The story

The billing service calls the meter-read API thousands of times an hour. Every time meter-api deploys, billing logs a handful of failed calls, and a few invoices go out with "estimated" reads instead of actual ones. The deploy dashboard is green: `successfully rolled out`, zero restarts. The meter-api team says, "Our service never went down, we have three replicas and a rolling update."

They're right that it never went *down*. It just stopped answering some requests for a fraction of a second, three times per deploy.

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

Note `total_err` before and after. Do it twice: the number is your **errors per deploy**.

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

Client, steady state then one rollout:

```
02:25:41 last 5s: ok=488 err=0  total_err=6
02:25:46 last 5s: ok=492 err=0  total_err=6
02:25:51 last 5s: ok=490 err=0  total_err=6
02:25:56 last 5s: ok=452 err=11 (RemoteDisconnected x10, TimeoutError x1)  total_err=17
02:26:01 last 5s: ok=488 err=0  total_err=17
02:26:06 last 5s: ok=457 err=11 (ConnectionResetError x1, RemoteDisconnected x9, TimeoutError x1)  total_err=28
```

(Those first 6 errors, before any rollout, are `ConnectionRefusedError`: the client started while the pods were `Running` but Python hadn't bound its port yet. No readiness probe, so Kubernetes sent traffic anyway. That's the same bug at the other end of a pod's life.)

Server logs of a pod being replaced:

```
02:20:11 meter-api listening on :8080
02:21:00 SIGTERM received, exiting immediately
```

`describe deploy`: no readiness probe, no `lifecycle`, default 30s grace period that the app never uses.

**The pod deletion race.** When a pod is deleted, two things start **at the same time**, and nothing orders them:

1. The kubelet runs the `preStop` hook (if any), then sends **SIGTERM** to the container.
2. The endpoints controller removes the pod from the Service's EndpointSlices, and **then** every node's kube-proxy rewrites its rules.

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

This first rollout still drops requests, because the **old** pods being replaced are the broken ones. Now measure again:

```bash
kubectl -n practice-m06 rollout restart deploy/meter-api
kubectl -n practice-m06 rollout status deploy/meter-api
kubectl -n practice-m06 logs deploy/billing-client --tail=8
```

<details>
<summary>What you should see</summary>

```
02:26:31 last 5s: ok=461 err=14 (RemoteDisconnected x14)  total_err=42    <- applying fixed.yaml (old pods still broken)
02:26:36 last 5s: ok=482 err=1 (TimeoutError x1)  total_err=43
02:26:41 last 5s: ok=493 err=0  total_err=43
...                                                                         <- two more rollouts here
02:27:31 last 5s: ok=494 err=0  total_err=43
02:27:36 last 5s: ok=488 err=0  total_err=43
```

Zero errors across three graceful rollouts. A pod being replaced now logs:

```
02:27:20 meter-api listening on :8080
02:27:51 SIGTERM received, draining for 3s
02:27:54 drained, exiting
```

The `Killing` event for that pod was at 02:27:46. The 5 seconds between `Killing` and `SIGTERM` is the `preStop` sleep. You'll also see harmless `Readiness probe failed: HTTP probe failed with statuscode: 503` events on terminating pods. That's the app reporting "I'm leaving" on purpose.
</details>

What `fixed.yaml` changes:

1. **`preStop: sleep 5`**: the kubelet waits 5s **before** sending SIGTERM, giving endpoint removal time to reach every node. This one change does most of the work.
2. **Drain on SIGTERM**: fail `/readyz`, answer in-flight and keep-alive requests with `Connection: close` for 3s, then exit cleanly.
3. **readinessProbe**: new pods get traffic only once they actually answer.
4. `terminationGracePeriodSeconds: 20` covers preStop + drain with room to spare. If they run past the grace period, the pod gets SIGKILL anyway.

## Takeaways

- Kubernetes does **not** wait for traffic to stop before sending SIGTERM. Removing a pod from endpoints and signaling it happen in parallel. A `preStop` sleep is the standard way to close that gap.
- An app that exits immediately on SIGTERM drops requests on **every** deploy, scale-down, and node drain. "Rolled out successfully with zero restarts" doesn't mean zero errors.
- Measure errors per deploy from the **caller's** side. The server never sees the requests it dropped.
- A readiness probe guards the start of a pod's life. preStop + draining guard the end. You need both.
- Python as PID 1 ignores SIGTERM by default (Lab 02). This app handled it, just badly. Handling the signal is only half the job; **what you do** with it matters.

## Clean up

```bash
kubectl delete namespace practice-m06
```
