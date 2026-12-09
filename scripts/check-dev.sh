#!/usr/bin/env bash
# Read-only health check of the running dev stack (infra/dev): everything we
# verified by hand in Phase 3, in one command. Used after every apply, and in
# the destroy -> apply drill. Changes nothing, costs nothing.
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

echo
if [ "$failures" -eq 0 ]; then
  echo "==> [check-dev] All checks passed."
else
  echo "==> [check-dev] $failures check(s) FAILED."
  exit 1
fi
