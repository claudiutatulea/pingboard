#!/usr/bin/env bash
# Run both test suites (api and jobs).
# Needs: pip install -r requirements-dev.txt, and a reachable Postgres in
# DATABASE_URL (locally: `docker compose up -d postgres`; in CI: a service container).
# The tests create and use their own *_test databases, never the real one.
#
#   DATABASE_URL=postgresql://pingboard:pingboard-local-only@localhost:5432/pingboard \
#     bash scripts/unit-tests.sh
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

# Fail early with a clear message instead of halfway through.
: "${DATABASE_URL:?DATABASE_URL must be set (see the comment at the top of this script)}"

for component in api jobs; do
  echo "==> [unit-tests] $component"
  # A subshell ( ... ) so the `cd` doesn't leak into the next loop iteration.
  (cd "$component" && python -m pytest -v --tb=short)
done

echo "==> [unit-tests] Done."
