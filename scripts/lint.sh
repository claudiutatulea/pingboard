#!/usr/bin/env bash
# Lint everything: Python (ruff), Dockerfiles (hadolint), shell scripts (shellcheck),
# workflows (actionlint), Terraform (fmt + validate).
# Needs: ruff (pip install -r requirements-dev.txt) and Docker.
# Run locally or in CI:  bash scripts/lint.sh
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

# Linter images, pinned like everything else. Running them in Docker means
# nothing to install, locally or on the CI runner.
HADOLINT_IMAGE="hadolint/hadolint:v2.16.0-debian"
SHELLCHECK_IMAGE="koalaman/shellcheck:v0.12.0"
ACTIONLINT_IMAGE="rhysd/actionlint:1.7.12"
TERRAFORM_IMAGE="hashicorp/terraform:1.17.3"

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

echo "==> [lint] Done."
