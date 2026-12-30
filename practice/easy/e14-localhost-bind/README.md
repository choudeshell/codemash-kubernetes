# E14: Works in the Container, Refused from Outside

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** listen address (`127.0.0.1` vs `0.0.0.0`), pod networking, probes, `kubectl exec` vs testing through a Service

> **Signature:** `0/1 Running` with `RESTARTS` climbing (later `CrashLoopBackOff`). Events: `Readiness probe failed: Get "http://10.42.x.y:8080/healthz": dial tcp 10.42.x.y:8080: connect: connection refused` and `Liveness probe failed … connection refused`. Logs say `listening on http://127.0.0.1:8080`. `kubectl exec … -- wget -qO- http://127.0.0.1:8080/` **works**. The Service refuses.

## The story

The meter-reads API returns monthly kWh per meter for the billing UI. The developer ran it on their laptop, curled `localhost:8080`, and it worked, so they containerized it and deployed it straight to the cluster. Now the pod restarts every 20 seconds. When the developer execs into the pod and hits the API, they get JSON back. "The app is fine, Kubernetes is broken."

## Break it

```bash
kubectl apply -f practice/easy/e14-localhost-bind/broken.yaml
kubectl get pods -n practice-e14 -w            # watch RESTARTS climb, Ctrl-C after ~2
```

## Investigate

```bash
kubectl describe pod -n practice-e14 -l app=meter-reads                            # Events: which address do the probes use?
kubectl logs -n practice-e14 deploy/meter-reads                                    # which address does the app use?
kubectl exec -n practice-e14 deploy/meter-reads -- wget -qO- http://127.0.0.1:8080/   # from inside the pod
kubectl exec -n practice-e14 deploy/meter-reads -- netstat -tln                    # what is listening, on which address?
kubectl run client -n practice-e14 --rm -i --restart=Never --image=busybox:1.36 -- wget -qO- -T 3 http://meter-reads:8080/
```

(If you get `container not found`, run the `exec` commands right after a restart. The pod is being killed regularly.)

<details>
<summary>What you should find</summary>

```
NAME                           READY   STATUS    RESTARTS     AGE
meter-reads-58bc8bf7db-djn5m   0/1     Running   2 (3s ago)   40s
```

```
    Last State:     Terminated
      Reason:       Error
      Exit Code:    137
    Ready:          False
Events:
  Warning  Unhealthy  9s (x6 over 39s)   kubelet  spec.containers{api}: Liveness probe failed: Get "http://10.42.0.102:8080/healthz": dial tcp 10.42.0.102:8080: connect: connection refused
  Normal   Killing    9s (x2 over 29s)   kubelet  spec.containers{api}: Container api failed liveness probe, will be restarted
  Warning  Unhealthy  0s (x14 over 43s)  kubelet  spec.containers{api}: Readiness probe failed: Get "http://10.42.0.102:8080/healthz": dial tcp 10.42.0.102:8080: connect: connection refused
```

The logs:

```
meter-reads API listening on http://127.0.0.1:8080
```

Compare the two addresses. The probe dials `10.42.0.102` (the pod IP), and the app listens on `127.0.0.1`. `connection refused` means nothing is listening on that address and port, even though the process is running.

From inside the pod it works, because you're on the same loopback:

```
{"meter": "MTR-0042", "kwh": 1312.5, "period": "2026-09"}
```

`netstat` confirms it:

```
Proto Recv-Q Send-Q Local Address           Foreign Address         State
tcp        0      0 127.0.0.1:8080          0.0.0.0:*               LISTEN
```

`Local Address 127.0.0.1:8080` means the app only accepts connections from inside this network namespace. Each pod has its **own** loopback interface. The kubelet, other pods and the Service all arrive on the pod's `eth0` (`10.42.0.102`), and nothing listens there.

Through the Service:

```
wget: can't connect to remote host (10.43.208.148): Connection refused
```

The pod never becomes Ready, so the EndpointSlice marks it `{"ready":false,"serving":false,…}` and `kubectl get endpoints` shows an empty `ENDPOINTS` column. A Service with no ready endpoints refuses connections.

That makes the "it works when I exec in" test misleading, because testing from inside the pod skips the network path that real traffic uses. Go through the Service, from another pod, to test it the way real traffic arrives.

> One more gotcha: `wget http://localhost:8080/` inside this pod also fails with `Connection refused`. In `/etc/hosts`, `localhost` maps to both `127.0.0.1` and `::1`, and busybox `wget` tries IPv6 `::1` first. The app only listens on IPv4. When you're checking a listen address, use the literal IP.
</details>

## Fix it

Listen on `0.0.0.0` (every interface, including the pod IP):

```bash
kubectl apply -f practice/easy/e14-localhost-bind/fixed.yaml
kubectl rollout status deploy/meter-reads -n practice-e14
kubectl exec -n practice-e14 deploy/meter-reads -- netstat -tln
kubectl run client -n practice-e14 --rm -i --restart=Never --image=busybox:1.36 -- wget -qO- -T 3 http://meter-reads:8080/
```

```
NAME                          READY   STATUS    RESTARTS   AGE
meter-reads-86c9cb84c-sb64q   1/1     Running   0          4s
```

```
tcp        0      0 0.0.0.0:8080            0.0.0.0:*               LISTEN
```

```
{"meter": "MTR-0042", "kwh": 1312.5, "period": "2026-09"}
```

## Seen in the wild

Many dev servers default to localhost for safety: Flask's `app.run()`, `python -m http.server --bind 127.0.0.1`, Node's `server.listen(port, 'localhost')`, ASP.NET Core's `launchSettings.json` with `http://localhost:5000`, and plenty of framework "dev mode" configs. The code is copied into a Dockerfile unchanged, and it gets missed because the developer tests with `docker exec` or `kubectl exec`, which runs inside the same network namespace. It also shows up when an env var like `HOST=localhost` is copied from a `.env` file meant for laptops.

## Takeaways

- In a container, listen on `0.0.0.0` (or `::` for IPv4 and IPv6). `127.0.0.1` is reachable only from inside the pod.
- `connection refused` means nothing is listening on that address and port. Compare the IP in the probe error with the address in the app's startup log.
- `kubectl exec … wget 127.0.0.1` proves the process works, but not that the pod is reachable. Test through the Service from another pod.
- `netstat -tln` (or `ss -tln`) inside the container shows the listen address directly.
- If liveness and readiness both fail with `connection refused` from the very first probe, check the listen address and port before you suspect a slow start (Lab 02).

## Clean up

```bash
kubectl delete namespace practice-e14
```
