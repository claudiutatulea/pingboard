#!/usr/bin/env bash
# The whole dev environment down, with one command: terraform destroy, then
# remove the cluster's kubectl context, then check nothing billable is left.
#
#   bash scripts/dev-down.sh
#
# Nothing is uninstalled from the cluster first: the cluster and everything in
# it go away together. That works because Terraform owns every AWS resource,
# the ALB included; in-cluster controllers only change things Terraform made
# (the ALB's targets, the queue's readers), never create their own.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
mmss() { printf '%dm%02ds' $(($1 / 60)) $(($1 % 60)); }
cluster=$(terraform -chdir=infra/dev output -raw eks_cluster_name 2>/dev/null || echo pingboard-dev)

echo "==> [dev-down] Clock check"
bash scripts/check-clock.sh

echo "==> [dev-down] terraform plan -destroy (infra/dev)"
terraform -chdir=infra/dev plan -destroy -input=false -out=tfplan

echo
read -r -p "Destroy everything above? [y/N] " answer
if [ "$answer" != "y" ]; then
  echo "Not destroyed."
  exit 1
fi

start=$SECONDS
echo "==> [dev-down] terraform apply (destroy)"
terraform -chdir=infra/dev apply -input=false tfplan
t_destroy=$((SECONDS - start))

echo "==> [dev-down] kubectl: remove context $cluster"
if grep -qx "$cluster" <<<"$(kubectl config get-contexts -o name)"; then
  kubectl config use-context kind-pingboard >/dev/null 2>&1 || true
  kubectl config delete-context "$cluster"
fi

echo "==> [dev-down] Anything left? (should all be 0)"
# Terraform's state is the main proof. The AWS queries catch what Terraform
# doesn't know about: anything a controller in the cluster could have made.
# (`out=$(aws ...)`: the snap aws CLI sometimes prints nothing to a terminal.)
left=0
count() { # count "what" number
  echo "  $2  $1"
  left=$((left + $2))
}
state=$(terraform -chdir=infra/dev state list | wc -l)
count "resources in the Terraform state" "$state"
out=$(aws eks list-clusters --query 'length(clusters)' --output text)
count "EKS clusters" "$out"
out=$(aws elbv2 describe-load-balancers --query 'length(LoadBalancers)' --output text)
count "load balancers" "$out"
# Instances tagged Project=pingboard: the monitoring box (terminated ones stay
# listed for ~1 hour; not counted).
out=$(aws ec2 describe-instances --filters Name=tag:Project,Values=pingboard \
  Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'length(Reservations[].Instances[])' --output text)
count "EC2 instances" "$out"
out=$(aws ec2 describe-volumes --query 'length(Volumes)' --output text)
count "EBS volumes" "$out"
out=$(aws ec2 describe-vpcs --filters Name=tag:Project,Values=pingboard --query 'length(Vpcs)' --output text)
count "VPCs tagged Project=pingboard" "$out"
out=$(aws rds describe-db-instances --query 'length(DBInstances)' --output text)
count "RDS instances" "$out"
# The checker Lambdas live outside the VPC, one per region (Phase 5). The
# regions are listed here because the Terraform state is already empty.
# A log group Lambda made itself (not Terraform) would survive the destroy.
for region in eu-west-1 us-east-1 ap-southeast-1; do
  # shellcheck disable=SC2016 # backticks are a JMESPath literal, not a shell expansion
  out=$(aws lambda list-functions --region "$region" \
    --query 'length(Functions[?starts_with(FunctionName, `pingboard`)])' --output text)
  count "Lambda functions in $region" "$out"
  out=$(aws logs describe-log-groups --region "$region" \
    --log-group-name-prefix /aws/lambda/pingboard --query 'length(logGroups)' --output text)
  count "Lambda log groups in $region" "$out"
done

echo
echo "==> [dev-down] destroy took $(mmss "$t_destroy")"
if [ "$left" -ne 0 ]; then
  echo "==> [dev-down] Something is still there: check the AWS console or ask." >&2
  exit 1
fi
echo "==> [dev-down] Nothing left. Costs stop here."
