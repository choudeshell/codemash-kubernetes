# Lab 06: It's Always DNS (Except When It's the Selector)

> **Signature, stage 1:** app logs say `bad address`, `no such host`, `NXDOMAIN`, or `Name or service not known`. The app is `Running` with 0 restarts and logs an "application" error.
>
> **Signature, stage 2:** the name resolves, but you get `Connection refused` (or a timeout) to the **ClusterIP**. The Service has **no endpoints**.

## The story

The storefront team reports that "inventory is down." The inventory team replies that their pods are green and their dashboards look fine. Both teams are describing what they see accurately, and twenty minutes go by in a Slack thread before anyone runs a `kubectl` command.

The real clue is in the storefront's logs. It's worded like an application error, so that's how everyone treats it.

## Break it

```bash
kubectl apply -f labs/06-dns/broken.yaml
kubectl -n shop logs deploy/storefront -f      # Ctrl-C after a few lines
```

## Investigate: stage 1

```bash
kubectl get svc -A | grep stock                                    # Windows: | findstr stock
kubectl -n shop exec deploy/storefront -- cat /etc/resolv.conf
kubectl -n shop exec deploy/storefront -- nslookup stock.shop.svc.cluster.local
kubectl -n shop exec deploy/storefront -- nslookup stock.inventory.svc.cluster.local
```

<details>
<summary>What you should find</summary>

```
ERROR rendering product page: inventory unavailable: wget: bad address 'stock:9898'
```

`resolv.conf`:

```
search shop.svc.cluster.local svc.cluster.local cluster.local
nameserver 10.43.0.10
options ndots:5
```

A short name like `stock` is tried as `stock.shop.svc.cluster.local` first, because the search path starts with the pod's own namespace. The Service lives in `inventory`, so the short name `stock` only works from there. That's why it worked when the inventory team tested it.

The full name for a Service is `<service>.<namespace>.svc.cluster.local`. `stock.inventory` also works through the search path.

> **Tool gotcha:** busybox `nslookup` handles search domains differently from the real resolver, so `nslookup stock.inventory` can say NXDOMAIN while `wget http://stock.inventory` works. When you use `nslookup`, always give it the FQDN.
</details>

Fix stage 1 in place:

```bash
kubectl -n shop set env deploy/storefront INVENTORY_URL=http://stock.inventory:9898/
kubectl -n shop rollout status deploy/storefront
kubectl -n shop logs deploy/storefront --tail=3
```

## Investigate: stage 2

You'll now get a different error, which is progress.

```bash
kubectl -n inventory get svc stock -o wide                        # look at SELECTOR
kubectl -n inventory get endpointslices -l kubernetes.io/service-name=stock
kubectl -n inventory get pods --show-labels
kubectl -n inventory describe svc stock                           # Endpoints: empty (older kubectl prints <none>)
```

<details>
<summary>What you should find</summary>

```
wget: can't connect to remote host (10.43.8.235): Connection refused
```

```
NAME    TYPE        CLUSTER-IP    PORT(S)    SELECTOR
stock   ClusterIP   10.43.8.235   9898/TCP   app=stock-api

NAME          ADDRESSTYPE   PORTS     ENDPOINTS
stock-fdp5d   IPv4          <unset>   <unset>

stock-58b4d9f66d-dg5tl   1/1   Running   app=stock,pod-template-hash=...
```

The Service selects `app=stock-api`, but the pods are labeled `app=stock`. Kubernetes doesn't treat a selector that matches nothing as an error, so you still get a ClusterIP and a DNS record. There's just nothing behind them.
</details>

## Fix it

```bash
kubectl apply -f labs/06-dns/fixed.yaml
kubectl -n inventory get endpointslices -l kubernetes.io/service-name=stock
kubectl -n shop logs deploy/storefront --tail=3
```

## Stretch: break DNS for everyone

```bash
kubectl -n kube-system scale deploy coredns --replicas=0
kubectl -n shop logs deploy/storefront --tail=3 -f       # what changes? what's the error now?
kubectl -n kube-system scale deploy coredns --replicas=1
```

If one name fails, the problem is with that name (wrong namespace, typo, missing Service). If every name fails, the problem is DNS itself (CoreDNS down, NetworkPolicy blocking port 53, node DNS).

## Takeaways

- Take the error text literally. `bad address` or `no such host` is DNS. `connection refused` means the connection was actively turned away (no endpoints, wrong port). `timeout` means packets are going nowhere (NetworkPolicy, wrong IP, dead node).
- Calls to another namespace need `<svc>.<ns>`. Short names only work inside the same namespace.
- An empty `Endpoints:` line (`<none>` in older kubectl) means either the selector doesn't match or no pods are Ready. EndpointSlices tell you which: no addresses is a selector problem, and addresses marked `ready: false` is a readiness problem.
- Debug from inside the cluster: `kubectl exec` into the caller, or run `kubectl run tmp --rm -it --image=busybox:1.36 -- sh`.

## Clean up

```bash
kubectl delete namespace shop inventory
```
