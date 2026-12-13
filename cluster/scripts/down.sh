#!/usr/bin/env bash
# Delete the kind cluster (and everything in it).
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require kind
if cluster_exists; then
  log "deleting kind cluster '${CLUSTER_NAME}'"
  kind delete cluster --name "${CLUSTER_NAME}"
else
  log "cluster '${CLUSTER_NAME}' does not exist; nothing to do"
fi
