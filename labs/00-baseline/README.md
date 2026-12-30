# Lab 00: What Healthy Looks Like

**Time:** 15 min · **Concepts:** Pods, Deployments, Services, ConfigMaps, Secrets, probes, `describe`, events, logs

It's hard to spot a broken app if you've never looked closely at a working one. So before we break anything, we'll deploy something that works and read through all of it.

Everything in [web.yaml](web.yaml) is correct. There's a ConfigMap, a Secret, and a two-replica Deployment with probes, requests, and limits, plus a Service in front of it.

## Deploy it

```bash
kubectl apply -f labs/00-baseline/
kubectl rollout status deploy/web
kubectl get pods -o wide
```

You should see two pods, both `1/1` and `Running` with 0 restarts, on `k3d-hardparts-agent-0`. Get used to those columns, because you'll be reading them all day.

## Read describe, top to bottom

```bash
kubectl describe pod -l app=web
```

Find each of these and say out loud what it means:

- **Node:** where the pod landed. Why that node and not the other two? (Hint: taints.)
- **Labels:** `app=web`, which is how the Service finds the pods.
- **Containers → State:** `Running`, with a `Started` time.
- **Last State:** empty, because no container has died yet.
- **Limits / Requests:** a 64Mi limit, with 32Mi and 50m requested.
- **Liveness / Readiness:** what the probes hit, how often, and how many failures it takes before something happens.
- **Environment:** the ConfigMap and the Secret both show up here.
- **Conditions:** `Ready True`.
- **Events:** at the very bottom. From now on, read this part first.

## Read the events

```bash
kubectl get events --sort-by=.lastTimestamp
```

A healthy pod only has a few events: `Scheduled`, `Pulled`, `Created`, `Started`. As you go through the labs, look for the lines that don't belong in that list.

Events are namespaced, and they expire after about an hour. If something broke yesterday, its events are already gone.

## Read the logs, and the logs of the one that died

```bash
kubectl logs deploy/web
kubectl logs deploy/web --previous
```

The second command fails with `previous terminated container ... not found`. On a healthy pod that's what you want to see, since it means no container has died.

## Hit it through the Service

```bash
kubectl get svc web
kubectl get endpointslices -l kubernetes.io/service-name=web
kubectl exec deploy/web -- wget -qO- http://web/ | head -8
```

The EndpointSlice lists both pod IPs because the Service's selector matches the pods' labels. When that list is empty, the Service can't send traffic to your app, however healthy the app is. You'll see that happen in Lab 06.

## The three commands

| Command | Answers |
|---|---|
| `kubectl describe` | What does Kubernetes think happened to this thing? |
| `kubectl get events` | What has the cluster been complaining about lately? |
| `kubectl logs --previous` | What did the container say right before it died? |

These three will get you through most of the labs. The harder part is learning which one to try first.

## Clean up

Leave it running. Lab 01 and the practice round use it as a healthy workload in the background.
