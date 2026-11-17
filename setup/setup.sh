#!/usr/bin/env bash
# Stand up the workshop cluster with k3d. Safe to re-run. (macOS, Linux, WSL2)
set -euo pipefail
cd "$(dirname "$0")"

CLUSTER=hardparts

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing: $1 (see README.md, Setup)"; exit 1; }; }
need docker; need k3d; need kubectl

docker info >/dev/null 2>&1 || { echo "Docker is not running. Start Docker Desktop / Rancher Desktop / Docker Engine and retry."; exit 1; }

if k3d cluster list "$CLUSTER" >/dev/null 2>&1; then
  echo "==> cluster '$CLUSTER' already exists, reusing it"
  k3d cluster start "$CLUSTER" >/dev/null 2>&1 || true
else
  echo "==> creating k3d cluster '$CLUSTER' (about 30-60 seconds)"
  k3d cluster create --config k3d-config.yaml
fi
kubectl config use-context "k3d-$CLUSTER" >/dev/null

echo "==> pre-loading workshop images (so conference wifi can't hurt you)"
ARCH=$(docker info --format '{{.Architecture}}' | sed -e 's/x86_64/amd64/' -e 's/aarch64/arm64/')
IMAGES=$(grep -v '^\s*$' images.txt | tr '\n' ' ')
TAR="$(mktemp -d)/workshop-images.tar"
for img in $IMAGES; do
  docker image inspect "$img" >/dev/null 2>&1 || docker pull -q --platform "linux/$ARCH" "$img" >/dev/null
done
# --platform keeps the tar single-arch; older Docker versions don't support the flag but don't need it
docker save --platform "linux/$ARCH" -o "$TAR" $IMAGES 2>/dev/null || docker save -o "$TAR" $IMAGES
k3d image import "$TAR" -c "$CLUSTER" >/dev/null 2>&1 \
  && echo "    loaded: $IMAGES" \
  || echo "    WARN: preload failed; nodes will pull images from the network instead"
rm -f "$TAR"

echo "==> creating the workshop namespace"
kubectl apply -f ../labs/00-baseline/namespace.yaml >/dev/null
kubectl config set-context --current --namespace=workshop >/dev/null

echo "==> waiting for metrics-server (bundled with k3s)"
kubectl -n kube-system rollout status deployment/metrics-server --timeout=120s >/dev/null || true

echo
kubectl get nodes -L tier
echo
echo "Ready. Your default namespace is now 'workshop'."
echo "Next: kubectl apply -f labs/00-baseline/"
