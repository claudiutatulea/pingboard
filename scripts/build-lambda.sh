#!/usr/bin/env bash
# Build the checker's Lambda package: build/lambda/checker.zip.
#
#   bash scripts/build-lambda.sh
#
# A Lambda "zip package" = our code + the libraries it needs, unpacked by
# Lambda into /var/task, which is on Python's import path. Lambda then calls
# app.lambda_handler.handler (set in Terraform, step 3).
#
# Reproducible: the same code gives a byte-identical zip (fixed timestamps,
# sorted entries, no .pyc files). Terraform redeploys a function when the zip's
# hash changes, so a rebuild without code changes must not change it.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
OUT="build/lambda/checker.zip"
STAGE="build/lambda/stage"

# pip comes from the project's venv (Ubuntu's own Python has none); in CI,
# from actions/setup-python.
if ! command -v pip >/dev/null; then
  echo "ERROR: pip not found. Activate the venv first: source .venv/bin/activate" >&2
  exit 1
fi

rm -rf "$STAGE" "$OUT"
mkdir -p "$STAGE/app"

echo "==> [build-lambda] Dependencies (jobs/requirements-lambda.txt)"
# --platform/--python-version/--only-binary: install what LAMBDA needs (Linux
# x86_64, Python 3.14), not what this machine has. Our dependencies are pure
# Python, so it's the same files either way, but this keeps it right if a
# compiled one ever joins. --no-compile: no .pyc (Lambda makes its own).
pip install --quiet --disable-pip-version-check --no-compile --target "$STAGE" \
  --platform manylinux2014_x86_64 --python-version 3.14 --implementation cp \
  --only-binary=:all: -r jobs/requirements-lambda.txt

echo "==> [build-lambda] Code: only what the checker needs (not the worker)"
cp jobs/app/__init__.py jobs/app/check.py jobs/app/checker.py \
  jobs/app/common.py jobs/app/lambda_handler.py "$STAGE/app/"

echo "==> [build-lambda] Zip"
# Every file gets the same timestamp (zip can't store dates before 1980), and
# files go in sorted order: same content in = same bytes out.
find "$STAGE" -exec touch -d '1980-01-02 00:00:00 UTC' {} +
(cd "$STAGE" && find . -type f | LC_ALL=C sort | zip -q -X -D "../checker.zip" -@)
rm -rf "$STAGE"

echo "==> [build-lambda] $OUT ($(du -h "$OUT" | cut -f1)), sha256 $(sha256sum "$OUT" | cut -c1-16)..."
