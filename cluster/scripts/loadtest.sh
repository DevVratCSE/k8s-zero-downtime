#!/usr/bin/env bash
# Run k6 (in Docker) against the ingress while a rollout happens, and fail
# if a single request fails.
#
#   ./loadtest.sh                       # k6 + `kubectl rollout restart` mid-test
#   ROLLOUT_VERSION=v2 ./loadtest.sh    # k6 + `deploy.sh VERSION=v2` mid-test
#   ROLLOUT=none ./loadtest.sh          # k6 only (start your own `make deploy`)
#
# k6 runs on the `kind` Docker network and talks to the control-plane node,
# where ingress-nginx listens on port 80. This works on Linux and macOS.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

DURATION="${DURATION:-90s}"
RATE="${RATE:-50}"
ROLLOUT="${ROLLOUT:-restart}"           # restart | none
ROLLOUT_VERSION="${ROLLOUT_VERSION:-}"  # if set, deploy this version instead
ROLLOUT_AFTER="${ROLLOUT_AFTER:-15}"    # seconds into the test
BASE_URL="${BASE_URL:-http://${CLUSTER_NAME}-control-plane}"
RESULTS_DIR="${RESULTS_DIR:-${REPO_ROOT}/results}"

require docker kubectl
require_docker_running
cluster_exists || die "cluster '${CLUSTER_NAME}' not found; run 'make up' first"
k -n "${NAMESPACE}" get deploy "${RELEASE}" >/dev/null 2>&1 \
  || die "deployment ${NAMESPACE}/${RELEASE} not found; run 'make deploy VERSION=v1' first"

# Build and load the new image before the measured window. On a laptop,
# `docker build` + `kind load` compete with the cluster for CPU and cause
# timeouts that have nothing to do with the rollout itself.
if [[ -n "${ROLLOUT_VERSION}" ]]; then
  log "preparing ${ROLLOUT_VERSION} before the test (build + kind load)"
  VERSION="${ROLLOUT_VERSION}" BUILD_ONLY=1 "${REPO_ROOT}/cluster/scripts/deploy.sh"
fi

# Versions to count separately in the k6 summary: what is serving now, and
# what the rollout deploys (if anything).
current_version="$(k -n "${NAMESPACE}" get deploy "${RELEASE}" \
  -o jsonpath='{.spec.template.spec.containers[0].image}')"
current_version="${current_version##*:}"
TRACK_VERSIONS="${current_version}${ROLLOUT_VERSION:+,${ROLLOUT_VERSION}}"

mkdir -p "${RESULTS_DIR}"
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
summary="${RESULTS_DIR}/k6-${stamp}.json"

log "starting k6: ${RATE} req/s for ${DURATION} against ${BASE_URL}"
docker run --rm \
  --network kind \
  --user "$(id -u):$(id -g)" \
  -e "BASE_URL=${BASE_URL}" \
  -e "DURATION=${DURATION}" \
  -e "RATE=${RATE}" \
  -e "TRACK_VERSIONS=${TRACK_VERSIONS}" \
  -v "${REPO_ROOT}/k6:/scripts:ro" \
  -v "${RESULTS_DIR}:/results" \
  "${K6_IMAGE}" run --summary-export "/results/$(basename "${summary}")" /scripts/rollout.js &
k6_pid=$!

# shellcheck disable=SC2329  # called via trap below
cleanup() {
  if kill -0 "${k6_pid}" 2>/dev/null; then
    warn "stopping k6"
    kill "${k6_pid}" 2>/dev/null || true
  fi
}
trap cleanup INT TERM

sleep "${ROLLOUT_AFTER}"
rollout_rc=0
if [[ -n "${ROLLOUT_VERSION}" ]]; then
  log "deploying ${ROLLOUT_VERSION} under load"
  VERSION="${ROLLOUT_VERSION}" SKIP_BUILD=1 "${REPO_ROOT}/cluster/scripts/deploy.sh" || rollout_rc=$?
elif [[ "${ROLLOUT}" == "restart" ]]; then
  log "rollout restart under load (replaces every pod)"
  k -n "${NAMESPACE}" rollout restart "deploy/${RELEASE}"
  k -n "${NAMESPACE}" rollout status "deploy/${RELEASE}" --timeout 180s || rollout_rc=$?
else
  log "ROLLOUT=none: trigger your rollout now (e.g. make deploy VERSION=v2)"
fi

k6_rc=0
wait "${k6_pid}" || k6_rc=$?
trap - INT TERM

log "k6 summary written to ${summary}"
if ((rollout_rc != 0)); then
  warn "rollout step failed (exit ${rollout_rc})"
fi
if ((k6_rc != 0)); then
  die "k6 thresholds failed (exit ${k6_rc}): requests failed during the rollout"
fi
log "PASS: zero failed requests during the rollout"
exit "${rollout_rc}"
