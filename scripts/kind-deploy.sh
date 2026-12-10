#!/usr/bin/env bash
# Deploy (or update) Pingboard on the local kind cluster, from scratch or not.
# Safe to re-run: every step is "make it so", not "create".
#
#   kind create cluster --config k8s/kind-cluster.yaml   # once
#   bash scripts/kind-deploy.sh
#
# Step 3 replaces most of this with one `helm upgrade --install`.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
CLUSTER="pingboard"
NS="pingboard"
k() { kubectl --context "kind-$CLUSTER" "$@"; } # never touch another cluster by accident

echo "==> [kind-deploy] Namespace"
k apply -f k8s/manifests/00-namespace.yaml

# "Generate, then apply" (--dry-run=client -o yaml | apply): unlike `create`,
# it updates the object if it exists. Secrets/ConfigMaps from files stay out of
# the YAML, so the same files feed Compose and Kubernetes.
echo "==> [kind-deploy] Secret + ConfigMaps from files"
k -n "$NS" create secret generic postgres \
  --from-env-file=<(grep '^POSTGRES_' .env) --dry-run=client -o yaml | k apply -f -
k -n "$NS" create configmap elasticmq-config \
  --from-file=elasticmq.conf=queue/elasticmq.conf --dry-run=client -o yaml | k apply -f -
k -n "$NS" create configmap dashboard-files \
  --from-file=dashboard/index.html --from-file=dashboard/nginx.conf --dry-run=client -o yaml | k apply -f -
k -n "$NS" create configmap target-files \
  --from-file=target/index.html --dry-run=client -o yaml | k apply -f -

echo "==> [kind-deploy] Images: build and load into the kind nodes"
# kind nodes can't see the VM's Docker images: `kind load` copies them into
# every node's containerd. That's why the manifests say imagePullPolicy: Never.
IMAGE_TAG=kind bash scripts/build-docker.sh
kind load docker-image pingboard-api:kind pingboard-jobs:kind --name "$CLUSTER"

echo "==> [kind-deploy] Manifests"
k apply -f k8s/manifests/

# Same tag "kind" every time = Kubernetes sees no change in the Deployment and
# keeps the old pods. Restarting them makes them start from the new image.
# (Step 3: a new git-SHA tag per build makes this unnecessary.)
echo "==> [kind-deploy] Restart app pods (new image, same tag)"
k -n "$NS" rollout restart deployment api checker worker dashboard

echo "==> [kind-deploy] Waiting for everything to be ready"
k -n "$NS" rollout status statefulset/postgres --timeout=180s
for d in queue api checker worker dashboard target; do
  k -n "$NS" rollout status "deployment/$d" --timeout=180s
done

echo "==> [kind-deploy] Done:"
k -n "$NS" get pods -o wide
