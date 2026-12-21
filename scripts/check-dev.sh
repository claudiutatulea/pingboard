#!/usr/bin/env bash
# Health check of the running dev stack (infra/dev), the app on EKS and the
# monitoring box: everything we verified by hand since Phase 3, in one
# command. Used after every deploy (scripts/dev-up.sh runs it), and in the
# destroy -> apply drills.
#
# Read-only, except the last check: it adds a monitor through the public API,
# waits for its first result, and deletes it again. Costs nothing.
#
#   bash scripts/check-dev.sh
set -uo pipefail # no -e: run every check, report all failures at the end

cd "$(git rev-parse --show-toplevel)" || exit 1

failures=0
pass() { echo "  ok    $1"; }
fail() {
  echo "  FAIL  $1"
  failures=$((failures + 1))
}
check() { # check "description" command...
  local what="$1"
  shift
  if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi
}
# eventually SECONDS command...: retry every 5 s until it succeeds or time is up.
# For things that settle shortly after a deploy (target health, first metric).
eventually() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -ge "$deadline" ] && return 1
    sleep 5
  done
}

out() { terraform -chdir=infra/dev output -raw "$1"; }

echo "==> [check-dev] Terraform"
# -detailed-exitcode: 0 = no changes, 2 = changes pending, 1 = error.
check "plan: AWS matches the code (no changes)" \
  terraform -chdir=infra/dev plan -detailed-exitcode -input=false -lock=false

domain=$(out dashboard_url | sed -E 's#https://([^/]+)/#\1#')
cf_url=$(out dashboard_cloudfront_url)
bucket=$(out dashboard_bucket)
db_host=$(out db_address)

echo "==> [check-dev] Database"
db=$(aws rds describe-db-instances --db-instance-identifier pingboard-dev-db \
  --query 'DBInstances[0].[DBInstanceStatus,PubliclyAccessible,StorageEncrypted]' --output text)
check "RDS available, not public, encrypted ($db)" test "$db" = "available	False	True"
check "port 5432 NOT reachable from here (private)" \
  bash -c "! timeout 5 bash -c '</dev/tcp/$db_host/5432'"

echo "==> [check-dev] Frontend"
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
check "CloudFront URL answers 200" test "$(code "$cf_url")" = 200
check "bucket NOT readable directly (403)" \
  test "$(code "https://$bucket.s3.eu-west-1.amazonaws.com/index.html")" = 403

echo "==> [check-dev] Custom domain ($domain)"
# Ask the zone's authoritative nameservers directly, not the local resolver:
# right after a recreate, resolvers may still remember "no such name" (negative
# caching, up to the zone's SOA TTL). --resolve then makes curl use that IP.
zone=${domain#*.}
ns=$(dig +short NS "$zone" | head -1)
ip=$(dig +short A "$domain" "@$ns" | head -1)
check "DNS: $domain has an A record (from $ns)" test -n "$ip"
check "HTTPS on $domain answers 200" \
  test "$(code --resolve "$domain:443:$ip" "https://$domain/")" = 200
check "HTTP on $domain redirects (301)" \
  test "$(code --resolve "$domain:80:$ip" "http://$domain/")" = 301
subject=$(echo | openssl s_client -connect "$ip:443" -servername "$domain" 2>/dev/null |
  openssl x509 -noout -subject 2>/dev/null)
check "certificate is for $domain ($subject)" grep -q "CN *= *$domain" <<<"$subject"

cluster=$(out eks_cluster_name)
k() { kubectl --context "$cluster" "$@"; } # context name = cluster (eks-deploy.sh)

echo "==> [check-dev] Kubernetes (EKS cluster $cluster)"
ready_nodes=$(k get nodes --no-headers 2>/dev/null | grep -c ' Ready ')
check "nodes Ready: $ready_nodes (expected 2)" test "$ready_nodes" -ge 2
for ns in kube-system external-secrets keda pingboard; do
  check "all pods ready in $ns" k -n "$ns" wait pod --all --for=condition=Ready --timeout=60s
done
check "ExternalSecret synced (DATABASE_URL from Secrets Manager)" \
  k -n pingboard wait externalsecret/postgres --for=condition=Ready --timeout=30s
check "TargetGroupBinding exists (api pods -> ALB)" k -n pingboard get targetgroupbinding/api
check "ScaledObject ready (KEDA)" \
  k -n pingboard wait scaledobject/worker --for=condition=Ready --timeout=30s
# The HPA has a current value only once KEDA has actually read the queue.
hpa_reads_queue() {
  test -n "$(k -n pingboard get hpa keda-hpa-worker \
    -o jsonpath='{.status.currentMetrics[0].external.current.averageValue}')"
}
check "HPA reads the SQS queue depth (KEDA's IAM role works)" eventually 90 hpa_reads_queue

echo "==> [check-dev] Public API (CloudFront -> ALB -> api pods)"
tg=$(out api_target_group_arn)
alb=$(aws elbv2 describe-load-balancers --names pingboard-dev-api \
  --query 'LoadBalancers[0].DNSName' --output text)
targets_healthy() {
  local states
  states=$(aws elbv2 describe-target-health --target-group-arn "$tg" \
    --query 'TargetHealthDescriptions[].TargetHealth.State' --output text)
  # One line per target; all of them, and at least one, must be "healthy".
  test "$(tr '\t' '\n' <<<"$states" | sort -u)" = healthy
}
check "ALB targets all healthy" eventually 90 targets_healthy
check "ALB NOT reachable directly (only CloudFront may connect)" \
  bash -c "! curl -s -m 5 -o /dev/null http://$alb/health"
api="https://$domain/api"
check "GET $api/status answers 200" \
  test "$(code --resolve "$domain:443:$ip" "$api/status")" = 200
# Prometheus scrapes this from the monitoring box (Phase 6).
check "GET $api/metrics serves Prometheus metrics" \
  bash -c "curl -s -m 10 --resolve '$domain:443:$ip' '$api/metrics' | grep -q '^pingboard_monitors '"
target_url="https://$domain/target/"
check "public target $target_url answers 200 (what the Lambdas monitor)" \
  eventually 60 test "$(code --resolve "$domain:443:$ip" "$target_url")" = 200

echo "==> [check-dev] End to end: add a monitor, wait for each region's first result, delete it"
# The whole path: API -> RDS; Lambda checker (each region) -> public API for
# the monitor list -> the target via CloudFront -> SQS -> worker -> RDS.
apicurl() { curl -s -m 10 --resolve "$domain:443:$ip" "$@"; }
id=$(apicurl -X POST -H 'Content-Type: application/json' \
  -d "{\"name\": \"check-dev\", \"url\": \"$target_url\"}" "$api/monitors" | jq -r '.id // empty')
check "monitor created (id ${id:-none})" test -n "$id"
if [ -n "$id" ]; then
  # The regions the checker Lambda runs in (Terraform output: region -> function).
  mapfile -t regions < <(terraform -chdir=infra/dev output -json checker_functions | jq -r 'keys[]')
  result_up_from() { # region
    apicurl "$api/monitors/$id/checks" | jq -e --arg r "$1" 'any(.[]; .region == $r and .is_up)' >/dev/null
  }
  # Each Lambda runs every minute: the first results arrive within ~1-2 minutes.
  for region in "${regions[@]}"; do
    check "result from the $region Lambda arrived, target UP" eventually 150 result_up_from "$region"
  done
  # The public summary: the monitor UP from exactly these regions.
  want=$(printf '%s\n' "${regions[@]}" | jq -R . | jq -cs 'sort')
  status_up_from_all() {
    apicurl "$api/status" | jq -e --argjson id "$id" --argjson want "$want" \
      '.[] | select(.id == $id) | ([.regions[] | select(.is_up) | .region] | sort) == $want' >/dev/null
  }
  check "/status shows it UP from all ${#regions[@]} regions" eventually 30 status_up_from_all
  check "monitor deleted" test "$(code --resolve "$domain:443:$ip" -X DELETE "$api/monitors/$id")" = 204
fi

echo "==> [check-dev] Monitoring box (Prometheus, Grafana, exporters; Phase 6)"
# Last on purpose: by now Prometheus has scraped everything a few times.
box_ip=$(out monitoring_public_ip)
box=$(aws ec2 describe-instances --filters Name=tag:Role,Values=monitoring \
  Name=instance-state-name,Values=running \
  --query 'Reservations[0].Instances[0].[State.Name,MetadataOptions.HttpTokens]' --output text)
check "box running, IMDSv2 required ($box)" test "$box" = "running	required"
# On the box itself, as Ansible logs in (key from ~/.ssh, user ubuntu).
on_box() { ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "ubuntu@$box_ip" "$@"; }
check "SSH to the box works (from this IP)" on_box true
for port in 3000 9090; do
  check "port $port NOT reachable from the internet (SSH tunnel only)" \
    bash -c "! timeout 5 bash -c '</dev/tcp/$box_ip/$port'"
done
# Every scrape target UP: the box itself, the app's /metrics, the blackbox
# probes of the site, YACE. Retried: right after the playbook, the first
# scrapes may not have happened yet.
all_targets_up() {
  on_box curl -s 127.0.0.1:9090/api/v1/targets |
    jq -e '[.data.activeTargets[].health] | length >= 7 and all(. == "up")' >/dev/null
}
check "Prometheus: all scrape targets UP" eventually 120 all_targets_up
grafana_ok() { on_box curl -s 127.0.0.1:3000/api/health | jq -e '.database == "ok"' >/dev/null; }
check "Grafana answers (and its database is ok)" grafana_ok
# YACE found the checker in every region (one series per Lambda).
lambda_series=$(on_box curl -s 127.0.0.1:5000/metrics | grep -c '^aws_lambda_invocations_sum{')
check "YACE: CloudWatch metrics of $lambda_series checker Lambdas (expected 3)" test "$lambda_series" -eq 3

echo
if [ "$failures" -eq 0 ]; then
  echo "==> [check-dev] All checks passed."
else
  echo "==> [check-dev] $failures check(s) FAILED."
  exit 1
fi
