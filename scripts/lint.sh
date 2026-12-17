#!/usr/bin/env bash
# Lint everything: Python (ruff), Dockerfiles (hadolint), shell scripts (shellcheck),
# workflows (actionlint), Terraform (fmt + validate), Helm chart (helm lint + kubeconform),
# Ansible (ansible-lint).
# Needs: ruff and ansible-lint (pip install -r requirements-dev.txt) and Docker.
# Run locally or in CI:  bash scripts/lint.sh
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

# Linter images, pinned like everything else. Running them in Docker means
# nothing to install, locally or on the CI runner.
HADOLINT_IMAGE="hadolint/hadolint:v2.16.0-debian"
SHELLCHECK_IMAGE="koalaman/shellcheck:v0.12.0"
ACTIONLINT_IMAGE="rhysd/actionlint:1.7.12"
TERRAFORM_IMAGE="hashicorp/terraform:1.17.3"
HELM_IMAGE="alpine/helm:4.3.3" # same version as scripts/install-k8s-tools.sh
KUBECONFORM_IMAGE="ghcr.io/yannh/kubeconform:v0.8.0"
KUBERNETES_VERSION="1.37.0" # same as k8s/kind-cluster.yaml (and EKS)

# ruff is the only linter not in Docker: it comes from the project's venv.
if ! command -v ruff >/dev/null; then
  echo "ERROR: ruff not found. Activate the venv first: source .venv/bin/activate" >&2
  exit 1
fi

echo "==> [lint] ruff check (Python lint rules, see ruff.toml)"
ruff check api jobs scripts

echo "==> [lint] ruff format --check (Python formatting; fix with: ruff format api jobs scripts)"
ruff format --check api jobs scripts

echo "==> [lint] hadolint (Dockerfile best practices)"
for dockerfile in api/Dockerfile jobs/Dockerfile; do
  echo "  --> $dockerfile"
  docker run --rm -i "$HADOLINT_IMAGE" hadolint --failure-threshold warning - < "$dockerfile"
done

echo "==> [lint] shellcheck (shell script bugs)"
# Every tracked .sh in the repo, wherever it lives (not just scripts/).
mapfile -t shell_scripts < <(git ls-files '*.sh')
docker run --rm -v "$PWD:/mnt:ro" -w /mnt "$SHELLCHECK_IMAGE" "${shell_scripts[@]}"

echo "==> [lint] actionlint (GitHub Actions workflow files)"
docker run --rm -v "$PWD:/repo:ro" -w /repo "$ACTIONLINT_IMAGE" -color

echo "==> [lint] terraform fmt (formatting; fix with: terraform fmt -recursive infra)"
docker run --rm -v "$PWD:/repo:ro" -w /repo "$TERRAFORM_IMAGE" fmt -check -diff -recursive infra

echo "==> [lint] terraform validate (syntax, types, references; no AWS access needed)"
# Each directory with a versions.tf is a stack. validate needs `init` (downloads
# providers), which writes files: so it runs on a writable copy of infra/ inside
# the container, and -backend=false skips the S3 state (no credentials in CI).
# The rest of the repo is linked in read-only, because stacks may read files
# from it (e.g. infra/dev uploads ../../dashboard/index.html).
for stack in $(git ls-files 'infra/*versions.tf' | xargs -n1 dirname); do
  echo "  --> $stack"
  docker run --rm -v "$PWD:/repo:ro" --entrypoint sh "$TERRAFORM_IMAGE" -c \
    'mkdir /tmp/w && for f in /repo/*; do ln -s "$f" /tmp/w/; done &&
     rm /tmp/w/infra && tar -C /repo -cf - --exclude=.terraform --exclude=tfplan infra | tar -C /tmp/w -xf - &&
     cd "/tmp/w/$1" &&
     terraform init -backend=false -input=false >/dev/null && terraform validate' \
    sh "$stack"
done

echo "==> [lint] Helm chart: helm lint + kubeconform"
# helm in Docker, repo mounted read-only. Helm wants writable cache/config
# folders: point them at /tmp inside the throwaway container.
helm_run() {
  docker run --rm -v "$PWD:/repo:ro" -w /repo \
    -e HELM_CACHE_HOME=/tmp -e HELM_CONFIG_HOME=/tmp -e HELM_DATA_HOME=/tmp \
    "$HELM_IMAGE" "$@"
}
# Three variants, so both sides of every `if` in the templates get checked:
#   kind     = values-kind.yaml + the files kind-deploy.sh passes in
#   eks      = values-eks.yaml + dummies for what eks-deploy.sh looks up
#   defaults = values.yaml only, with dummy required values
CHART=charts/pingboard
KIND_ARGS=(--values "$CHART/values-kind.yaml" --set image.tag=lint
  --set-file elasticmq.config=queue/elasticmq.conf
  --set-file dashboard.indexHtml=dashboard/index.html
  --set-file dashboard.nginxConf=dashboard/nginx.conf
  --set-file target.indexHtml=target/index.html)
EKS_ARGS=(--values "$CHART/values-eks.yaml" --set image.tag=lint
  --set image.registry=registry.example --set config.sqsQueueUrl=https://sqs.example/q
  --set database.host=db.example --set externalSecrets.rdsSecretArn=arn:lint
  --set targetGroupBindings.api=arn:lint-api --set targetGroupBindings.target=arn:lint-target
  --set-file target.indexHtml=target/index.html)
DEFAULT_ARGS=(--set image.tag=lint --set config.sqsQueueUrl=https://sqs.example/q)
# Schemas for custom resources (ExternalSecret, SecretStore) aren't in the
# official Kubernetes set: the community CRDs-catalog has them. "default" =
# the official ones first.
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
for variant in kind eks defaults; do
  case "$variant" in
    kind) args=("${KIND_ARGS[@]}") ;;
    eks) args=("${EKS_ARGS[@]}") ;;
    defaults) args=("${DEFAULT_ARGS[@]}") ;;
  esac
  echo "  --> $variant"
  # helm lint: chart structure, template errors, Helm best practices.
  # --strict: warnings fail too.
  helm_run lint --strict "$CHART" "${args[@]}"
  # kubeconform: renders the chart (helm template = what would be applied,
  # without a cluster) and checks every object against the official Kubernetes
  # schemas of our version. -strict rejects unknown fields, so a typo like
  # `imagePullPolice` or a field at the wrong indentation fails here instead
  # of being silently ignored (or failing only at deploy time).
  # Schemas are downloaded from GitHub on each run (needs internet).
  helm_run template pingboard "$CHART" --namespace pingboard "${args[@]}" |
    docker run --rm -i "$KUBECONFORM_IMAGE" \
      -strict -summary -kubernetes-version "$KUBERNETES_VERSION" \
      -schema-location default -schema-location "$CRD_SCHEMAS" -
done

echo "==> [lint] ansible-lint (Ansible roles and playbooks, profile: production)"
# From ansible/: it reads ansible.cfg and .ansible-lint there.
(cd ansible && ansible-lint)

echo "==> [lint] Done."
