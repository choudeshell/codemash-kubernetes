# M 16: Ready or Not, Here Comes Traffic

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** readiness vs Service routing, EndpointSlice conditions (`ready`/`serving`), `publishNotReadyAddresses`, headless Services for StatefulSets, rollout errors

> **Signature:** Clients get intermittent `503`s (and the odd timeout) on every deploy and at startup, while `kubectl get pods` shows the new pods as `0/1` (not Ready) and the readiness probe is doing its job. The EndpointSlice lists the not-ready pod with `ready=true serving=false`.

## The story

tariff-lookup needs about 30 seconds after start to load rate tables, and it answers `503` until then. The team handled this properly, with a readiness probe that fails until the tables are loaded. In the load test, rollouts were clean.

In production, the billing portal logs a burst of `503 Service Unavailable` on every tariff-lookup deploy. The team tries a longer `initialDelaySeconds`, then a startup probe, and nothing changes. The pods aren't Ready, so how is anyone talking to them?

Nobody has looked at the Service, which was copied from a StatefulSet tutorial three months ago.

## Break it

```bash
kubectl apply -f practice/medium/m16-publish-not-ready/broken.yaml -f practice/medium/m16-publish-not-ready/client.yaml
kubectl -n practice-m16 rollout status deploy/tariff-lookup
kubectl -n practice-m16 logs portal-client --tail=5          # the first ~30s are all 503s: every pod is still warming
```

Wait about a minute so everything is warm, then deploy a new version:

```bash
kubectl -n practice-m16 rollout restart deploy/tariff-lookup
kubectl -n practice-m16 logs portal-client -f                # watch the errors column, Ctrl-C after the rollout
```

## Investigate

Run these during the rollout (open a second terminal, or re-run `rollout restart`):

```bash
kubectl -n practice-m16 get pods
kubectl -n practice-m16 get endpointslices -o wide
kubectl -n practice-m16 get endpointslices -o jsonpath='{range .items[*].endpoints[*]}{.targetRef.name}{"  ready="}{.conditions.ready}{"  serving="}{.conditions.serving}{"  terminating="}{.conditions.terminating}{"\n"}{end}'
kubectl -n practice-m16 describe deploy tariff-lookup             # Readiness probe
kubectl -n practice-m16 get svc tariff-lookup -o yaml             # read the whole spec
```

<details>
<summary>What you should find</summary>

During the rollout, one new pod is warming up, and it's correctly not Ready:

```
NAME                             READY   STATUS    RESTARTS   AGE
tariff-lookup-58b79d7658-lncjk   1/1     Running   0          61s
tariff-lookup-58b79d7658-m4nxk   1/1     Running   0          61s
tariff-lookup-58b79d7658-mr27s   1/1     Running   0          61s
tariff-lookup-76c795bc7d-cpqk8   0/1     Running   0          12s
```

But the EndpointSlice has all four pods, and the not-ready one is marked `ready=true`:

```
tariff-lookup-58b79d7658-m4nxk  ready=true  serving=true  terminating=false
tariff-lookup-58b79d7658-lncjk  ready=true  serving=true  terminating=false
tariff-lookup-58b79d7658-mr27s  ready=true  serving=true  terminating=false
tariff-lookup-76c795bc7d-cpqk8  ready=true  serving=false  terminating=false
```

`serving=false` is the pod's real readiness. `ready=true` is what kube-proxy routes on, and it's been overridden. You can see the effect in the client log:

```
03:07:59 requests=120 ok=59 errors=61
03:08:04 requests=130 ok=63 errors=67
03:08:09 requests=140 ok=69 errors=71
...
03:09:24 requests=280 ok=177 errors=103
```

Here are the error types over the rollout:

```
     98 ERROR: wget: server returned error: HTTP/1.0 503 Service Unavailable
      2 ERROR: wget: download timed out
```

The 503s come from warming pods. The timeouts come from old pods that had already exited but were still listed, because with this flag terminating pods stay in rotation too.

The cause is in the Service spec:

```yaml
spec:
  publishNotReadyAddresses: true
```

`publishNotReadyAddresses: true` tells Kubernetes to publish every selected pod's address regardless of readiness. It exists for StatefulSet peer discovery: a database or consensus cluster (etcd, ZooKeeper, Cassandra) needs its members to find each other by DNS *before* any of them is Ready, because they can't become Ready without each other. On a client-facing Service, it switches off the protection your readiness probe provides.

> The pods, the Deployment and the probe are all correct here. The bug is in a different object, which is why `describe pod` alone won't find it.
</details>

## Fix it

Delete the line from the client-facing Service. (If you need peer discovery, use a separate headless Service for that, and keep this one for clients.)

```bash
kubectl apply -f practice/medium/m16-publish-not-ready/fixed.yaml
kubectl -n practice-m16 get svc tariff-lookup -o jsonpath='{.spec.publishNotReadyAddresses}'      # empty = false
kubectl -n practice-m16 rollout restart deploy/tariff-lookup
kubectl -n practice-m16 get endpointslices -o jsonpath='{range .items[*].endpoints[*]}{.targetRef.name}{"  ready="}{.conditions.ready}{"  serving="}{.conditions.serving}{"\n"}{end}'
kubectl -n practice-m16 rollout status deploy/tariff-lookup
kubectl -n practice-m16 logs portal-client --since=2m | grep -E "requests=|ERROR"
```

PowerShell: `kubectl -n practice-m16 logs portal-client --since=2m | Select-String "requests=|ERROR"`

<details>
<summary>What you should see</summary>

The warming pod is now `ready=false`, so kube-proxy skips it:

```
tariff-lookup-76c795bc7d-cpqk8  ready=true  serving=true
tariff-lookup-76c795bc7d-rjjnp  ready=true  serving=true
tariff-lookup-76c795bc7d-dvk5l  ready=true  serving=true
tariff-lookup-65d77b9cb5-88wpd  ready=false  serving=false
```

Here's a full rollout of three slow-starting pods:

```
03:09:34 requests=300 ok=197 errors=103
03:09:40 requests=310 ok=207 errors=103
...
03:10:40 requests=430 ok=327 errors=103
03:10:46 ERROR: wget: download timed out
03:10:47 requests=440 ok=336 errors=104
...
03:11:18 requests=500 ok=396 errors=104
```

There are no 503s at all, and the errors counter only went from 103 to 104 over a whole rollout. That one timeout is a different, smaller problem: an old pod exited on SIGTERM a moment before every node stopped routing to it. That's the graceful-shutdown race from M06 (fix: a short `preStop` sleep).
</details>

## Takeaways

- A readiness probe only protects you if the Service honours it. `publishNotReadyAddresses: true` makes the Service ignore readiness entirely, including for terminating pods.
- EndpointSlice conditions tell you what the data plane sees. `serving` is the pod's own readiness, and `ready` is what traffic is routed on. If they disagree, look at the Service.
- `publishNotReadyAddresses` belongs on headless Services that StatefulSet members use to find each other. Give clients a separate, normal Service.
- If pods are 0/1 but still get traffic, check the Service before you start adjusting the probe.

## Seen in the wild

StatefulSet examples for databases and message brokers commonly include `publishNotReadyAddresses: true` (often next to `clusterIP: None`), and the whole Service block gets copied when someone adds a regular client-facing Service, or turns a headless Service into a ClusterIP one. It looks like harmless metadata. The symptom (errors only during deploys and scale-ups) is easy to misread as a slow app or a probe tuning problem, so teams often spend their time adjusting probe timings that were already correct.

## Clean up

```bash
kubectl delete namespace practice-m16
```
