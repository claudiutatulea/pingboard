#!/usr/bin/env bash
# Build both Docker images (api, jobs), tagged with the git commit SHA.
#
#   bash scripts/build-docker.sh                      # tag = current short SHA
#   IMAGE_TAG=test bash scripts/build-docker.sh       # custom tag
#   COMPONENTS=api bash scripts/build-docker.sh       # only one image (CI matrix)
#   REGISTRY=1234.dkr.ecr.eu-central-1.amazonaws.com bash scripts/build-docker.sh   # Phase 3
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

# The SHA tag ties every image to the exact code it was built from (immutable).
IMAGE_TAG="${IMAGE_TAG:-$(git rev-parse --short HEAD)}"
# Optional registry prefix, empty for local builds.
PREFIX="${REGISTRY:+${REGISTRY}/}"

# Which images to build: both by default; CI's matrix builds one per job.
COMPONENTS="${COMPONENTS:-api jobs}"

for component in $COMPONENTS; do
  image="${PREFIX}pingboard-${component}:${IMAGE_TAG}"
  echo "==> [build-docker] $image"
  # --pull: always check for a newer base image (python:3.14-slim gets rebuilt
  # with OS security fixes; without --pull Docker keeps using the old local copy).
  docker build \
    --pull \
    --tag "$image" \
    --label "org.opencontainers.image.revision=$(git rev-parse HEAD)" \
    --label "org.opencontainers.image.created=$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --label "org.opencontainers.image.source=https://github.com/claudiutatulea/pingboard" \
    "$component"
done

echo "==> [build-docker] Done."
