#!/usr/bin/env bash
# Smoke test: start the WHOLE stack and check that the services work together.
# The automated version of Phase 1's "Done when" list:
#   1. all services start and pass their healthchecks
#   2. a monitor added through the dashboard's /api proxy gets checked -> UP
#   3. stopping the target turns it DOWN and the worker logs an ALERT
#
# Runs as a separate Compose project with no published ports, so it doesn't
# touch your normal stack or its data. Everything is deleted at the end.
#   bash scripts/smoke-test.sh
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

TIMEOUT_SECONDS=90

# Fast check rounds for the test. Set in the shell on purpose: Compose gives
# shell variables priority over the env file (the rule that bit us in Phase 1).
export CHECK_INTERVAL_SECONDS=5

compose() {
  docker compose \
    --project-name pingboard-smoke \
    --file docker-compose.yml --file docker-compose.smoke.yml \
    --env-file .env.example \
    "$@"
}

# Call the API the way the browser does: through the dashboard's nginx proxy.
# (busybox wget inside the dashboard container; nothing is published to the host.)
api() {
  compose exec -T dashboard wget -q -O - "$@"
}

cleanup() {
  status=$?
  if [ "$status" -ne 0 ]; then
    # In CI the runner VM disappears afterwards: the logs are the only evidence.
    echo "==> [smoke-test] FAILED, container logs follow"
    compose logs --no-color --tail 50 || true
  fi
  echo "==> [smoke-test] Cleaning up (containers, network and the smoke volume)"
  compose down --volumes --remove-orphans >/dev/null 2>&1 || true
  exit "$status"
}
trap cleanup EXIT

# Print the Target monitor's is_up value from /status: true, false or None.
target_state() {
  api "http://127.0.0.1:8080/api/status" |
    python3 -c 'import json,sys; print(next((m["is_up"] for m in json.load(sys.stdin) if m["name"] == "Smoke target"), "missing"))'
}

# wait_for <description> <command...>: retry the command until it succeeds or we time out.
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
# Not `compose logs | grep -q`: grep -q stops at the first match, `compose logs`
# then dies of a broken pipe, and with pipefail the whole check fails although
# grep found the line (flaky!). `< <(cmd)` feeds grep without a pipeline.
alert_logged() { grep -q "ALERT .*Smoke target" < <(compose logs worker 2>/dev/null); }

echo "==> [smoke-test] 1. Starting the stack (build + wait for healthchecks)"
# --wait: block until every healthcheck passes; fail if any container exits.
compose up --detach --build --wait --wait-timeout "$TIMEOUT_SECONDS"
echo "  OK: all services up"

echo "==> [smoke-test] 2. Adding the target through the dashboard's /api proxy"
api --header "Content-Type: application/json" \
    --post-data '{"name": "Smoke target", "url": "http://target:8080/"}' \
    "http://127.0.0.1:8080/api/monitors"
echo
wait_for "target checked and UP" target_is True

echo "==> [smoke-test] 3. Stopping the target (simulated outage)"
compose stop target
wait_for "target DOWN in /status" target_is False
wait_for "worker logged an ALERT" alert_logged

echo "==> [smoke-test] PASSED"
