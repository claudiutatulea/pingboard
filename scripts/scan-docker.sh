#!/usr/bin/env bash
# Scan the images built by build-docker.sh for known vulnerabilities (CVEs) with Trivy.
#   1. Report: every HIGH and CRITICAL finding, as a table (never fails).
#   2. Gate:   fail if there is any CRITICAL finding that already has a fix.
#
#   bash scripts/scan-docker.sh                   # both images, tag = current short SHA
#   COMPONENTS=api IMAGE_TAG=<sha> bash scripts/scan-docker.sh   # what CI runs
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

# Pinned by version AND digest: security tools are a favourite supply-chain
# target, and a digest can't be moved to point at a different image.
TRIVY_IMAGE="aquasec/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36"

IMAGE_TAG="${IMAGE_TAG:-$(git rev-parse --short HEAD)}"
PREFIX="${REGISTRY:+${REGISTRY}/}"
COMPONENTS="${COMPONENTS:-api jobs}"

trivy() {
  # docker.sock: lets Trivy read images from the local Docker engine.
  # trivy-cache volume: the vulnerability database is downloaded once, then reused.
  docker run --rm \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v trivy-cache:/root/.cache/trivy \
    "$TRIVY_IMAGE" image --quiet --scanners vuln "$@"
}

for component in $COMPONENTS; do
  image="${PREFIX}pingboard-${component}:${IMAGE_TAG}"

  echo "==> [scan-docker] $image: report (HIGH, CRITICAL)"
  trivy --severity HIGH,CRITICAL --exit-code 0 "$image"

  echo "==> [scan-docker] $image: gate (fixable CRITICAL fails the build)"
  # --ignore-unfixed: a CVE with no fixed version yet is nothing we can act on.
  trivy --severity CRITICAL --ignore-unfixed --exit-code 1 --format table "$image"
done

echo "==> [scan-docker] Done."
