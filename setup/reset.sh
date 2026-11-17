#!/usr/bin/env bash
# Wipe everything the labs and practice exercises created, keep the cluster. Use between labs.
set -euo pipefail
kubectl delete namespace workshop shop inventory lab-07 lab-08 lab-10 --ignore-not-found --wait=true
# practice exercises each get their own practice-<id> namespace
for ns in $(kubectl get ns -o name | grep '^namespace/practice-' | cut -d/ -f2); do
  kubectl delete namespace "$ns" --wait=true
done
kubectl apply -f "$(dirname "$0")/../labs/00-baseline/namespace.yaml"
kubectl config set-context --current --namespace=workshop >/dev/null
# undo the CoreDNS stretch exercise from Lab 06 if someone ran it
kubectl -n kube-system scale deployment coredns --replicas=1 >/dev/null
echo "Reset complete. Namespace 'workshop' is empty."
