# Lab 00: What Healthy Looks Like

**Time:** 15 min · **Concepts:** Pods, Deployments, Services, ConfigMaps, Secrets, probes, `describe`, events, logs

You can't spot broken if you've never looked hard at working. So before we break anything, we look at something that works and read all of it.

Everything in [web.yaml](web.yaml) is correct. A ConfigMap, a Secret, a Deployment with two replicas, probes, requests and limits, and a Service in front of it.

## Deploy it

```bash
kubectl apply -f labs/00-baseline/
kubectl rollout status deploy/web
kubectl get pods -o wide
```

Two pods, `1/1`, `Running`, 0 restarts, both on `k3d-hardparts-agent-0`. Remember those columns. You'll read them a hundred times today.

## Read describe, top to bottom

```bash
kubectl describe pod -l app=web
```

Find each of these and say out loud what it means:

- **Node.** Where it landed. Why that node and not the other two? (Hint: taints.)
- **Labels.** `app=web`. The Service finds the pods by this.
- **Containers → State.** `Running`, and a `Started` time.
- **Last State.** Empty. Nothing has died. Good.
- **Limits / Requests.** 64Mi limit, 32Mi and 50m requested.
- **Liveness / Readiness.** What they hit, how often, and how many failures before something happens.
- **Environment.** The ConfigMap and the Secret both show up here.
- **Conditions.** `Ready True`.
- **Events.** At the very bottom. Read this part first every time from now on.

## Read the events

```bash
kubectl get events --sort-by=.lastTimestamp
```

A healthy pod's life is boring: `Scheduled`, `Pulled`, `Created`, `Started`. That's the whole story. Every lab today adds a line to this list that shouldn't be there.

Events are namespaced and they expire after about an hour. If something broke yesterday, the events are gone.

## Read the logs, and the logs of the one that died

```bash
kubectl logs deploy/web
kubectl logs deploy/web --previous
```

The second one errors: `previous terminated container ... not found`. On a healthy pod that's good news. Nothing has died, so there's nothing to show.

## Hit it through the Service

```bash
kubectl get svc web
kubectl get endpointslices -l kubernetes.io/service-name=web
kubectl exec deploy/web -- wget -qO- http://web/ | head -8
```

The EndpointSlice lists both pod IPs. That's the Service's selector matching the pods' labels. When that list is empty, nothing reaches your app no matter how healthy it is. Lab 06 is about exactly that.

## The three commands

| Command | Answers |
|---|---|
| `kubectl describe` | What does Kubernetes think happened to this thing? |
| `kubectl get events` | What has the cluster been complaining about lately? |
| `kubectl logs --previous` | What did the container say right before it died? |

That's most of it. The rest of the day is learning which one to reach for first.

## Clean up

Leave it running. Lab 01 and the practice round use it as background noise.
