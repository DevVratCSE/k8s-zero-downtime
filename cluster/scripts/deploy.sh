#!/usr/bin/env bash
# Build the image for VERSION, load it into kind and roll it out with Helm.
#   VERSION=v2 ./deploy.sh
#   VERSION=v3-bad FORCE_UNREADY=true ./deploy.sh   # simulate a broken release
#   NO_WAIT=1 ...                                   # return immediately (for loadtest)
#   BUILD_ONLY=1 ...                                # build + kind load, no rollout
#   SKIP_BUILD=1 ...                                # roll out an image already loaded
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

VERSION="${VERSION:?set VERSION, e.g. make deploy VERSION=v1}"
FORCE_UNREADY="${FORCE_UNREADY:-false}"
SERVICE_MONITOR="${SERVICE_MONITOR:-auto}"
NO_WAIT="${NO_WAIT:-0}"
BUILD_ONLY="${BUILD_ONLY:-0}"
SKIP_BUILD="${SKIP_BUILD:-0}"
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-180s}"

require docker kind kubectl helm git
require_docker_running
cluster_exists || die "cluster '${CLUSTER_NAME}' not found; run 'make up' first"

[[ "${VERSION}" =~ ^[A-Za-z0-9_.-]{1,128}$ ]] || die "VERSION must be a valid image tag: '${VERSION}'"

sha="$(short_sha)"
image="${IMAGE_REPO}:${VERSION}"

if [[ "${SKIP_BUILD}" == "1" ]]; then
  log "using ${image} already loaded into kind (SKIP_BUILD=1)"
else
  log "building ${image} (sha ${sha})"
  docker build \
    --build-arg "APP_VERSION=${VERSION}" \
    --build-arg "BUILD_SHA=${sha}" \
    --tag "${image}" \
    "${REPO_ROOT}"

  log "loading ${image} into kind"
  kind load docker-image "${image}" --name "${CLUSTER_NAME}"
fi

if [[ "${BUILD_ONLY}" == "1" ]]; then
  log "image ready (BUILD_ONLY=1); not rolling out"
  exit 0
fi

# Enable the ServiceMonitor only when the Prometheus Operator CRD exists.
if [[ "${SERVICE_MONITOR}" == "auto" ]]; then
  if k get crd servicemonitors.monitoring.coreos.com >/dev/null 2>&1; then
    SERVICE_MONITOR=true
  else
    SERVICE_MONITOR=false
  fi
fi

log "helm upgrade --install ${RELEASE} (version ${VERSION}, forceUnready=${FORCE_UNREADY})"
h upgrade --install "${RELEASE}" "${CHART_DIR}" \
  --namespace "${NAMESPACE}" --create-namespace \
  --values "${VALUES_FILE}" \
  --set-string "image.repository=${IMAGE_REPO}" \
  --set-string "image.tag=${VERSION}" \
  --set-string "app.version=${VERSION}" \
  --set-string "app.buildSha=${sha}" \
  --set "app.forceUnready=${FORCE_UNREADY}" \
  --set "serviceMonitor.enabled=${SERVICE_MONITOR}"

if [[ "${NO_WAIT}" == "1" ]]; then
  log "not waiting for rollout (NO_WAIT=1)"
  exit 0
fi

log "waiting for rollout (timeout ${ROLLOUT_TIMEOUT})"
if ! k -n "${NAMESPACE}" rollout status "deploy/${RELEASE}" --timeout "${ROLLOUT_TIMEOUT}"; then
  warn "rollout did not complete. Old pods are still serving (maxUnavailable=0)."
  warn "inspect: kubectl -n ${NAMESPACE} get pods; roll back: make rollback"
  exit 1
fi
h -n "${NAMESPACE}" history "${RELEASE}" --max 5
