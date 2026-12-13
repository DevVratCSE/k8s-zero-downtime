#!/usr/bin/env bash
# Roll back the Helm release to the previous (or a given) revision.
#   ./rollback.sh          # previous revision
#   REVISION=3 ./rollback.sh
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

REVISION="${REVISION:-}"
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-180s}"

require kubectl helm
cluster_exists || die "cluster '${CLUSTER_NAME}' not found"

log "release history before rollback"
h -n "${NAMESPACE}" history "${RELEASE}" --max 5

# `helm rollback` creates a NEW revision with the old manifests, so the
# Deployment performs a normal rolling update back to the old ReplicaSet,
# under the same maxUnavailable=0 / readiness rules as a forward deploy.
log "helm rollback ${RELEASE} ${REVISION:-<previous>}"
# shellcheck disable=SC2086 # REVISION is intentionally optional/unquoted
h -n "${NAMESPACE}" rollback "${RELEASE}" ${REVISION} --wait --timeout "${ROLLOUT_TIMEOUT}"

k -n "${NAMESPACE}" rollout status "deploy/${RELEASE}" --timeout "${ROLLOUT_TIMEOUT}"
log "now serving:"
k -n "${NAMESPACE}" get deploy "${RELEASE}" \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
