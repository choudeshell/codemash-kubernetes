# Lab 09: The Autoscaler That Can't See

> **Signature:** `kubectl get hpa` shows `TARGETS: cpu: <unknown>/50%`. `describe hpa` shows `FailedGetResourceMetric ... missing request for cpu`. Under load, replicas never change.

## The story

Black Friday for utility bills is the first business day of the month, when every customer's invoices land at once. The team added an HPA last quarter "for exactly this." Load arrives, latency climbs, and the replica count sits at 1.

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

(For the first ~30s you may also see `no metrics returned from resource metrics API`. That's normal for brand-new pods; metrics-server hasn't scraped them yet. If it **persists**, metrics-server is the problem.)

`kubectl top` shows real CPU usage, so metrics-server is fine. The HPA computes **usage ÷ request**. There's no request, so there's no denominator.
</details>

## Fix it

```bash
kubectl apply -f labs/09-hpa/fixed.yaml
kubectl get hpa rate-calculator -w           # TARGETS climbs well past 50%, REPLICAS climbs
kubectl delete -f labs/09-hpa/load.yaml
kubectl get hpa rate-calculator -w           # scale-down is deliberately slow (5 min window)
```

## Takeaways

- `<unknown>` in HPA targets = it can't compute the metric. Either metrics-server is missing (`kubectl top` fails too) or the pods have **no request** for that resource.
- Every container in the pod needs the request, sidecars included.
- Scale-up is fast, scale-down waits (default 300s stabilization). That's intentional, not a bug.
- Requests now matter three ways: scheduling (Lab 01), QoS/eviction (Lab 04), and autoscaling.

## Clean up

```bash
kubectl delete -f labs/09-hpa/broken.yaml --ignore-not-found
kubectl delete -f labs/09-hpa/load.yaml --ignore-not-found
```
