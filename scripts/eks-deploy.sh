#!/usr/bin/env bash
# Deploy (or update) Pingboard on the EKS cluster of infra/dev.
# Safe to re-run: `helm upgrade --install` installs the first time, upgrades after.
#
#   (cd infra/dev && terraform apply ...)   # the cluster must exist
#   bash scripts/eks-deploy.sh               # deploys the images of the current commit
#   IMAGE_TAG=<full git sha> bash scripts/eks-deploy.sh
#
# The images aren't built here: EKS runs exactly what CI built, scanned and
# pushed to ECR after the merge to main (one image per commit, everywhere).
#
# Everything account-specific (registry, queue URL, database host, secret ARN)
# is looked up here, at deploy time, from AWS and the Terraform outputs.
# Nothing of it is in the repo.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
REGION="eu-west-1"
NS="pingboard"
ESO_VERSION="2.15.0"  # External Secrets Operator Helm chart, pinned
LBC_VERSION="3.7.1"   # AWS Load Balancer Controller Helm chart, pinned
KEDA_VERSION="2.21.1" # KEDA Helm chart, pinned (same as kind-deploy.sh)
TAG="${IMAGE_TAG:-$(git rev-parse HEAD)}"

# Note on `out=$(aws ...)`: the snap-packaged aws CLI sometimes does nothing
# when its output goes straight to a terminal; captured output always works.

tf_out() { terraform -chdir=infra/dev output -raw "$1"; }

echo "==> [eks-deploy] Reading Terraform outputs (infra/dev)"
CLUSTER="$(tf_out eks_cluster_name)"
QUEUE_URL="$(tf_out results_queue_url)"
DB_HOST="$(tf_out db_address)"
DB_SECRET_ARN="$(tf_out db_master_secret_arn)"
VPC_ID="$(tf_out vpc_id)"
API_TG_ARN="$(tf_out api_target_group_arn)"
TARGET_TG_ARN="$(tf_out target_target_group_arn)"
CONTEXT="$CLUSTER" # kubeconfig context name (--alias below)
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
REGISTRY="$ACCOUNT.dkr.ecr.$REGION.amazonaws.com"

echo "==> [eks-deploy] Checking that CI pushed images for $TAG"
for repo in pingboard-api pingboard-jobs; do
  if ! out=$(aws ecr describe-images --region "$REGION" --repository-name "$repo" \
      --image-ids "imageTag=$TAG" --output text 2>&1); then
    echo "ERROR: $repo:$TAG is not in ECR. CI pushes images only for commits" >&2
    echo "merged to main: deploy from an up-to-date main, or set IMAGE_TAG." >&2
    exit 1
  fi
done

echo "==> [eks-deploy] kubeconfig: context $CONTEXT"
out=$(aws eks update-kubeconfig --region "$REGION" --name "$CLUSTER" --alias "$CONTEXT")
echo "  $out"
k() { kubectl --context "$CONTEXT" "$@"; }
k get nodes

# External Secrets Operator: a controller (+ its CRDs: ExternalSecret,
# SecretStore, ...) that copies secrets from AWS into Kubernetes Secrets.
# Its service account external-secrets/external-secrets gets the Pod Identity
# role pingboard-dev-eso (infra/dev/pod-identity.tf). --repo: no need to
# `helm repo add` first.
echo "==> [eks-deploy] External Secrets Operator $ESO_VERSION"
helm upgrade --install external-secrets external-secrets \
  --repo https://charts.external-secrets.io --version "$ESO_VERSION" \
  --kube-context "$CONTEXT" --namespace external-secrets --create-namespace \
  --wait --timeout 5m

# AWS Load Balancer Controller: here it only keeps the ALB target group
# (Terraform's) filled with api pod IPs, through the TargetGroupBinding in our
# chart. Its service account kube-system/aws-load-balancer-controller gets the
# Pod Identity role pingboard-dev-aws-lbc. vpcId/region given explicitly so it
# doesn't need to ask the EC2 metadata service.
# keepTLSSecret: the controller's admission webhook (Kubernetes asks it to check
# every TargetGroupBinding, over HTTPS) uses a certificate the chart makes. By
# default every `helm upgrade` makes a new one, Kubernetes trusts the new one at
# once, but the running pods serve the old one for up to a minute: a re-run of
# this script then failed with "certificate signed by unknown authority". Keep
# the existing certificate instead.
echo "==> [eks-deploy] AWS Load Balancer Controller $LBC_VERSION"
helm upgrade --install aws-load-balancer-controller aws-load-balancer-controller \
  --repo https://aws.github.io/eks-charts --version "$LBC_VERSION" \
  --kube-context "$CONTEXT" --namespace kube-system \
  --set clusterName="$CLUSTER" --set region="$REGION" --set vpcId="$VPC_ID" \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set keepTLSSecret=true \
  --wait --timeout 5m

# KEDA: scales the workers on the queue depth (the chart's ScaledObject). Its
# service account keda/keda-operator gets the Pod Identity role
# pingboard-dev-keda, which may only read the queue's attributes.
echo "==> [eks-deploy] KEDA $KEDA_VERSION"
helm upgrade --install keda keda --repo https://kedacore.github.io/charts \
  --version "$KEDA_VERSION" --kube-context "$CONTEXT" \
  --namespace keda --create-namespace --wait --timeout 5m

echo "==> [eks-deploy] Pingboard $TAG"
helm upgrade --install pingboard charts/pingboard \
  --kube-context "$CONTEXT" --namespace "$NS" --create-namespace \
  --values charts/pingboard/values-eks.yaml \
  --set image.registry="$REGISTRY" \
  --set image.tag="$TAG" \
  --set config.sqsQueueUrl="$QUEUE_URL" \
  --set database.host="$DB_HOST" \
  --set externalSecrets.rdsSecretArn="$DB_SECRET_ARN" \
  --set targetGroupBindings.api="$API_TG_ARN" \
  --set targetGroupBindings.target="$TARGET_TG_ARN" \
  --set-file target.indexHtml=target/index.html \
  --wait --timeout 5m \
  "$@"

echo "==> [eks-deploy] Done:"
k -n "$NS" get externalsecret,targetgroupbinding,scaledobject
k -n "$NS" get pods -o wide
echo "API through CloudFront: $(tf_out api_url)status"
