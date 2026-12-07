#!/usr/bin/env bash
# Lint everything: Python (ruff), Dockerfiles (hadolint), shell scripts (shellcheck).
# Needs: ruff (pip install -r requirements-dev.txt) and Docker.
# Run locally or in CI:  bash scripts/lint.sh
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

# Linter images, pinned like everything else. Running them in Docker means
# nothing to install, locally or on the CI runner.
HADOLINT_IMAGE="hadolint/hadolint:v2.16.0-debian"
SHELLCHECK_IMAGE="koalaman/shellcheck:v0.12.0"
ACTIONLINT_IMAGE="rhysd/actionlint:1.7.12"

echo "==> [lint] ruff check (Python lint rules, see ruff.toml)"
ruff check api jobs

echo "==> [lint] ruff format --check (Python formatting; fix with: ruff format api jobs)"
ruff format --check api jobs

echo "==> [lint] hadolint (Dockerfile best practices)"
for dockerfile in api/Dockerfile jobs/Dockerfile; do
  echo "  --> $dockerfile"
  docker run --rm -i "$HADOLINT_IMAGE" hadolint --failure-threshold warning - < "$dockerfile"
done

echo "==> [lint] shellcheck (shell script bugs)"
docker run --rm -v "$PWD:/mnt:ro" -w /mnt "$SHELLCHECK_IMAGE" scripts/*.sh

echo "==> [lint] actionlint (GitHub Actions workflow files)"
docker run --rm -v "$PWD:/repo:ro" -w /repo "$ACTIONLINT_IMAGE" -color

echo "==> [lint] Done."
