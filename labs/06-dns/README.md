# Lab 06: It's Always DNS (Except When It's the Selector)

> **Signature, stage 1:** app logs say `bad address`, `no such host`, `NXDOMAIN`, or `Name or service not known`. The app is `Running` with 0 restarts and logs an "application" error.
>
> **Signature, stage 2:** the name resolves, but you get `Connection refused` (or a timeout) to the **ClusterIP**. The Service has **no endpoints**.

## The story

The storefront team reports "inventory is down." The inventory team replies that their pods are green and their dashboards are fine. Both teams are right. Twenty minutes go by in a Slack thread before anyone runs a single `kubectl` command.

The error is in the storefront's logs, phrased as an application error, so everyone reads it as one.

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

A short name like `stock` is tried as `stock.shop.svc.cluster.local` first, because **the search path starts with the pod's own namespace.** The service lives in `inventory`. So `stock` only works from inside `inventory`. That's why it worked in the inventory team's tests.

The name for a Service is `<service>.<namespace>.svc.cluster.local`. `stock.inventory` also works through the search path.

> **Tool gotcha:** busybox `nslookup` handles search domains differently from the real resolver, so `nslookup stock.inventory` can say NXDOMAIN while `wget http://stock.inventory` works. In `nslookup`, always use the full FQDN.
</details>

Fix stage 1 in place:

```bash
kubectl -n shop set env deploy/storefront INVENTORY_URL=http://stock.inventory:9898/
kubectl -n shop rollout status deploy/storefront
kubectl -n shop logs deploy/storefront --tail=3
```

## Investigate: stage 2

New error. Progress!

```bash
kubectl -n inventory get svc stock -o wide                        # look at SELECTOR
kubectl -n inventory get endpointslices -l kubernetes.io/service-name=stock
kubectl -n inventory get pods --show-labels
kubectl -n inventory describe svc stock                           # Endpoints: <none>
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

The Service selects `app=stock-api`. The pods are labeled `app=stock`. **A Service with a selector that matches nothing is perfectly valid YAML**, so you get a ClusterIP and DNS record that lead nowhere.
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

When **one** name fails, it's that name (wrong namespace, typo, missing Service). When **every** name fails, it's DNS itself (CoreDNS down, NetworkPolicy blocking port 53, node DNS).

## Takeaways

- **Read the error text literally.** `bad address` / `no such host` = DNS. `connection refused` = something answered "nobody here" (no endpoints, wrong port). `timeout` = packets going nowhere (NetworkPolicy, wrong IP, dead node).
- Cross-namespace calls need `<svc>.<ns>`. Short names only work inside the same namespace.
- `Endpoints: <none>` = selector mismatch **or** no pods are Ready. Check both: EndpointSlices with no addresses means a selector problem, and addresses marked `ready: false` means a readiness problem.
- Debug from **inside** the cluster: `kubectl exec` into the caller, or run `kubectl run tmp --rm -it --image=busybox:1.36 -- sh`.

## Clean up

```bash
kubectl delete namespace shop inventory
```
