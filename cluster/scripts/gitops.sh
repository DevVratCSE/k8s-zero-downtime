#!/usr/bin/env bash
# Register the Argo CD Application (GitOps mode). Argo CD then deploys the
# chart from the Git repository into the release-probe-gitops namespace.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require kubectl
cluster_exists || die "cluster '${CLUSTER_NAME}' not found; run 'make up' first"
k -n argocd get deploy argocd-server >/dev/null 2>&1 || die "Argo CD not installed (make up ARGOCD=1)"

k apply -f "${REPO_ROOT}/gitops/application.yaml"
log "Application registered. Status:"
k -n argocd get applications.argoproj.io release-probe -o wide || true
