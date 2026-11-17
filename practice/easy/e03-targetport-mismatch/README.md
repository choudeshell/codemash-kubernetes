# E03: Endpoints Exist, Nobody Answers

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** Service `port` vs `targetPort`, EndpointSlices, `connection refused`

> **Signature:** the caller logs `Connection refused` to the Service's ClusterIP. The backend pods are `1/1 Running` and Ready, and the Service **has endpoints**, but every endpoint's port is one nobody listens on (`10.42.0.48:8080`).

## The story

The invoice calculator fetches tariffs from `tariff-api` every few seconds. After the tariff team's "standardize all services on 8080" ticket, every invoice run fails. The tariff team points at their dashboard: two pods, both Ready, zero restarts. The readiness probe passes. "Our service is up, it's your client."

They're both partly right, which is why this takes a while.

## Break it

```bash
kubectl apply -f practice/easy/e03-targetport-mismatch/broken.yaml
kubectl rollout status deploy/tariff-api -n practice-e03
kubectl logs -n practice-e03 deploy/invoice-calc --tail=5
```

## Investigate

```bash
kubectl get pods -n practice-e03 -o wide                  # are the backends healthy? note their IPs
kubectl get svc tariff-api -n practice-e03 -o wide
kubectl describe svc tariff-api -n practice-e03           # Port, TargetPort, Endpoints
kubectl get endpointslices -n practice-e03                # which PORT do the endpoints use?
kubectl describe pod -n practice-e03 -l app=tariff-api    # which port does the container listen on?
```

Now prove it by skipping the Service and calling a pod directly (use a pod IP from `get pods -o wide`):

```bash
kubectl exec -n practice-e03 deploy/invoice-calc -- wget -q -T 3 -O - http://<pod-ip>:8080/healthz
kubectl exec -n practice-e03 deploy/invoice-calc -- wget -q -T 3 -O - http://<pod-ip>:9898/healthz
```

<details>
<summary>What you should find</summary>

The caller:

```
02:09:18 ERROR fetching tariffs: wget: can't connect to remote host (10.43.245.222): Connection refused
02:09:21 ERROR fetching tariffs: wget: can't connect to remote host (10.43.245.222): Connection refused
```

The name resolved (no `bad address`), so this isn't DNS. Something answered and said "nobody here."

The backends are fine:

```
NAME                           READY   STATUS    RESTARTS   AGE   IP
tariff-api-c77c88675-27p49     1/1     Running   0          37s   10.42.0.48
tariff-api-c77c88675-nf4rz     1/1     Running   0          37s   10.42.0.49
```

The Service **does** have endpoints, which rules out a selector problem:

```
Port:                     <unset>  80/TCP
TargetPort:               8080/TCP
Endpoints:                10.42.0.49:8080,10.42.0.48:8080
```

```
NAME               ADDRESSTYPE   PORTS   ENDPOINTS               AGE
tariff-api-cx96s   IPv4          8080    10.42.0.49,10.42.0.48   38s
```

The pod's `describe` says `Port: 9898/TCP`. Calling the pod directly settles it:

```
$ … wget … http://10.42.0.48:8080/healthz
wget: can't connect to remote host (10.42.0.48): Connection refused
command terminated with exit code 1

$ … wget … http://10.42.0.48:9898/healthz
{
  "status": "OK"
}
```

The readiness probe passes because it talks to the container on its **named port** (`http` = 9898) and never goes through the Service. **Ready means the probe passed, not that the Service can reach the pod.**

### Contrast: no endpoints at all

Scale the backend to zero and watch the caller:

```bash
kubectl scale deploy/tariff-api -n practice-e03 --replicas=0
kubectl get endpointslices -n practice-e03
kubectl logs -n practice-e03 deploy/invoice-calc --tail=2
```

```
NAME               ADDRESSTYPE   PORTS     ENDPOINTS   AGE
tariff-api-cx96s   IPv4          <unset>   <unset>     53s

02:09:47 ERROR fetching tariffs: wget: can't connect to remote host (10.43.245.222): Connection refused
```

**The caller sees exactly the same error.** (On this cluster kube-proxy rejects traffic to a Service with no endpoints. You may see one `download timed out` while the pods are going away.) The client can't tell "wrong port" from "nobody home". Only the EndpointSlice can:

| EndpointSlice shows | Problem |
|---|---|
| `ENDPOINTS <unset>` | Selector matches no pods, or no pod is Ready (see Lab 06) |
| Addresses present, port wrong | `targetPort` doesn't match what the container listens on (this exercise) |
| Addresses present, port right | It's the app, or a NetworkPolicy (that one usually times out instead) |

Put it back before you fix: `kubectl scale deploy/tariff-api -n practice-e03 --replicas=2`
</details>

## Fix it

```bash
kubectl apply -f practice/easy/e03-targetport-mismatch/fixed.yaml
kubectl get endpointslices -n practice-e03            # PORTS now 9898
kubectl logs -n practice-e03 deploy/invoice-calc --tail=2
```

```
NAME               ADDRESSTYPE   PORTS   ENDPOINTS               AGE
tariff-api-cx96s   IPv4          9898    10.42.0.62,10.42.0.61   82s

02:23:03 OK tariffs loaded: { "status": "OK" }
```

(Applying the fix also restarts `invoice-calc`, so give it a few seconds before you read its logs.)

The fix uses `targetPort: http`, the **name** of the container port. If the app moves to another port later, only the Deployment changes and the Service keeps working.

## Takeaways

- `port` is what callers use (`tariff-api:80`). `targetPort` is where traffic goes on the pod. The two are independent, and nothing checks that `targetPort` matches anything.
- **Endpoints exist + connection refused = wrong port.** No endpoints + connection refused = selector or readiness.
- A passing readiness probe doesn't prove the Service path works. The probe goes straight to the container.
- Use named ports (`targetPort: http`) so the Service follows the container.
- To split "Service problem" from "app problem", call a **pod IP** directly from inside the cluster.

## Clean up

```bash
kubectl delete namespace practice-e03
```
