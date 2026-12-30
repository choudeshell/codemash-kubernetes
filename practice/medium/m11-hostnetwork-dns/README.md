# M 11: On the Node's Network, Off the Cluster's DNS

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** hostNetwork, dnsPolicy, ClusterFirstWithHostNet, /etc/resolv.conf, hostPort conflicts

> **Signature:** A `Running`, 0-restart pod with `hostNetwork: true` logs `[Errno -3] Try again` / `bad address` / `Name or service not known` for `*.svc.cluster.local` names. A normal pod in the same namespace resolves the same name fine, and the hostNetwork pod can reach the Service **by ClusterIP**. Its `/etc/resolv.conf` has no `search … svc.cluster.local` line and a nameserver that isn't `10.43.0.10`.

## The story

The observability team ships a meter-metrics agent that scrapes exporters bound to the node's localhost and must be reachable on the node IP. The quickest way to get there is `hostNetwork: true`, and that part works. The agent also pushes node readings to the `usage-api` Service, and every push fails with a DNS error.

The usage-api team checks from a debug pod, where the name resolves and the Service answers. "Works from my pod," they say, and it does, because their pod isn't on the host network.

## Break it

```bash
kubectl apply -f practice/medium/m11-hostnetwork-dns/broken.yaml
kubectl -n practice-m11 get pods -o wide            # look at the agent's IP
kubectl -n practice-m11 logs deploy/meter-metrics-agent -f      # Ctrl-C after a few lines
```

## Investigate

```bash
kubectl -n practice-m11 exec toolbox -- nslookup usage-api.practice-m11.svc.cluster.local
kubectl -n practice-m11 exec deploy/meter-metrics-agent -- wget -qO- -T 3 http://usage-api.practice-m11.svc.cluster.local/
kubectl -n practice-m11 get svc usage-api                    # note the CLUSTER-IP
kubectl -n practice-m11 exec deploy/meter-metrics-agent -- wget -qO- -T 3 http://<CLUSTER-IP>/
kubectl -n practice-m11 exec toolbox -- cat /etc/resolv.conf
kubectl -n practice-m11 exec deploy/meter-metrics-agent -- cat /etc/resolv.conf
kubectl -n practice-m11 get pod -l app=meter-metrics-agent -o jsonpath='{.items[0].spec.hostNetwork} {.items[0].spec.dnsPolicy}'
```

<details>
<summary>What you should find</summary>

The agent has the node's IP, not a 10.42.x.x pod IP:

```
NAME                                   READY   STATUS    RESTARTS   AGE   IP            NODE
meter-metrics-agent-595fbff599-z54fs   1/1     Running   0          13s   172.20.0.4    k3d-hardparts-agent-0
toolbox                                1/1     Running   0          13s   10.42.0.101   k3d-hardparts-agent-0
usage-api-5bdf855bdb-hf6rw             1/1     Running   0          13s   10.42.0.100   k3d-hardparts-agent-0
```

```
meter-metrics-agent on k3d-hardparts-agent-0 listening on :39117
ERROR pushing readings to usage-api.practice-m11.svc.cluster.local: <urlopen error [Errno -3] Try again>
```

The normal pod resolves the name and the agent can't. But the agent can reach the Service by IP, so networking is fine and only DNS is broken:

```
Name:	usage-api.practice-m11.svc.cluster.local
Address: 10.43.228.123

wget: bad address 'usage-api.practice-m11.svc.cluster.local'

{
  "hostname": "usage-api-5bdf855bdb-58pqj",
  "version": "6.7.1",
```

The difference is in the two resolv.conf files. Here's the normal pod:

```
search practice-m11.svc.cluster.local svc.cluster.local cluster.local
nameserver 10.43.0.10
options ndots:5
```

And the hostNetwork agent:

```
nameserver 192.168.65.254
options ndots:0
```

```
true ClusterFirst
```

The spec says `dnsPolicy: ClusterFirst` (the default), which looks like it should mean cluster DNS. The docs spell out an exception, though: a hostNetwork pod with `ClusterFirst` falls back to the `Default` policy, which means "use the node's resolver". On this k3d node that's Docker's DNS proxy (`192.168.65.254`), which knows nothing about `svc.cluster.local`. On a cloud VM it would be the VPC resolver, with the same result. Public names (`ghcr.io`) still resolve, which is why the agent's other features look healthy.

`Errno -3 Try again` is musl's (Alpine's) way of saying the lookup failed. glibc images say `Temporary failure in name resolution` or `Name or service not known`.
</details>

## Fix it

```bash
kubectl apply -f practice/medium/m11-hostnetwork-dns/fixed.yaml
kubectl -n practice-m11 rollout status deploy/meter-metrics-agent
kubectl -n practice-m11 logs deploy/meter-metrics-agent --tail=3
kubectl -n practice-m11 exec deploy/meter-metrics-agent -- cat /etc/resolv.conf
kubectl -n practice-m11 exec toolbox -- wget -qO- -T 3 http://<NODE-IP>:39117/      # still on the node network
```

<details>
<summary>What you should see</summary>

```
pushed node readings to usage-api.practice-m11.svc.cluster.local: HTTP 200
pushed node readings to usage-api.practice-m11.svc.cluster.local: HTTP 200

search practice-m11.svc.cluster.local svc.cluster.local cluster.local
nameserver 10.43.0.10
options ndots:5

agent_up 1
```

The fix is one line, `dnsPolicy: ClusterFirstWithHostNet`. The pod keeps the node's network (same 172.20.0.4 IP, port 39117 answers on the node) but gets the cluster resolver.

You may have noticed `strategy: Recreate` in both files. It's there because the first version of this exercise used the default RollingUpdate, and applying the fix hung at `1 old replicas are pending termination`. The surge pod sat `Pending` with `1 node(s) didn't have free ports for the requested pod ports`. With hostNetwork, the containerPort is a port on the node, so two copies can't share one node, and this cluster has only one schedulable worker. DaemonSets (the usual home for agents like this) roll one node at a time, so they don't hit this.
</details>

## Takeaways

- A pod with `hostNetwork: true` and the default `dnsPolicy` gets node DNS, not cluster DNS, because `ClusterFirst` is silently downgraded. If the pod talks to Services by name, always pair hostNetwork with `dnsPolicy: ClusterFirstWithHostNet`.
- Debug DNS by comparing `/etc/resolv.conf` between the failing pod and a working one. A missing `search …svc.cluster.local` line is a giveaway.
- If something is reachable by IP but not by name, it's DNS. Test with the ClusterIP before you open a network ticket.
- hostNetwork ports are node ports. You get one pod per node per port, rolling updates can deadlock, and you can clash with anything else on the host. Use a DaemonSet or `Recreate`.

## Seen in the wild

This shows up with node-level agents (log shippers, metrics exporters, CNI/storage helpers, ingress controllers run in host mode) that are moved to `hostNetwork` for performance or to reach node-local ports. The agent works for everything external, so the bug only appears when someone adds a call to an in-cluster Service. Many Helm charts for ingress controllers and monitoring agents ship `dnsPolicy: ClusterFirstWithHostNet` next to `hostNetwork: true` for exactly this reason, and hand-written manifests often forget it.

## Clean up

```bash
kubectl delete namespace practice-m11
```
