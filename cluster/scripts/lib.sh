#!/usr/bin/env bash
# Shared settings and helpers for the cluster scripts. Source, don't execute.
# Every value can be overridden from the environment (or `make VAR=...`).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export REPO_ROOT

CLUSTER_NAME="${CLUSTER_NAME:-k8s-zero-downtime}"
KIND_CONFIG="${KIND_CONFIG:-${REPO_ROOT}/cluster/kind-config.yaml}"
KUBE_CONTEXT="kind-${CLUSTER_NAME}"

NAMESPACE="${NAMESPACE:-release-probe}"
RELEASE="${RELEASE:-release-probe}"
CHART_DIR="${CHART_DIR:-${REPO_ROOT}/charts/release-probe}"
VALUES_FILE="${VALUES_FILE:-${CHART_DIR}/values-dev.yaml}"
IMAGE_REPO="${IMAGE_REPO:-release-probe}"

# Pinned add-on chart versions. Bump deliberately; check release notes first.
INGRESS_NGINX_CHART_VERSION="${INGRESS_NGINX_CHART_VERSION:-4.11.3}"
ARGOCD_CHART_VERSION="${ARGOCD_CHART_VERSION:-7.6.12}"
KUBE_PROM_STACK_CHART_VERSION="${KUBE_PROM_STACK_CHART_VERSION:-65.5.1}"

K6_IMAGE="${K6_IMAGE:-grafana/k6:1.0.0}"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

require() {
  local missing=()
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if ((${#missing[@]})); then
    die "missing required tool(s): ${missing[*]} (see README > Prerequisites)"
  fi
}

require_docker_running() {
  docker info >/dev/null 2>&1 || die "Docker is not running"
}

cluster_exists() {
  # Not a pipe: with pipefail, `grep -q` exiting early can fail the pipeline.
  grep -qx "${CLUSTER_NAME}" < <(kind get clusters 2>/dev/null)
}

# kubectl / helm pinned to this cluster's context so we never touch another one.
k() { kubectl --context "${KUBE_CONTEXT}" "$@"; }
h() { helm --kube-context "${KUBE_CONTEXT}" "$@"; }

short_sha() {
  git -C "${REPO_ROOT}" rev-parse --short HEAD 2>/dev/null || echo "nogit"
}
