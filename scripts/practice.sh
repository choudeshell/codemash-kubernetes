#!/usr/bin/env bash
# Practice round: deploy a broken workload you have NOT seen before.
# Same signatures, new costumes. Diagnose it with the First Five Minutes.
#   ./scripts/practice.sh            # one random practice (1-25)
#   ./scripts/practice.sh 17         # a specific one
#   ./scripts/practice.sh --chaos    # six random practices at once
#   ./scripts/practice.sh --reveal   # which one(s) did I get?
set -euo pipefail
cd "$(dirname "$0")/.."
STATE="${TMPDIR:-/tmp}/hardparts-practice"
COUNT=25

case "${1:-}" in
  --reveal)
    [ -f "$STATE" ] || { echo "no practice deployed yet"; exit 1; }
    echo "You got practice #$(cat "$STATE"). Answer key: practice/quick/ANSWERS.md"; exit 0 ;;
  --chaos)
    ./setup/reset.sh >/dev/null
    # p19 is a namespace quota that would block the others, so chaos skips it
    PICKS=$(for i in $(seq 1 $COUNT); do [ "$i" -ne 19 ] && echo "$i"; done | awk 'BEGIN{srand()} {print rand() "\t" $0}' | sort | head -6 | cut -f2 | sort -n | xargs)
    for p in $PICKS; do kubectl apply -f "practice/quick/p$(printf %02d "$p").yaml" >/dev/null; done
    echo "$PICKS" > "$STATE"
    echo "Six things are broken in namespace 'workshop'. Find them all. Go."; exit 0 ;;
  "") PICK=$(( (RANDOM % COUNT) + 1 )) ;;
  *)
    [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le $COUNT ] || { echo "usage: $0 [1-$COUNT|--chaos|--reveal]"; exit 1; }
    PICK=$1 ;;
esac

./setup/reset.sh >/dev/null
kubectl apply -f labs/00-baseline/web.yaml >/dev/null      # healthy noise to dig through
kubectl apply -f "practice/quick/p$(printf %02d "$PICK").yaml" >/dev/null
echo "$PICK" > "$STATE"
echo "Something in namespace 'workshop' is broken. You have five minutes. Go."
