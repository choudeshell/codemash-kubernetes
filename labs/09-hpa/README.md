# Lab 09: The Autoscaler That Can't See

> **Signature:** `kubectl get hpa` shows `TARGETS: cpu: <unknown>/50%`. `describe hpa` shows `FailedGetResourceMetric ... missing request for cpu`. Under load, replicas never change.

## The story

The first business day of the month is the Black Friday of utility bills, when every customer's invoices land at once. The team added an HPA last quarter "for exactly this." But when the load arrives, latency climbs and the replica count stays at 1.

## Break it

```bash
kubectl apply -f labs/09-hpa/broken.yaml
kubectl apply -f labs/09-hpa/load.yaml
kubectl get hpa rate-calculator -w           # give it ~60s. Ctrl-C.
```

## Investigate

```bash
kubectl describe hpa rate-calculator         # Conditions and Events
kubectl top pod -l app=rate-calculator       # metrics-server CAN see usage...
kubectl get deploy rate-calculator -o jsonpath='{.spec.template.spec.containers[0].resources}'
```

<details>
<summary>What you should find</summary>

```
NAME              REFERENCE                    TARGETS              MINPODS   MAXPODS   REPLICAS
rate-calculator   Deployment/rate-calculator   cpu: <unknown>/50%   1         5         1
```

```
Warning  FailedGetResourceMetric  failed to get cpu utilization: missing request for cpu in container api of Pod rate-calculator-...
```

(For the first ~30s you may also see `no metrics returned from resource metrics API`. That's normal for brand-new pods that metrics-server hasn't scraped yet. If it doesn't go away, the problem is metrics-server.)

`kubectl top` shows real CPU usage, so metrics-server is fine. The HPA works out utilization as usage ÷ request, and these pods don't have a CPU request, so it has nothing to divide by.
</details>

## Fix it

```bash
kubectl apply -f labs/09-hpa/fixed.yaml
kubectl get hpa rate-calculator -w           # TARGETS climbs well past 50%, REPLICAS climbs
kubectl delete -f labs/09-hpa/load.yaml
kubectl get hpa rate-calculator -w           # scale-down is deliberately slow (5 min window)
```

## Takeaways

- `<unknown>` in the HPA targets means it can't compute the metric. Either metrics-server is missing (in which case `kubectl top` fails too) or the pods have no request for that resource.
- Every container in the pod needs a request, including sidecars.
- Scaling up is fast, but scaling down waits on purpose (300s stabilization by default).
- You've now seen requests matter in three places: scheduling (Lab 01), QoS/eviction (Lab 04), and autoscaling.

## Clean up

```bash
kubectl delete -f labs/09-hpa/broken.yaml --ignore-not-found
kubectl delete -f labs/09-hpa/load.yaml --ignore-not-found
```
