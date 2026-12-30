# E02: The Command That Isn't There

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** `command` vs image entrypoint, `$PATH`, `RunContainerError` / `StartError`, exit code 128

> **Signature:** `RunContainerError`, then `CrashLoopBackOff` with restarts climbing. `kubectl logs` is **empty**, and so is `--previous`. `describe` shows `Last State: Terminated, Reason: StartError, Exit Code: 128` and `exec: "<cmd>": executable file not found in $PATH`.

## The story

The site registry service (the list of every building, meter and account a customer owns) needed one more flag. A developer rewrote the `command:` line to add it, and in the process changed `./podinfo` to `podinfo`, because "that's how you run a program." The image and the tag are both fine, but the pod has been restarting since lunch and its logs are blank.

## Break it

```bash
kubectl apply -f practice/easy/e02-command-not-found/broken.yaml
kubectl get pods -n practice-e02 -w          # Ctrl-C after you see RunContainerError and CrashLoopBackOff
```

## Investigate

```bash
kubectl logs -n practice-e02 deploy/site-registry               # what did the app say?
kubectl logs -n practice-e02 deploy/site-registry --previous    # and the one before?
kubectl describe pod -n practice-e02 -l app=site-registry       # Last State, Exit Code, Message, Events
```

<details>
<summary>What you should find</summary>

Both `logs` commands print nothing at all. That isn't a logging problem. The process never started, so it never wrote anything.

```
NAME                            READY   STATUS              RESTARTS     AGE
site-registry-986cfcbd8-ckhgj   0/1     RunContainerError   2 (9s ago)   23s
```

`describe`:

```
    State:          Waiting
      Reason:       CrashLoopBackOff
    Last State:     Terminated
      Reason:       StartError
      Message:      failed to create containerd task: failed to create shim task: OCI runtime create failed: runc create failed:
                    unable to start container process: error during container init: exec: "podinfo": executable file not found in $PATH
      Exit Code:    128
      Started:      Wed, 31 Dec 1969 19:00:00 -0500
      Finished:     Fri, 02 Oct 2026 22:09:04 -0400
Events:
  Normal   Pulled   … Container image "ghcr.io/stefanprodan/podinfo:6.7.1" already present on machine
  Normal   Created  … Created container: api
  Warning  Failed   … Error: failed to create containerd task: … exec: "podinfo": executable file not found in $PATH
  Warning  BackOff  … Back-off restarting failed container api in pod site-registry-…
```

A few clues in there:

- **`Started: 1969`** is the Unix epoch, shown in your local time zone. The container was created but never started.
- **Exit code 128** with reason `StartError` means the runtime failed to launch the process. Compare that with exit `1` (your app failed), `137` (killed, see Lab 02 and 04) and `127` (a **shell** couldn't find a command, which you'd get with `sh -c "podinfo"`).
- `Pulled` and `Created` succeeded, so the image is fine.

So where is the binary? The image's working directory is `/home/app` and the binary sits there, but `/home/app` isn't on `$PATH`. When `command:` has no `/` in it, the runtime only searches `$PATH`. You can check this yourself with the fixed pod:

```bash
kubectl exec -n practice-e02 deploy/site-registry -- sh -c 'echo PATH=$PATH; pwd; ls'
```

```
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
/home/app
podinfo
ui
```
</details>

## Fix it

```bash
kubectl apply -f practice/easy/e02-command-not-found/fixed.yaml
kubectl rollout status deploy/site-registry -n practice-e02
kubectl logs -n practice-e02 deploy/site-registry --tail=2
```

```
{"level":"info",…,"msg":"Starting podinfo","version":"6.7.1",…,"port":"9898"}
{"level":"info",…,"msg":"Starting HTTP Server.","addr":":9898"}
```

## Takeaways

- `command:` replaces the image's `ENTRYPOINT`, and `args:` replaces `CMD`. If you only need to add flags, use `args:` and leave the entrypoint alone.
- Empty logs plus `StartError` means the process never ran. Look at the events and `Last State: Message` instead of the logs.
- A bare name like `podinfo` only works if it's on the image's `$PATH`. Use a path (`./podinfo` or `/home/app/podinfo`) when it isn't.
- Exit codes: `128` = couldn't start, `127` = shell couldn't find the command, `126` = not executable, `137` = SIGKILL, `1` = the app exited with an error.

## Clean up

```bash
kubectl delete namespace practice-e02
```
