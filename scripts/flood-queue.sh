#!/usr/bin/env bash
# Fill the results queue with fake check results, to watch KEDA scale the
# workers up (and, a minute after the queue is empty, down again).
#
#   bash scripts/flood-queue.sh --monitor-id 1                 # current kubectl context
#   bash scripts/flood-queue.sh --monitor-id 1 --count 50000
#   CONTEXT=pingboard-dev bash scripts/flood-queue.sh --monitor-id 1
#
# Watch in two more terminals (`-w` follows one object type at a time):
#   kubectl -n pingboard get hpa keda-hpa-worker -w   # TARGETS = messages per worker
#   kubectl -n pingboard get pods -l app.kubernetes.io/name=worker -w
#
# The Python script is sent to the checker pod and run there (`python -` reads
# the program from stdin): it reuses the pod's queue settings. kind only since
# Phase 5: on EKS the checker is a Lambda, so there's no checker pod. On EKS,
# run it from the VM with your own AWS credentials instead:
#   SQS_QUEUE_URL=$(terraform -chdir=infra/dev output -raw results_queue_url) \
#     AWS_DEFAULT_REGION=eu-west-1 python scripts/flood_queue.py --monitor-id 1
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
CONTEXT="${CONTEXT:-$(kubectl config current-context)}"
NS="${NAMESPACE:-pingboard}"

echo "==> [flood-queue] context $CONTEXT, namespace $NS"
kubectl --context "$CONTEXT" -n "$NS" exec -i deploy/checker -- \
  python - "$@" <scripts/flood_queue.py
