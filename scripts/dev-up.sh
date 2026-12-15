#!/usr/bin/env bash
# The whole dev environment up, with one command: Terraform (VPC, RDS, SQS,
# EKS, ALB, CloudFront, ...), then the app on EKS, then the health check.
# Every stage is timed; the summary at the end is what the drills log.
#
#   bash scripts/dev-up.sh                     # deploys the images of origin/main
#   IMAGE_TAG=<full git sha> bash scripts/dev-up.sh
#
# COSTS MONEY while up (~$0.27/hour): it asks before applying. Tear down with
# scripts/dev-down.sh. Needs the venv active (the Lambda build uses its pip).
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

# Images: what CI built and pushed for the newest commit on main (a branch's
# own commits have no images in ECR until merged).
git fetch --quiet origin main
export IMAGE_TAG="${IMAGE_TAG:-$(git rev-parse origin/main)}"

# SECONDS: a bash variable counting seconds since the script started.
mmss() { printf '%dm%02ds' $(($1 / 60)) $(($1 % 60)); }

echo "==> [dev-up] Clock check"
bash scripts/check-clock.sh

echo "==> [dev-up] Lambda package (the plan reads it)"
bash scripts/build-lambda.sh

echo "==> [dev-up] terraform plan (infra/dev)"
# A saved plan: exactly what is shown here is what gets applied.
terraform -chdir=infra/dev plan -input=false -out=tfplan

echo
read -r -p "Apply this plan? It creates billable resources (~\$0.27/hour while up). [y/N] " answer
if [ "$answer" != "y" ]; then
  echo "Not applied."
  exit 1
fi

start=$SECONDS
echo "==> [dev-up] terraform apply"
terraform -chdir=infra/dev apply -input=false tfplan
t_apply=$((SECONDS - start))

start=$SECONDS
echo "==> [dev-up] Deploying the app (images $IMAGE_TAG)"
bash scripts/eks-deploy.sh
t_deploy=$((SECONDS - start))

start=$SECONDS
echo "==> [dev-up] Health check"
checks="passed"
bash scripts/check-dev.sh || checks="FAILED"
t_check=$((SECONDS - start))

echo
echo "==> [dev-up] Summary"
echo "  apply   $(mmss "$t_apply")"
echo "  deploy  $(mmss "$t_deploy")"
echo "  checks  $(mmss "$t_check") ($checks)"
echo "  total   $(mmss $((t_apply + t_deploy + t_check))) (without the time spent reading the plan)"
echo "  Dashboard: $(terraform -chdir=infra/dev output -raw dashboard_url)"
[ "$checks" = "passed" ]
