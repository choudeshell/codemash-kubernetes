#!/usr/bin/env bash
# The First Five Minutes: a repeatable triage pass for a misbehaving cluster.
# Read-only. Safe to run against any cluster you have access to.
#   ./scripts/first-five.sh              # all namespaces
#   ./scripts/first-five.sh -n workshop  # one namespace
set -uo pipefail

NS_FLAG="-A"
[ "${1:-}" = "-n" ] && [ -n "${2:-}" ] && NS_FLAG="-n $2"

h() { printf '\n\033[1;31m== %s ==\033[0m\n' "$1"; }

h "1. Are the nodes healthy?  (NotReady, pressure, cordoned)"
kubectl get nodes -o wide
kubectl top nodes 2>/dev/null || echo "(metrics-server not available)"

h "2. What is unhappy?  (not Running/Completed, not fully Ready, or restarting)"
UNHAPPY=$(kubectl get pods $NS_FLAG --no-headers \
  -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,READY:.status.containerStatuses[*].ready,PHASE:.status.phase,RESTARTS:.status.containerStatuses[*].restartCount 2>/dev/null \
  | awk '$3 ~ /false|<none>/ || ($4 != "Running" && $4 != "Succeeded") || $5 ~ /[1-9]/')
kubectl get pods $NS_FLAG -o wide | awk 'NR==1 || /0\/|Pending|Error|CrashLoop|OOM|Init|ContainerCreating|ConfigError|BackOff|Terminating/ || $0 ~ /[[:space:]][1-9][0-9]* \(/'
[ -z "$UNHAPPY" ] && echo "(every pod is Running and Ready with 0 restarts)"

h "3. What has the cluster been complaining about?  (Warning events, newest last)"
kubectl get events $NS_FLAG --field-selector type=Warning --sort-by=.lastTimestamp 2>/dev/null | tail -20

h "4. For each unhappy pod: state, last state, and its own events"
echo "$UNHAPPY" | while read -r ns name _; do
  [ -z "$ns" ] && continue
  echo "--- $ns/$name"
  kubectl -n "$ns" get pod "$name" \
    -o jsonpath='{range .status.containerStatuses[*]}  container={.name} ready={.ready} restarts={.restartCount}{"\n"}    state={.state}{"\n"}    lastState={.lastState}{"\n"}{end}'
  kubectl -n "$ns" describe pod "$name" | sed -n '/^Events:/,$p' | tail -6
done

h "5. What did they say before they died?  (logs --previous, last 10 lines)"
echo "$UNHAPPY" | while read -r ns name _ _ restarts; do
  [ -z "$ns" ] && continue
  [[ "$restarts" =~ [1-9] ]] || continue
  echo "--- $ns/$name (previous container)"
  # if the current container is itself already dead, "previous" may be garbage-collected: show current instead
  kubectl -n "$ns" logs "$name" --previous --all-containers --tail=10 2>/dev/null | sed 's/^/    /' \
    || kubectl -n "$ns" logs "$name" --all-containers --tail=10 2>&1 | sed 's/^/    (current) /'
done

printf '\n\033[1mNow match what you see to a signature in README.md#failure-signatures\033[0m\n'
