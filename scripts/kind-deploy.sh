#!/usr/bin/env bash
# Deploy (or update) Pingboard on the local kind cluster with Helm.
# Safe to re-run: `helm upgrade --install` installs the first time, upgrades after.
#
#   kind create cluster --config k8s/kind-cluster.yaml   # once
#   bash scripts/kind-deploy.sh
#   NAMESPACE=test bash scripts/kind-deploy.sh            # a second, separate copy
#   bash scripts/kind-deploy.sh --set worker.replicas=1   # extra args go to helm
# ENV_FILE (default .env) is where the Postgres credentials are read from.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
CLUSTER="pingboard"
NS="${NAMESPACE:-pingboard}"
ENV_FILE="${ENV_FILE:-.env}"
CONTEXT="kind-$CLUSTER" # never touch another cluster (e.g. EKS) by accident
KEDA_VERSION="2.21.1" # KEDA Helm chart, pinned (same as eks-deploy.sh)
k() { kubectl --context "$CONTEXT" "$@"; }

# Image tag = the git commit, so a new commit = a new tag = Kubernetes rolls out
# new pods by itself (no `rollout restart`). Uncommitted changes get a unique
# suffix, otherwise an edited-but-uncommitted build would reuse the old tag.
TAG="$(git rev-parse --short HEAD)"
if [ -n "$(git status --porcelain)" ]; then
  TAG="$TAG-dirty-$(date +%Y%m%d%H%M%S)"
fi

# The namespace and the database Secret live outside the chart: the chart never
# holds secrets (they'd be stored in Helm's release history), and on EKS the
# Secret comes from AWS Secrets Manager instead (step 5).
# "Generate, then apply" (--dry-run=client -o yaml | apply) = create or update.
echo "==> [kind-deploy] Namespace $NS + Secret from $ENV_FILE"
k create namespace "$NS" --dry-run=client -o yaml | k apply -f -
k -n "$NS" create secret generic postgres \
  --from-env-file=<(grep '^POSTGRES_' "$ENV_FILE") --dry-run=client -o yaml | k apply -f -

echo "==> [kind-deploy] Images $TAG: build and load into the kind nodes"
# kind nodes can't see the VM's Docker images: `kind load` copies them into
# every node's containerd (hence imagePullPolicy: Never in values-kind.yaml).
IMAGE_TAG="$TAG" bash scripts/build-docker.sh
kind load docker-image "pingboard-api:$TAG" "pingboard-jobs:$TAG" --name "$CLUSTER"

# KEDA scales the workers on queue depth (the chart's ScaledObject). Cluster-
# wide, in its own namespace, installed once per cluster: like a database
# server, then each app brings its own ScaledObjects. Must be there before the
# chart, which uses KEDA's object types (CRDs).
echo "==> [kind-deploy] KEDA $KEDA_VERSION"
helm upgrade --install keda keda --repo https://kedacore.github.io/charts \
  --version "$KEDA_VERSION" --kube-context "$CONTEXT" \
  --namespace keda --create-namespace --wait --timeout 5m

echo "==> [kind-deploy] helm upgrade --install"
# --set-file puts a file's content into a value: the chart gets the same
# files Compose uses. --wait: only report success once every pod is ready
# (fails after --timeout; the previous revision keeps running).
helm upgrade --install pingboard charts/pingboard \
  --kube-context "$CONTEXT" --namespace "$NS" \
  --values charts/pingboard/values-kind.yaml \
  --set image.tag="$TAG" \
  --set-file elasticmq.config=queue/elasticmq.conf \
  --set-file dashboard.indexHtml=dashboard/index.html \
  --set-file dashboard.nginxConf=dashboard/nginx.conf \
  --set-file target.indexHtml=target/index.html \
  --wait --timeout 5m \
  "$@"

echo "==> [kind-deploy] Done:"
k -n "$NS" get pods -o wide
