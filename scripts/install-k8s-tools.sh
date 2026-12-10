#!/usr/bin/env bash
# Install pinned versions of the Kubernetes tools into ~/.local/bin (no sudo).
# Every download is checked against the SHA-256 checksum its project publishes:
# a corrupted or tampered file is refused instead of installed.
#
#   bash scripts/install-k8s-tools.sh
#   INSTALL_DIR=/somewhere/else bash scripts/install-k8s-tools.sh
#
# kubectl: the client for ANY Kubernetes cluster (kind now, EKS later).
#          Kept within one minor version of the clusters (here: 1.37 everywhere).
# kind:    "Kubernetes IN Docker": a real cluster whose nodes are containers.
# helm:    package manager for Kubernetes (charts = templated YAML), step 3.
set -euo pipefail

KUBECTL_VERSION="v1.37.4"
KIND_VERSION="v0.33.0"
HELM_VERSION="v4.3.3"

INSTALL_DIR="${INSTALL_DIR:-$HOME/.local/bin}"
mkdir -p "$INSTALL_DIR"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

# fetch URL FILE: download, failing on HTTP errors (-f) and following redirects (-L).
fetch() { curl -fsSL -o "$2" "$1"; }
# verify EXPECTED_SHA FILE: sha256sum -c reads "<hash>  <file>" lines.
verify() { echo "$1  $2" | sha256sum -c --quiet -; }

echo "==> [install-k8s-tools] kubectl $KUBECTL_VERSION"
base="https://dl.k8s.io/release/$KUBECTL_VERSION/bin/linux/amd64"
fetch "$base/kubectl" kubectl
verify "$(curl -fsSL "$base/kubectl.sha256")" kubectl
install -m 0755 kubectl "$INSTALL_DIR/kubectl"

echo "==> [install-k8s-tools] kind $KIND_VERSION"
base="https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION"
fetch "$base/kind-linux-amd64" kind
verify "$(curl -fsSL "$base/kind-linux-amd64.sha256sum" | cut -d' ' -f1)" kind
install -m 0755 kind "$INSTALL_DIR/kind"

echo "==> [install-k8s-tools] helm $HELM_VERSION"
tarball="helm-$HELM_VERSION-linux-amd64.tar.gz"
fetch "https://get.helm.sh/$tarball" "$tarball"
verify "$(curl -fsSL "https://get.helm.sh/$tarball.sha256sum" | cut -d' ' -f1)" "$tarball"
tar -xzf "$tarball" linux-amd64/helm
install -m 0755 linux-amd64/helm "$INSTALL_DIR/helm"

echo "==> [install-k8s-tools] Installed in $INSTALL_DIR:"
"$INSTALL_DIR/kubectl" version --client | head -1
"$INSTALL_DIR/kind" version
"$INSTALL_DIR/helm" version --short
