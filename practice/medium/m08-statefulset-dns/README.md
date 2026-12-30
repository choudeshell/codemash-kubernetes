# M 08: The Cluster That Can't Find Itself

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** StatefulSet `serviceName`, headless Services, per-pod DNS, `hostname`/`subdomain`

> **Signature:** every StatefulSet pod is `1/1 Running`, `READY 3/3`, zero restarts, zero warning events. But the peers can't resolve each other: `ledger-1.ledger-headless.practice-m08.svc.cluster.local` returns `NXDOMAIN`, while the Service name `ledger.practice-m08.svc.cluster.local` resolves fine.

## The story

The invoice-history ledger runs as three replicas that elect a leader and replicate to each other. Each member finds the others at stable DNS names: `ledger-0.ledger-headless`, `ledger-1.ledger-headless`, and so on.

During a "manifest cleanup" sprint, someone noticed two Services for the ledger, `ledger` and `ledger-headless`, decided one was a duplicate, and deleted it. Kubernetes didn't complain, and every pod is still green. But the ledger has had no quorum since Tuesday, and invoices aren't being written anywhere.

## Break it

```bash
kubectl apply -f practice/medium/m08-statefulset-dns/broken.yaml
kubectl -n practice-m08 get sts,pods              # all green
kubectl -n practice-m08 logs ledger-1 --tail=3
```

## Investigate

```bash
kubectl -n practice-m08 get sts ledger -o jsonpath='{.spec.serviceName}'
kubectl -n practice-m08 get svc
kubectl -n practice-m08 get pod ledger-0 -o jsonpath='{.spec.hostname} {.spec.subdomain}'
kubectl -n practice-m08 exec ledger-0 -- nslookup ledger-1.ledger-headless.practice-m08.svc.cluster.local
kubectl -n practice-m08 exec ledger-0 -- nslookup ledger.practice-m08.svc.cluster.local
kubectl -n practice-m08 describe sts ledger                   # any warning about the missing Service?
```

<details>
<summary>What you should find</summary>

```
peer ledger-0.ledger-headless.practice-m08.svc.cluster.local UNRESOLVED, cannot form quorum
peer ledger-1.ledger-headless.practice-m08.svc.cluster.local UNRESOLVED, cannot form quorum
peer ledger-2.ledger-headless.practice-m08.svc.cluster.local UNRESOLVED, cannot form quorum
```

The StatefulSet points at a Service that doesn't exist:

```
$ kubectl -n practice-m08 get sts ledger -o jsonpath='{.spec.serviceName}'
ledger-headless

$ kubectl -n practice-m08 get svc
NAME     TYPE        CLUSTER-IP    EXTERNAL-IP   PORT(S)    AGE
ledger   ClusterIP   10.43.135.5   <none>        7000/TCP   5s

$ kubectl -n practice-m08 get pod ledger-0 -o jsonpath='{.spec.hostname} {.spec.subdomain}'
ledger-0 ledger-headless
```

DNS:

```
** server can't find ledger-1.ledger-headless.practice-m08.svc.cluster.local: NXDOMAIN
```

```
Name:	ledger.practice-m08.svc.cluster.local
Address: 10.43.135.5
```

The StatefulSet itself doesn't report a problem:

```
Events:
  Normal  SuccessfulCreate  statefulset-controller  create Pod ledger-0 in StatefulSet ledger successful
  Normal  SuccessfulCreate  statefulset-controller  create Pod ledger-2 in StatefulSet ledger successful
  Normal  SuccessfulCreate  statefulset-controller  create Pod ledger-1 in StatefulSet ledger successful
```

Per-pod DNS works like this. The StatefulSet sets each pod's `hostname` (`ledger-0`) and `subdomain` (its `serviceName`, here `ledger-headless`). CoreDNS publishes `<hostname>.<subdomain>.<ns>.svc.cluster.local` only if a Service named `<subdomain>` exists and selects that pod. Without the Service there are no records. Nothing validates `serviceName`, so a typo or a deleted Service fails silently, and only the application notices.

The remaining `ledger` Service gives clients one load-balanced name. That's right for clients but no use to peers, because a peer needs to reach *a specific member*.
</details>

## Fix it

Recreate the governing Service as a headless one:

```bash
kubectl apply -f practice/medium/m08-statefulset-dns/fixed.yaml
kubectl -n practice-m08 get svc                                    # ledger-headless: CLUSTER-IP None
kubectl -n practice-m08 exec ledger-0 -- nslookup ledger-headless.practice-m08.svc.cluster.local
kubectl -n practice-m08 logs ledger-1 --tail=3                     # within ~30s
```

<details>
<summary>What you should see</summary>

```
NAME              TYPE        CLUSTER-IP    EXTERNAL-IP   PORT(S)    AGE
ledger            ClusterIP   10.43.135.5   <none>        7000/TCP   12s
ledger-headless   ClusterIP   None          <none>        7000/TCP   0s
```

A headless Service name resolves to every pod IP instead of one virtual IP:

```
Name:	ledger-headless.practice-m08.svc.cluster.local
Address: 10.42.0.98
Name:	ledger-headless.practice-m08.svc.cluster.local
Address: 10.42.0.100
Name:	ledger-headless.practice-m08.svc.cluster.local
Address: 10.42.0.99
```

```
peer ledger-0.ledger-headless.practice-m08.svc.cluster.local -> 10.42.0.98 OK
peer ledger-1.ledger-headless.practice-m08.svc.cluster.local -> 10.42.0.100 OK
peer ledger-2.ledger-headless.practice-m08.svc.cluster.local -> 10.42.0.99 OK
```

> If you run `nslookup` for a per-pod name right after creating the Service, you can still get `NXDOMAIN` for a few seconds. That's propagation plus CoreDNS negative caching, so wait and retry before deciding the fix didn't work.

> `apply` may print `Warning: spec.SessionAffinity is ignored for headless services`. You can ignore it.
</details>

## Takeaways

- A StatefulSet's `serviceName` has to name a Service that exists, is headless (`clusterIP: None`), and selects the pods. Nothing checks any of that for you.
- Per-pod DNS is `<pod>.<serviceName>.<ns>.svc.cluster.local`. Clients use a normal Service and peers use the headless one, which is why most charts ship both. They aren't duplicates.
- `spec.serviceName` is immutable, and so is a Service's `clusterIP`. If either one is wrong you have to delete and recreate, so it's worth getting right the first time.
- Use `publishNotReadyAddresses: true` on the peer Service when members must find each other before they're Ready (quorum formation).
- When everything is green but the app is broken, read the app's logs. Kubernetes only knows that the containers are running.

## Clean up

```bash
kubectl delete namespace practice-m08
```
