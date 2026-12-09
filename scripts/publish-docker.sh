#!/usr/bin/env bash
# Push images built by build-docker.sh to ECR (infra/shared), tagged with the git SHA.
# Needs AWS credentials: in CI the OIDC role, locally your own user.
#
#   bash scripts/publish-docker.sh                    # tag = current short SHA
#   IMAGE_TAG=<sha> COMPONENTS=api bash scripts/publish-docker.sh   # (CI)
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

IMAGE_TAG="${IMAGE_TAG:-$(git rev-parse --short HEAD)}"
COMPONENTS="${COMPONENTS:-api jobs}"
AWS_REGION="${AWS_REGION:-eu-west-1}"

# The registry address contains the account ID: looked up at runtime instead of
# being written into the repo.
account_id=$(aws sts get-caller-identity --query Account --output text)
registry="${account_id}.dkr.ecr.${AWS_REGION}.amazonaws.com"

echo "==> [publish-docker] Logging in to ECR"
# get-login-password: a 12-hour registry password from your AWS credentials;
# --password-stdin keeps it out of the process list and shell history.
aws ecr get-login-password --region "$AWS_REGION" |
  docker login --username AWS --password-stdin "$registry"

for component in $COMPONENTS; do
  repository="pingboard-${component}"
  local_image="${repository}:${IMAGE_TAG}"
  remote_image="${registry}/${repository}:${IMAGE_TAG}"

  # Tags are immutable in ECR: pushing an existing tag fails. If it's already
  # there (e.g. a re-run of the same CI job), that's success, not an error.
  if aws ecr describe-images --region "$AWS_REGION" --repository-name "$repository" \
       --image-ids imageTag="$IMAGE_TAG" >/dev/null 2>&1; then
    echo "==> [publish-docker] ${repository}:${IMAGE_TAG} already in ECR, skipping"
    continue
  fi

  echo "==> [publish-docker] ${repository}:${IMAGE_TAG}"
  # A second name for the same local image (no copy), then push under that name.
  docker tag "$local_image" "$remote_image"
  docker push --quiet "$remote_image"
done

# Remove the stored registry password from ~/.docker/config.json.
docker logout "$registry" >/dev/null
echo "==> [publish-docker] Done."
