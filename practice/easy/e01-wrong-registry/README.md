# E01: Right Tag, Wrong Repository

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** image references, `ErrImagePull` / `ImagePullBackOff`, reading pull errors

> **Signature:** `ErrImagePull` then `ImagePullBackOff`, `READY 0/1`, no restarts. The `Failed to pull image` event ends with **why**: `403 Forbidden` / `pull access denied` (wrong or private repo), `no such host` (registry name doesn't resolve), or `not found` (repo exists, tag doesn't).

## The story

Three billing services are moving to the new cluster: `meter-ingest`, `invoice-render` and `tariff-sync`. Each manifest was copied from a different team's repo, and someone "tidied up" the image lines on the way. All three have the right tag, but none of them start.

Someone has already typed "It's probably a registry outage" into Slack, and nobody has read the event yet.

## Break it

```bash
kubectl apply -f practice/easy/e01-wrong-registry/broken.yaml
kubectl get pods -n practice-e01 -w          # Ctrl-C once all three say ImagePullBackOff
```

## Investigate

```bash
kubectl get pods -n practice-e01
kubectl describe pod -n practice-e01 -l app=meter-ingest       # read the Image: line, then Events
kubectl get events -n practice-e01 --field-selector reason=Failed
kubectl get deploy -n practice-e01 -o wide                     # IMAGES column, all three side by side
```

For each of the three pods, work out whether the problem is the registry host, the repository path, or your credentials.

<details>
<summary>What you should find</summary>

```
NAME                              READY   STATUS             RESTARTS   AGE
invoice-render-85bd5c845f-q6rqt   0/1     ImagePullBackOff   0          24s
meter-ingest-5b86ff45d7-v8vwb     0/1     ImagePullBackOff   0          24s
tariff-sync-6bb6776dc6-pc5sl      0/1     ImagePullBackOff   0          24s
```

`RESTARTS 0` is there because the container never existed. There's nothing to restart and nothing for `logs` to show, so the answer has to come from the events.

**meter-ingest**: `ghcr.io/podinfo/podinfo:6.7.1` (wrong org)

```
Failed to pull image "ghcr.io/podinfo/podinfo:6.7.1": … failed to authorize: failed to fetch anonymous token:
  unexpected status from GET request to https://ghcr.io/token?scope=repository%3Apodinfo%2Fpodinfo%3Apull…: 403 Forbidden
```

**invoice-render**: `docker.io/library/podinfo:6.7.1` (copy-pasted without the registry, so it defaulted to Docker Hub's `library/`)

```
Failed to pull image "docker.io/library/podinfo:6.7.1": … pull access denied, repository does not exist or may require
  authorization: server message: insufficient_scope: authorization failed
```

**tariff-sync**: `registry.billing.internal/podinfo/podinfo:6.7.1` (a private registry this cluster can't see)

```
Failed to pull image "registry.billing.internal/podinfo/podinfo:6.7.1": … failed to do request:
  Head "https://registry.billing.internal/v2/podinfo/podinfo/manifests/6.7.1": dial tcp: lookup registry.billing.internal: no such host
```

The surprising part is that **a repository that doesn't exist usually looks like an auth error, not "not found".** Public registries won't tell anonymous users whether a private repo exists, so a typo in the org or repo name comes back as `403`, `denied`, or `may require authorization`. Check the spelling before you start debugging pull secrets.

Compare that with a bad **tag** on a repo that does exist (you'll see this one elsewhere in the workshop):

```
Failed to pull image "ghcr.io/stefanprodan/podinfo:6.7.1-nope": rpc error: code = NotFound … ghcr.io/stefanprodan/podinfo:6.7.1-nope: not found
```

| Error ends with | Usually means |
|---|---|
| `not found` | Registry and repo are fine, the **tag** (or digest) doesn't exist |
| `403 Forbidden`, `denied`, `unauthorized`, `may require authorization` | Wrong repo/org path, **or** a private repo and you have no `imagePullSecrets` |
| `no such host` | Registry hostname is wrong, or the node's DNS can't resolve it |
| `i/o timeout`, `connection refused` | Registry is reachable by name but not over the network (firewall, proxy, registry down) |
| `x509: certificate signed by unknown authority` | Private registry with a cert the node doesn't trust |
</details>

## Fix it

```bash
kubectl apply -f practice/easy/e01-wrong-registry/fixed.yaml
kubectl rollout status deploy -n practice-e01
kubectl get pods -n practice-e01
```

All three now use `ghcr.io/stefanprodan/podinfo:6.7.1` and go `1/1 Running`.

## Takeaways

- An image reference is `registry/namespace/repository:tag`. If you leave out the registry you get `docker.io`, and if you leave out the namespace on Docker Hub you get `library/`.
- `ImagePullBackOff` is only a waiting state. The reason is in the `Failed to pull image` event, always at the end of a long line.
- `not found` points to the tag. `denied` / `403` points to the path or your credentials, so rule out typos before you touch `imagePullSecrets`.
- `no such host` during a pull is a DNS problem on the **node**, not inside the pod.
- Since no container ever ran, `kubectl logs` has nothing to show. Use `describe` and events.

## Clean up

```bash
kubectl delete namespace practice-e01
```
