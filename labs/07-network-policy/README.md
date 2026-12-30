# Lab 07: Secure by Default, Broken by Default

**Time:** 15 min · **Concepts:** NetworkPolicy, default-deny, DNS egress, refused vs timeout

> **Signature:** every pod is `1/1 Running` with 0 restarts. The Service has healthy endpoints. Yet the client's DNS lookups fail (`Try again` / `connection timed out; no servers could be reached`) **and** calls to the Service's IP fail too. When **everything** fails from one namespace at the same moment, the problem is in the namespace, not in the apps.

## The story

Security review flagged that "any pod can talk to anything," so the platform team rolled out a `default-deny-all` NetworkPolicy to every namespace on Friday afternoon. On Monday the invoice builder can't fetch tariff rates, so no utility invoices go out. The tariff team says their API is up, and it does answer fine on `localhost`. The invoice team says nothing in their code has changed, which is also true.

Neither team thinks to check NetworkPolicy, because neither team deployed one.

## Break it

```bash
kubectl apply -f labs/07-network-policy/broken.yaml
kubectl -n lab-07 get pods                         # all Running, all Ready
kubectl -n lab-07 logs deploy/invoice-builder -f   # Ctrl-C after a few lines
```

## Investigate

Rule out the common causes first, then look at what sits between the pods.

```bash
kubectl -n lab-07 get pods -o wide
kubectl -n lab-07 get endpointslices                        # does the Service have a backend?
kubectl -n lab-07 exec deploy/tariff-api -- wget -qO- http://localhost:9898/version   # is the API alive?
kubectl -n lab-07 exec deploy/invoice-builder -- nslookup tariff-api.lab-07.svc.cluster.local
kubectl -n lab-07 get svc tariff-api                         # note the CLUSTER-IP
kubectl -n lab-07 exec deploy/invoice-builder -- wget -T 3 -qO- http://<CLUSTER-IP>:9898/version
kubectl -n lab-07 get networkpolicy
kubectl -n lab-07 describe networkpolicy default-deny-all
```

<details>
<summary>What you should find</summary>

In the client logs, both steps fail every time:

```
dns  tariff-api.lab-07.svc.cluster.local FAILED: [Errno -3] Try again
http 10.43.52.68:9898 FAILED after 0.0s: <urlopen error [Errno 111] Connection refused>
```

But everything looks fine on the server side:

```
NAME               ADDRESSTYPE   PORTS   ENDPOINTS    AGE
tariff-api-h4ptm   IPv4          9898    10.42.0.38   84s
```

```
$ kubectl -n lab-07 exec deploy/tariff-api -- wget -qO- http://localhost:9898/version
{
  "commit": "6b7aab8a10d6ee8b895b0a5048f4ab0966ed29ff",
  "version": "6.7.1"
}
```

The app is up and the Service has an endpoint, but the client can't reach either one. Here's DNS from the client, followed by a direct call to the Service's IP:

```
;; connection timed out; no servers could be reached

nslookup: write to '10.43.0.10': Connection refused
```

```
wget: can't connect to remote host (10.43.52.68): Connection refused
```

The useful clue is the DNS failure. `10.43.0.10` is cluster DNS, and every other namespace is resolving names just fine right now. That puts the problem between this namespace and everything else:

```
NAME               POD-SELECTOR   AGE
default-deny-all   <none>         72s

Spec:
  PodSelector:     <none> (Allowing the specific traffic to all pods in this namespace)
  Allowing ingress traffic:
    <none> (Selected pods are isolated for ingress connectivity)
  Allowing egress traffic:
    <none> (Selected pods are isolated for egress connectivity)
  Policy Types: Ingress, Egress
```

`podSelector: {}` selects every pod. Listing `Egress` in `policyTypes` with no egress rules blocks all outbound traffic, **including DNS**.

> **Refused vs timeout on this cluster.** On most CNIs (Calico, Cilium, AWS VPC CNI), a NetworkPolicy *drops* packets silently, and you get `i/o timeout` / `context deadline exceeded` after however long your client waits. k3s enforces NetworkPolicy with **kube-router**, which *rejects* blocked packets, so here you get an instant `Connection refused` instead. The pattern to look for is the same either way: the endpoint is healthy, the app answers on localhost, and the caller still can't connect. Normally `refused` means "no endpoints or wrong port" (see Lab 06). If the endpoints are fine, suspect a policy.
</details>

## Fix it

Keep the default-deny policy, since it's a good baseline, and add what the apps need. That's DNS egress for every pod, plus both sides of the invoice-builder → tariff-api connection (egress from the client and ingress to the server).

```bash
kubectl apply -f labs/07-network-policy/fixed.yaml
kubectl -n lab-07 get networkpolicy
kubectl -n lab-07 logs deploy/invoice-builder --tail=2      # wait ~10s for the next attempt
```

```
dns  tariff-api.lab-07.svc.cluster.local -> 10.43.52.68
http 10.43.52.68:9898 OK in 0.00s
```

> If you want to experiment, delete only `allow-dns-egress`. DNS will break again while the call by IP keeps working. Put it back when you're done.

## Takeaways

- NetworkPolicies are additive allow-lists. Once any policy selects a pod for a direction, anything in that direction that isn't explicitly allowed is blocked.
- An egress default-deny always needs a DNS allow rule to go with it (UDP **and** TCP 53 to `k8s-app=kube-dns` in `kube-system`). Otherwise every name lookup in the namespace fails.
- When both sides have default-deny, a connection needs egress on the client and ingress on the server. If you only fix one side, it looks the same as not fixing it at all.
- If the endpoints are healthy and the app answers on localhost but the caller can't connect, something in the path is blocking it. `kubectl get networkpolicy -n <ns>` only takes a couple of seconds, so run it early.
- Find out how your CNI blocks traffic: dropped packets (`timeout`) on most, rejected packets (`refused`) on kube-router/k3s.

## Clean up

```bash
kubectl delete namespace lab-07
```
