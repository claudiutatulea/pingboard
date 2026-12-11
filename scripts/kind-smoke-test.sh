#!/usr/bin/env bash
# Smoke test on Kubernetes: deploy the Helm chart to the kind cluster and run
# Phase 1's "Done when" checks inside it (scripts/smoke-test.sh = the Compose version):
#   1. helm install succeeds and every pod becomes ready
#   2. a monitor added through the dashboard's /api proxy gets checked -> UP
#   3. scaling the target to 0 turns it DOWN and a worker logs an ALERT
#
# Uses its own namespace, so it doesn't touch your normal "pingboard" namespace
# or its data. Everything it creates is deleted at the end.
#   kind create cluster --config k8s/kind-cluster.yaml   # if not running yet
#   bash scripts/kind-smoke-test.sh
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

NS="pingboard-smoke"
CONTEXT="kind-pingboard"
TIMEOUT_SECONDS=90
k() { kubectl --context "$CONTEXT" -n "$NS" "$@"; }

# Fail early with a clear message if the cluster isn't there.
if ! kubectl --context "$CONTEXT" get nodes >/dev/null 2>&1; then
  echo "ERROR: kind cluster not reachable. Start it: kind create cluster --config k8s/kind-cluster.yaml" >&2
  exit 1
fi

cleanup() {
  status=$?
  if [ "$status" -ne 0 ]; then
    # In CI the runner VM disappears afterwards: this output is the only evidence.
    echo "==> [kind-smoke-test] FAILED, cluster state and logs follow"
    k get pods -o wide || true
    # Events: scheduling problems, image pull errors, failed probes, OOM kills.
    k get events --sort-by=.lastTimestamp | tail -30 || true
    for app in api checker worker; do
      k logs -l "app.kubernetes.io/name=$app" --prefix --tail=30 || true
    done
  fi
  echo "==> [kind-smoke-test] Cleaning up (namespace $NS, including the Postgres volume)"
  # Deleting the namespace deletes the Helm release's objects and the PVC too.
  kubectl --context "$CONTEXT" delete namespace "$NS" --ignore-not-found --timeout=120s >/dev/null || true
  exit "$status"
}
trap cleanup EXIT

# Call the API the way the browser does: through the dashboard's nginx proxy
# (busybox wget inside a dashboard pod; nothing is exposed outside the cluster).
api() { k exec deploy/dashboard -- wget -q -O - "$@"; }

# Print the smoke monitor's is_up value from /status: True, False or None.
target_state() {
  api "http://127.0.0.1:8080/api/status" |
    python3 -c 'import json,sys; print(next((m["is_up"] for m in json.load(sys.stdin) if m["name"] == "Smoke target"), "missing"))'
}

# wait_for <description> <command...>: retry until it succeeds or we time out.
wait_for() {
  local what=$1; shift
  local deadline=$((SECONDS + TIMEOUT_SECONDS))
  until "$@"; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "  TIMEOUT after ${TIMEOUT_SECONDS}s waiting for: $what"
      return 1
    fi
    sleep 2
  done
  echo "  OK: $what"
}

target_is() { [ "$(target_state)" = "$1" ]; }
# All workers' logs (any of the 3 may handle it). With -l, kubectl shows only
# the last 10 lines per pod by default: --tail=-1 = everything.
# `< <(...)`, not a pipe: see the comment in smoke-test.sh (grep -q + pipefail).
alert_logged() { grep -q "ALERT .*Smoke target" < <(k logs -l app.kubernetes.io/name=worker --tail=-1 2>/dev/null); }

echo "==> [kind-smoke-test] 1. Deploying the chart (build, load, helm install --wait)"
# .env.example: no .env in CI, and the smoke test needs no real credentials.
# Checks every 5 s instead of 60, so the test takes seconds, not minutes.
NAMESPACE="$NS" ENV_FILE=.env.example bash scripts/kind-deploy.sh \
  --set config.checkIntervalSeconds=5
echo "  OK: all pods ready"

echo "==> [kind-smoke-test] 2. Adding the target through the dashboard's /api proxy"
api --header "Content-Type: application/json" \
    --post-data '{"name": "Smoke target", "url": "http://target:8080/"}' \
    "http://127.0.0.1:8080/api/monitors"
echo
wait_for "target checked and UP" target_is True

echo "==> [kind-smoke-test] 3. Scaling the target to 0 (simulated outage)"
k scale deployment target --replicas=0
wait_for "target DOWN in /status" target_is False
wait_for "a worker logged an ALERT" alert_logged

echo "==> [kind-smoke-test] PASSED"
