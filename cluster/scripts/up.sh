#!/usr/bin/env bash
# Create the kind cluster and install the platform add-ons.
#   PROMETHEUS=1  also install kube-prometheus-stack (adds ~1.5 GB RAM)
#   ARGOCD=0      skip Argo CD
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PROMETHEUS="${PROMETHEUS:-0}"
ARGOCD="${ARGOCD:-1}"

require docker kind kubectl helm
require_docker_running

if cluster_exists; then
  log "kind cluster '${CLUSTER_NAME}' already exists, reusing it"
else
  log "creating kind cluster '${CLUSTER_NAME}' (1 control-plane + 2 workers)"
  kind create cluster --config "${KIND_CONFIG}" --name "${CLUSTER_NAME}" --wait 120s
fi

log "adding helm repositories"
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx --force-update >/dev/null
helm repo add argo https://argoproj.github.io/argo-helm --force-update >/dev/null
if [[ "${PROMETHEUS}" == "1" ]]; then
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update >/dev/null
fi
helm repo update >/dev/null

log "installing ingress-nginx ${INGRESS_NGINX_CHART_VERSION}"
h upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
  --namespace ingress-nginx --create-namespace \
  --version "${INGRESS_NGINX_CHART_VERSION}" \
  --values "${REPO_ROOT}/cluster/ingress-nginx-values.yaml" \
  --wait --timeout 5m

if [[ "${PROMETHEUS}" == "1" ]]; then
  log "installing kube-prometheus-stack ${KUBE_PROM_STACK_CHART_VERSION}"
  h upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
    --namespace monitoring --create-namespace \
    --version "${KUBE_PROM_STACK_CHART_VERSION}" \
    --values "${REPO_ROOT}/cluster/kube-prometheus-stack-values.yaml" \
    --wait --timeout 10m
fi

if [[ "${ARGOCD}" == "1" ]]; then
  log "installing Argo CD ${ARGOCD_CHART_VERSION}"
  h upgrade --install argocd argo/argo-cd \
    --namespace argocd --create-namespace \
    --version "${ARGOCD_CHART_VERSION}" \
    --values "${REPO_ROOT}/cluster/argocd-values.yaml" \
    --wait --timeout 10m
fi

k create namespace "${NAMESPACE}" --dry-run=client -o yaml | k apply -f - >/dev/null

log "cluster ready"
k get nodes -o wide
cat >&2 <<MSG

Next steps:
  make deploy VERSION=v1      # build, load into kind, helm upgrade --install
  curl -s http://localhost/version
MSG
if [[ "${ARGOCD}" == "1" ]]; then
  cat >&2 <<MSG
  Argo CD UI:  kubectl -n argocd port-forward svc/argocd-server 8081:80
  password:    kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
MSG
fi
