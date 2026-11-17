# M 14: The Config File Ate the Binary

**Difficulty:** Medium · **Time:** ~20-25 min · **Concepts:** volume mounts shadow image directories, ConfigMap volumes, `StartError`, `RunContainerError`, `kubectl debug --copy-to`, subPath

> **Signature:** `RunContainerError` / `CrashLoopBackOff` with `Last State: Terminated, Reason: StartError, Exit Code: 128` and `exec: "./podinfo": stat ./podinfo: no such file or directory`, for an image tag that worked yesterday and still works everywhere else. `kubectl logs` is empty (the process never started) and you can't `exec` in.

## The story

The meter-portal team wants podinfo to show a banner during the October read window. podinfo reads `config.yaml` from its `--config-path`, so they put the file in a ConfigMap and mounted it "next to the binary" at `/home/app`, the image's working directory. Same image, same command, one extra volume.

The pod never starts. The error says the binary doesn't exist. Someone re-pushes the image. Someone else pins it by digest. Neither helps.

## Break it

```bash
kubectl apply -f practice/medium/m14-configmap-shadows-app/broken.yaml
kubectl -n practice-m14 get pods -w               # RunContainerError / CrashLoopBackOff, Ctrl-C
```

## Investigate

```bash
kubectl -n practice-m14 describe pod -l app=meter-portal           # State, Last State, Events
kubectl -n practice-m14 logs deploy/meter-portal                   # anything?
kubectl -n practice-m14 get deploy meter-portal -o jsonpath='{.spec.template.spec.containers[0].volumeMounts}'
```

You can't exec into a container that never started. Look at the image **without** the mount, and at the pod **with** it, using throwaway pods:

```bash
kubectl -n practice-m14 run peek-image --image=ghcr.io/stefanprodan/podinfo:6.7.1 --restart=Never --command -- ls -la /home/app
kubectl -n practice-m14 get pod -l app=meter-portal                # copy the pod name
kubectl -n practice-m14 debug <pod-name> --copy-to=peek-mounted --container=podinfo -- ls -la /home/app
kubectl -n practice-m14 logs peek-image
kubectl -n practice-m14 logs peek-mounted
kubectl -n practice-m14 delete pod peek-image peek-mounted
```

<details>
<summary>What you should find</summary>

```
NAME                            READY   STATUS              RESTARTS     AGE
meter-portal-7d6765ff7b-q5sn8   0/1     RunContainerError   2 (1s ago)   15s
```

```
    State:          Waiting
      Reason:       RunContainerError
    Last State:     Terminated
      Reason:       StartError
      Message:      failed to create containerd task: failed to create shim task: OCI runtime create failed: runc create failed: unable to start container process: error during container init: exec: "./podinfo": stat ./podinfo: no such file or directory
      Exit Code:    128
      Started:      Wed, 31 Dec 1969 19:00:00 -0500
```

`StartError` + exit code 128 + a `Started` time of 1970 (zero) = the runtime couldn't even launch the process. It's the same family as E02 (`command not found`), but the command is spelled correctly and the image is fine.

The image, without the mount:

```
-rwxr-xr-x    1 app      app       27132056 Oct  8  2024 podinfo
drwxr-sr-x    1 app      app           4096 Oct  8  2024 ui
```

The same path in a copy of the broken pod, with the mount:

```
drwxrwxrwx    3 root     root          4096 Oct  3 03:00 .
drwxr-xr-x    2 root     root          4096 Oct  3 03:00 ..2026_10_03_03_00_13.1928400479
lrwxrwxrwx    1 root     root            32 Oct  3 03:00 ..data -> ..2026_10_03_03_00_13.1928400479
lrwxrwxrwx    1 root     root            18 Oct  3 03:00 config.yaml -> ..data/config.yaml
```

**A volume mount replaces the whole directory**, it doesn't merge into it. The image's `/home/app` (binary and `ui/`) is still in the image layer, but it's hidden under the ConfigMap volume. The container's command `./podinfo` runs in WORKDIR `/home/app`, which now holds only `config.yaml` and the ConfigMap's `..data` symlink machinery.
</details>

## Fix it

Give the ConfigMap its own, empty directory and tell the app where it is:

```yaml
command: ["./podinfo", "--port=9898", "--config-path=/config"]
volumeMounts:
  - name: config
    mountPath: /config
```

```bash
kubectl apply -f practice/medium/m14-configmap-shadows-app/fixed.yaml
kubectl -n practice-m14 rollout status deploy/meter-portal
kubectl -n practice-m14 exec deploy/meter-portal -- ls /home/app /config
kubectl -n practice-m14 exec deploy/meter-portal -- wget -qO- localhost:9898/
```

<details>
<summary>What you should see</summary>

```
/config:
config.yaml

/home/app:
podinfo
ui
```

```
  "color": "#2e7d32",
  "message": "Meter portal: October reads are open",
```

Binary back, config read. Because it's a normal (non-subPath) ConfigMap mount, edits to the ConfigMap also reach the file after the kubelet sync (podinfo logs `fscache start watcher for /config` and picks changes up).
</details>

### What about subPath?

`subPath` mounts a **single file** into an existing directory without hiding the rest:

```yaml
volumeMounts:
  - name: config
    mountPath: /home/app/config.yaml
    subPath: config.yaml
```

Two warnings. First, from Lab 03: **subPath mounts never receive ConfigMap updates.** The file is frozen at pod start. Second, it didn't work for this app. When we tried it with `--config-path=/home/app`, the binary was back, but the pod was `OOMKilled` right after `fscache start watcher for /home/app`: podinfo loads every file in its config path into memory, and that now included its own 27MB binary, under a 64Mi limit. A dedicated directory for config avoids both problems.

## Takeaways

- **A volume mount hides whatever the image had at that path.** It never merges. Mount config at a dedicated path (`/config`, `/etc/<app>`), never at the app's working directory, `/app`, `/usr/bin`, or a home directory with dotfiles.
- `StartError`, exit code 128, empty logs = the runtime couldn't start the process. Check the command, the image's contents, **and** the volume mounts.
- You can't exec into a container that never starts. `kubectl run --command -- ls …` shows the image alone; `kubectl debug <pod> --copy-to=… -- ls …` shows the pod's real mounts with a different command.
- `subPath` avoids the shadowing but freezes the file (no ConfigMap updates). Prefer a dedicated directory.

## Seen in the wild

This one usually arrives in a small PR: "add config file", with the mountPath set to wherever the app looks for config by default, which is often the working directory (`/app`, `/usr/src/app`, `/home/node/app`). It also happens when someone mounts a Secret at `/root` or `/home/<user>` to provide one dotfile and wipes out the rest of the home directory, or mounts a CA bundle over all of `/etc/ssl/certs`. The image looks broken, so the first hour often goes to rebuilding and re-pushing it.

## Clean up

```bash
kubectl delete namespace practice-m14
```
