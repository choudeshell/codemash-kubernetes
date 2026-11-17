#!/usr/bin/env bash
# X10 helper: every 5s, total connected subscribers across all rates-client pods + server restarts.
# Usage: ./practice/extreme/x10-reconnect-storm/watch-connected.sh
NS=practice-x10
while true; do
  total=$(kubectl -n $NS logs -l app=rates-client --tail=1 2>/dev/null | sed -n 's/.*connected= *\([0-9]*\)\/.*/\1/p' | awk '{s+=$1} END {print s+0}')
  pod=$(kubectl -n $NS get pods -l app=rates-stream --no-headers 2>/dev/null | awk '{printf "%s %s restarts=%s  ", $1, $2, $4}')
  echo "$(date +%H:%M:%S) connected=$total/180  $pod"
  sleep 5
done
