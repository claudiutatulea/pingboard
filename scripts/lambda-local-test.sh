#!/usr/bin/env bash
# Run the checker's Lambda zip locally, the way Lambda would, against the
# Compose stack: build the zip, start AWS's Lambda image with it, invoke it
# once, and check its results reach Postgres through the queue and worker.
#
#   docker compose up -d --wait        # the stack must be running
#   bash scripts/lambda-local-test.sh
#
# public.ecr.aws/lambda/python is AWS's official Lambda image: the same Python
# runtime (and boto3) as real Lambda, plus the "Runtime Interface Emulator",
# which accepts invocations over HTTP on port 8080, like Lambda's own API.
# The function pretends to run in us-east-1 (AWS_REGION) while its queue is
# in another region: the cross-region case of Phase 5.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
LAMBDA_IMAGE="public.ecr.aws/lambda/python:3.14"
NAME="pingboard-lambda-test"
API="http://localhost:8000"
REGION="us-east-1"

monitor_id=""
workdir=$(mktemp -d)
cleanup() {
  status=$?
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  rm -rf "$workdir"
  if [ -n "$monitor_id" ]; then curl -s -X DELETE "$API/monitors/$monitor_id" >/dev/null || true; fi
  exit "$status"
}
trap cleanup EXIT

curl -sf "$API/health" >/dev/null || {
  echo "ERROR: the API isn't answering on $API. Start the stack: docker compose up -d --wait" >&2
  exit 1
}

bash scripts/build-lambda.sh
unzip -q build/lambda/checker.zip -d "$workdir"
chmod -R a+rX "$workdir" # mktemp makes it private; the Lambda image runs as another user

echo "==> [lambda-local-test] A monitor to check"
monitor_id=$(curl -sf -X POST -H 'Content-Type: application/json' \
  -d '{"name": "lambda-local-test", "url": "http://target:8080/"}' "$API/monitors" | jq -r .id)
echo "  monitor $monitor_id"

echo "==> [lambda-local-test] Starting $LAMBDA_IMAGE with the zip in /var/task"
# Same network as Compose: "api", "queue" and "target" resolve as for the
# checker. ElasticMQ settings as in docker-compose.yml; SQS_REGION = the
# queue's region (ElasticMQ's), different from the function's own region.
network=$(docker inspect "$(docker compose ps -q api)" \
  --format '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}}{{end}}')
docker run -d --name "$NAME" --network "$network" -p 127.0.0.1:9000:8080 \
  -v "$workdir:/var/task:ro" \
  -e AWS_REGION="$REGION" \
  -e API_URL=http://api:8000 \
  -e SQS_QUEUE_URL="$(grep '^SQS_QUEUE_URL=' .env.example | cut -d= -f2-)" \
  -e SQS_REGION=eu-central-1 \
  -e CHECK_TIMEOUT_SECONDS=10 \
  -e AWS_ENDPOINT_URL_SQS=http://queue:9324 \
  -e AWS_ACCESS_KEY_ID=local -e AWS_SECRET_ACCESS_KEY=local \
  "$LAMBDA_IMAGE" app.lambda_handler.handler >/dev/null

echo "==> [lambda-local-test] Invoking it (as EventBridge Scheduler would, with an empty event)"
for _ in $(seq 1 20); do # the emulator needs a moment to start
  response=$(curl -s -X POST -d '{}' \
    http://127.0.0.1:9000/2015-03-31/functions/function/invocations) && break
  sleep 0.5
done
echo "  response: $response"
docker logs "$NAME" 2>&1 | grep -E 'UP|DOWN|round done|ERROR|Error' | sed 's/^/  log: /'
jq -e --arg r "$REGION" '.region == $r and .checked >= 1' <<<"$response" >/dev/null || {
  echo "FAILED: unexpected response" >&2
  exit 1
}

echo "==> [lambda-local-test] Waiting for the worker to save the $REGION result"
saved=false
for _ in $(seq 1 30); do
  if curl -sf "$API/monitors/$monitor_id/checks" |
    jq -e --arg r "$REGION" 'any(.[]; .region == $r and .is_up)' >/dev/null; then
    saved=true
    break
  fi
  sleep 1
done
if [ "$saved" != true ]; then
  echo "FAILED: no $REGION result for monitor $monitor_id after 30 s" >&2
  exit 1
fi
echo "==> [lambda-local-test] PASSED: result from $REGION saved (target UP)"
