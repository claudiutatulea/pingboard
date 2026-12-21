#!/usr/bin/env bash
# The whole dev environment up, with one command: Terraform (VPC, RDS, SQS,
# EKS, ALB, CloudFront, the monitoring box, ...), then the app on EKS, then
# Ansible configures the monitoring box, then the health check.
# Every stage is timed; the summary at the end is what the drills log.
#
#   export GRAFANA_ADMIN_PASSWORD=$(openssl rand -hex 16)   # note it: Grafana login
#   bash scripts/dev-up.sh                     # deploys the images of origin/main
#   IMAGE_TAG=<full git sha> bash scripts/dev-up.sh
#
# COSTS MONEY while up (~$0.30/hour): it asks before applying. Tear down with
# scripts/dev-down.sh. Needs the venv active (the Lambda build uses its pip,
# Ansible comes from it).
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

# Images: what CI built and pushed for the newest commit on main (a branch's
# own commits have no images in ECR until merged).
git fetch --quiet origin main
export IMAGE_TAG="${IMAGE_TAG:-$(git rev-parse origin/main)}"

# SECONDS: a bash variable counting seconds since the script started.
mmss() { printf '%dm%02ds' $(($1 / 60)) $(($1 % 60)); }

# Checked before anything costs money: better to stop here than 15 minutes in.
echo "==> [dev-up] Prerequisites"
grafana_password="${GRAFANA_ADMIN_PASSWORD:-}" # :- = empty if unset (set -u would stop here)
if [ "${#grafana_password}" -lt 12 ]; then
  echo "GRAFANA_ADMIN_PASSWORD must be set (12+ characters), e.g.:" >&2
  # shellcheck disable=SC2016 # printed as a command to copy, not expanded
  echo '  export GRAFANA_ADMIN_PASSWORD=$(openssl rand -hex 16); echo "$GRAFANA_ADMIN_PASSWORD"' >&2
  exit 1
fi
if [ "$(command -v ansible-playbook)" != "$PWD/.venv/bin/ansible-playbook" ]; then
  echo "Activate the venv first: source .venv/bin/activate" >&2
  exit 1
fi

echo "==> [dev-up] Clock check"
bash scripts/check-clock.sh

echo "==> [dev-up] Lambda package (the plan reads it)"
bash scripts/build-lambda.sh

echo "==> [dev-up] terraform plan (infra/dev)"
# A saved plan: exactly what is shown here is what gets applied.
terraform -chdir=infra/dev plan -input=false -out=tfplan

echo
read -r -p "Apply this plan? It creates billable resources (~\$0.30/hour while up). [y/N] " answer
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
echo "==> [dev-up] Monitoring box (Ansible)"
# AWS reuses public IPs: a new box may get an IP an old one had, with a
# different host key. ssh refuses a CHANGED key (that's what a
# man-in-the-middle looks like); forget the old one, accept-new takes the new.
box_ip=$(terraform -chdir=infra/dev output -raw monitoring_public_ip)
ssh-keygen -R "$box_ip" >/dev/null 2>&1 || true
# A failure here still runs the checks and prints the summary. (Inside
# "( ... ) || ..." set -e is off, hence the &&.)
monitoring="ok"
(
  cd ansible &&
    ansible-galaxy collection install -r requirements.yml &&
    ansible-playbook -i inventory/aws_ec2.yml playbooks/monitoring.yml
) || monitoring="FAILED"
t_monitoring=$((SECONDS - start))

start=$SECONDS
echo "==> [dev-up] Health check"
checks="passed"
bash scripts/check-dev.sh || checks="FAILED"
t_check=$((SECONDS - start))

echo
echo "==> [dev-up] Summary"
echo "  apply       $(mmss "$t_apply")"
echo "  deploy      $(mmss "$t_deploy")"
echo "  monitoring  $(mmss "$t_monitoring") ($monitoring)"
echo "  checks      $(mmss "$t_check") ($checks)"
echo "  total       $(mmss $((t_apply + t_deploy + t_monitoring + t_check))) (without the time spent reading the plan)"
echo "  Dashboard: $(terraform -chdir=infra/dev output -raw dashboard_url)"
echo "  Grafana:   $(terraform -chdir=infra/dev output -raw monitoring_tunnel)"
echo "             then http://localhost:3001 (admin / \$GRAFANA_ADMIN_PASSWORD)"
[ "$checks" = "passed" ] && [ "$monitoring" = "ok" ]
