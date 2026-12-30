# E18: The Migration That Finished but Never Left

**Difficulty:** Easy · **Time:** ~10-15 min · **Concepts:** init containers run to completion, `Init:0/1`, `PodInitializing`, `kubectl logs -c`, native sidecars (`restartPolicy: Always`)

> **Signature:** `Init:0/1` forever, 0 restarts, no warnings in Events. `kubectl logs` says `container "api" … is waiting to start: PodInitializing`. `kubectl logs -c migrate` shows the migration **succeeded**: `schema is up to date`, then `serving migration status on :8081`. `describe`: init container `State: Running`, `Initialized False`.

## The story

The usage API kept starting before its database schema was migrated, so a developer moved the migration tool into an init container, which is the textbook fix. They copied the command from the docker-compose file, where the migrator ran as its own service with `--serve` so the team could check migration status in a browser. The deploy has been "in progress" for 20 minutes, and the migration logs look perfect.

## Break it

```bash
kubectl apply -f practice/easy/e18-init-never-exits/broken.yaml
kubectl get pods -n practice-e18 -w           # Ctrl-C after ~30s. Does anything change?
```

## Investigate

```bash
kubectl logs -n practice-e18 deploy/usage-api                       # the main container
kubectl logs -n practice-e18 deploy/usage-api -c migrate            # the init container
kubectl describe pod -n practice-e18 -l app=usage-api               # Init Containers: State; Conditions
```

<details>
<summary>What you should find</summary>

```
NAME                         READY   STATUS     RESTARTS   AGE
usage-api-5f78c795c7-grnck   0/1     Init:0/1   0          30s
```

`Init:0/1` means zero of one init containers have **completed**. It stays that way no matter how long you watch.

```
Defaulted container "api" out of: api, migrate (init)
Error from server (BadRequest): container "api" in pod "usage-api-5f78c795c7-grnck" is waiting to start: PodInitializing
```

The first line tells you there's another container, `migrate (init)`. Ask for it by name:

```
migrate: applying 0041_add_interval_reads ... done
migrate: applying 0042_add_tariff_region ... done
migrate: applying 0043_index_meter_id ... done
migrate: schema is up to date (3 applied)
migrate: serving migration status on :8081
```

The migration worked, but the process kept running afterwards.

```
Init Containers:
  migrate:
    Command:
      python
      -u
      /migrator/migrate.py
      --serve
    State:          Running
      Started:      Fri, 02 Oct 2026 23:02:19 -0400
    Ready:          False
    Restart Count:  0
Containers:
  api:
    State:          Waiting
      Reason:       PodInitializing
Conditions:
  Type                        Status
  Initialized                 False
Events:
  Normal  Started    33s   kubelet  spec.initContainers{migrate}: Started container migrate
```

**An init container has to finish.** The kubelet runs init containers one at a time and starts the next one (or the app containers) only after the current one **exits 0**. A process that serves forever never finishes, so the pod stays initializing forever. Nothing has failed, so there are no warnings, no restarts and no crash loop, and the Deployment just never becomes available. (After `progressDeadlineSeconds`, 10 minutes by default, the Deployment's `Progressing` condition flips to `False` with `ProgressDeadlineExceeded`. That's the only alarm you'll get.)

This is different from [practice p05](../../../practice/quick/ANSWERS.md). There, the init container is **waiting** for something that doesn't exist, and its logs say so over and over. Here it **succeeded** at its job and then didn't exit. The logs look healthy, and the clue is that the init container is still `State: Running` long after its last useful log line.
</details>

## Fix it

Make the init container do its job and exit:

```bash
kubectl apply -f practice/easy/e18-init-never-exits/fixed.yaml
kubectl rollout status deploy/usage-api -n practice-e18
kubectl get pods -n practice-e18
kubectl describe pod -n practice-e18 -l app=usage-api               # migrate: Terminated / Completed / 0
```

```
deployment "usage-api" successfully rolled out
NAME                         READY   STATUS    RESTARTS   AGE
usage-api-7c4c8f6bdd-pgt6w   1/1     Running   0          5s
```

```
    State:          Terminated
      Reason:       Completed
      Exit Code:    0
```

### "But we want the status page"

Since Kubernetes 1.29 (stable in 1.33) you can turn an init container into a **native sidecar** with `restartPolicy: Always`. We tested adding that line to the broken manifest, and the pod went `2/2 Running` within seconds. The reason it's so fast is a problem, though. A sidecar counts as "started" as soon as it's running (or once its startupProbe passes, if it has one), so the app starts **without waiting for the migrations to finish**. That brings back the exact bug the init container was meant to fix. Keep migrations in a plain init container (or a Job), and put a long-running status page somewhere else.

## Seen in the wild

This usually happens when a command is copied from docker-compose or a VM's systemd unit, where the tool ran as a long-lived service (`--serve`, `--watch`, `--daemon`, a `tail -f` to "keep the container alive"). Some migration and config-render tools stay in the foreground by default and need a flag like `--once` or `--exit-after`. It also shows up when someone wraps a one-shot script in `while true; do …; sleep 60; done` "so it retries," and that loop never ends even after it succeeds.

## Takeaways

- Init containers must **exit 0**. The next init container or the app only starts after that.
- `Init:0/1` with the init container in `State: Running` and 0 restarts means it's still running. Read its logs (`-c <name>`) to find out whether it's stuck or was never designed to exit.
- `kubectl logs` defaults to the main container and tells you which others exist (`Defaulted container … out of: …`).
- `restartPolicy: Always` on an init container makes it a sidecar that **doesn't block** the app. That's what you want for proxies and log shippers, but not for migrations.
- A stuck init container gives no warnings. The only alarm is the Deployment's `ProgressDeadlineExceeded`.

## Clean up

```bash
kubectl delete namespace practice-e18
```
