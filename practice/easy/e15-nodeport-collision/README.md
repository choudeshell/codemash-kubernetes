# E15: The NodePort Somebody Already Has

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** NodePort allocation, cluster-wide port reservations, the NodePort range, what `--dry-run=server` can't check

> **Signature:** `apply` creates everything except one Service: `The Service "portal-v2" is invalid: spec.ports[0].nodePort: Invalid value: 31847: provided port is already allocated`. The v2 pods are `Running` with no way in. Second attempt: `Invalid value: 8443: provided port is not in the valid range. The range of valid ports is 30000-32767`, and `--dry-run=server` **doesn't** catch that one.

## The story

The customer portal (where facility managers see their utility bills and usage) is moving to v2. The on-prem load balancer sends traffic to every node on port 31847, which v1's NodePort Service uses. The developer copies `portal-v1`'s Deployment and Service, renames them `portal-v2`, and runs the deploy. The pipeline fails on the last object, so the v2 pods are up but nothing can reach them.

## Break it

```bash
kubectl apply -f practice/easy/e15-nodeport-collision/broken.yaml
kubectl get deploy,pods,svc -n practice-e15
```

## Investigate

```bash
kubectl get svc -A --field-selector spec.type=NodePort        # every NodePort in the whole cluster
kubectl get svc portal-v1 -n practice-e15 -o yaml                # who owns 31847?
```

For stage 2, the developer tries "the port the old VM used":

```bash
kubectl apply -f practice/easy/e15-nodeport-collision/out-of-range.yaml --dry-run=server
kubectl apply -f practice/easy/e15-nodeport-collision/out-of-range.yaml
```

<details>
<summary>What you should find</summary>

```
namespace/practice-e15 created
deployment.apps/portal-v1 created
service/portal-v1 created
deployment.apps/portal-v2 created
The Service "portal-v2" is invalid: spec.ports[0].nodePort: Invalid value: 31847: provided port is already allocated
```

```
NAME                        READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/portal-v1   1/1     1            1           5s
deployment.apps/portal-v2   1/1     1            1           5s

NAME        TYPE       CLUSTER-IP    EXTERNAL-IP   PORT(S)        AGE
portal-v1   NodePort   10.43.18.24   <none>        80:31847/TCP   5s
```

Four of the five objects were created. A `1/1` Deployment with no Service in front of it looks fine in `get deploy`, but nothing can reach it.

`80:31847/TCP` means Service port 80, NodePort 31847. **A NodePort is reserved on every node in the cluster, for every namespace**, so only one Service can have it. Listing with `--field-selector spec.type=NodePort` across `-A` is how you find the owner. In a shared cluster it may be another team's Service in another namespace.

Stage 2:

```
service/portal-v2 created (server dry run)
```

```
The Service "portal-v2" is invalid: spec.ports[0].nodePort: Invalid value: 8443: provided port is not in the valid range. The range of valid ports is 30000-32767
```

**The server dry run said `created`, and the real apply failed.** NodePort range checks and allocation happen in the step that actually reserves the port, and a dry run skips that. (The "already allocated" check in stage 1 *is* caught by `--dry-run=server`, because the port is already taken by a stored object.) So `--dry-run=server` is useful, but it doesn't catch everything. Anything that allocates something (NodePorts, ClusterIPs) can still fail for real.

NodePorts must come from the API server's `--service-node-port-range`, which defaults to `30000-32767`. You can't put a Service on 443 or 8443 on the nodes this way. Use a LoadBalancer Service or an Ingress for that.
</details>

## Fix it

Remove the hardcoded `nodePort` and let the API server choose a free one:

```bash
kubectl apply -f practice/easy/e15-nodeport-collision/fixed.yaml
kubectl get svc -n practice-e15
```

```
NAME        TYPE       CLUSTER-IP    EXTERNAL-IP   PORT(S)        AGE
portal-v1   NodePort   10.43.18.24   <none>        80:31847/TCP   16s
portal-v2   NodePort   10.43.161.4   <none>        80:32027/TCP   0s
```

Your v2 port will be a different random number. Check that both work through a node's IP (`kubectl get nodes -o wide`, use the `INTERNAL-IP` of `k3d-hardparts-agent-0`; put in your own IP and v2 port):

```bash
kubectl run client -n practice-e15 --rm -i --restart=Never --image=busybox:1.36 -- wget -qO- -T 3 http://172.20.0.4:31847/
kubectl run client -n practice-e15 --rm -i --restart=Never --image=busybox:1.36 -- wget -qO- -T 3 http://172.20.0.4:32027/
```

```
  "message": "customer portal v1",
…
  "message": "customer portal v2",
```

When it's time to cut over, you point the load balancer at the new port. If you really do need a fixed NodePort, pick it from a documented team allocation list instead of copying another Service.

## Seen in the wild

Hardcoded NodePorts are usually copied, either from another Service in the same repo or from a Helm chart's default `values.yaml`, so two installs of the same chart, or a blue/green copy, collide. On shared clusters the port is often held by another team's Service in a namespace you can't see. The out-of-range error typically comes from someone trying to put the old VM's port (80, 443, 8443) on the nodes directly.

## Takeaways

- `provided port is already allocated` means some Service, in **any** namespace, already has that NodePort. Find it with `kubectl get svc -A --field-selector spec.type=NodePort`.
- NodePorts must be in the cluster's range (default `30000-32767`).
- Leave `nodePort` out unless something outside the cluster really depends on a fixed number. If it does, keep track of who owns which port.
- `kubectl apply` of a multi-object file can partly succeed, so read every line of the output and not just the last one.
- `--dry-run=server` doesn't run allocation, so a port-range mistake passes the dry run and fails for real.

## Clean up

```bash
kubectl delete namespace practice-e15
```

Deleting the namespace deletes both Services and releases their NodePorts.
