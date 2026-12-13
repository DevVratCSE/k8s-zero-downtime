#!/usr/bin/env bash
# atomic-deploy.sh - classic "releases + current symlink" deploy for one Linux host.
#
# Layout under $BASE_DIR (default /srv/app):
#
#   releases/
#     20260110T101500Z/      <- one directory per deploy, never modified after
#     20260112T093000Z/
#   shared/                  <- state that survives deploys (.env, uploads, logs)
#   current -> releases/20260112T093000Z     <- what the service runs
#
# Usage:
#   atomic-deploy.sh deploy  <artifact.tar.gz>   # unpack, switch, health-check, auto-rollback
#   atomic-deploy.sh rollback [release-name]     # repoint to previous (or named) release
#   atomic-deploy.sh list                        # show releases, mark the live one
#
# Configuration (environment variables):
#   BASE_DIR       root of the layout above                (default /srv/app)
#   KEEP_RELEASES  how many old releases to keep           (default 5)
#   RELOAD_CMD     command that makes the service pick up the new `current`
#                  (default: systemctl reload app.service)
#                  Graceful reload (e.g. gunicorn/uwsgi HUP, nginx reload) is
#                  what makes this zero-downtime; a plain restart is not.
#   HEALTH_URL     URL that must return 2xx after the switch
#                  (default http://127.0.0.1:8080/readyz)
#   HEALTH_TRIES   attempts before declaring the release bad (default 15)
#   HEALTH_DELAY   seconds between attempts                 (default 2)
#
# Requires Linux with GNU coreutils (for `mv -T`), curl, tar and flock.
# This is a generic teaching example: review and adapt before real use.

set -euo pipefail

BASE_DIR="${BASE_DIR:-/srv/app}"
KEEP_RELEASES="${KEEP_RELEASES:-5}"
RELOAD_CMD="${RELOAD_CMD:-systemctl reload app.service}"
HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:8080/readyz}"
HEALTH_TRIES="${HEALTH_TRIES:-15}"
HEALTH_DELAY="${HEALTH_DELAY:-2}"

RELEASES_DIR="${BASE_DIR}/releases"
SHARED_DIR="${BASE_DIR}/shared"
CURRENT_LINK="${BASE_DIR}/current"
LOCK_FILE="${BASE_DIR}/.deploy.lock"

log() { printf '%s [deploy] %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

usage() {
  sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
}

# ---------------------------------------------------------------- helpers

# Take an exclusive lock so two deploys can never interleave.
acquire_lock() {
  mkdir -p "${BASE_DIR}"
  exec 9>"${LOCK_FILE}"
  flock -n 9 || die "another deploy is running (lock: ${LOCK_FILE})"
}

# Name of the release `current` points to, or empty if none.
live_release() {
  if [[ -L "${CURRENT_LINK}" ]]; then
    basename "$(readlink "${CURRENT_LINK}")"
  fi
}

# Releases sorted oldest -> newest (names are UTC timestamps, so lexical = chronological).
all_releases() {
  find "${RELEASES_DIR}" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort
}

# The newest release that is older than the live one.
previous_release() {
  local live prev=""
  live="$(live_release)"
  while IFS= read -r rel; do
    [[ "${rel}" == "${live}" ]] && break
    prev="${rel}"
  done < <(all_releases)
  printf '%s' "${prev}"
}

# Atomically point `current` at a release.
#
# `ln -sfn` is NOT atomic: it unlinks the old link and then creates the new
# one, so for a moment `current` does not exist. Instead, build the new link
# under a temporary name and rename(2) it over the old one; rename is atomic
# on the same filesystem, so readers see either the old or the new target.
switch_to() {
  local release="$1"
  local tmp_link="${BASE_DIR}/.current.tmp.$$"
  [[ -d "${RELEASES_DIR}/${release}" ]] || die "no such release: ${release}"
  ln -s "releases/${release}" "${tmp_link}"   # relative target: survives moving BASE_DIR
  mv -T "${tmp_link}" "${CURRENT_LINK}"       # -T: replace the link itself, don't descend into it
  log "current -> releases/${release}"
}

reload_service() {
  log "reloading service: ${RELOAD_CMD}"
  # RELOAD_CMD is operator-provided configuration; word-splitting is intended.
  # shellcheck disable=SC2086
  ${RELOAD_CMD}
}

healthy() {
  local i
  for ((i = 1; i <= HEALTH_TRIES; i++)); do
    if curl -fsS --max-time 2 -o /dev/null "${HEALTH_URL}"; then
      log "health check passed (${HEALTH_URL}, attempt ${i})"
      return 0
    fi
    log "health check attempt ${i}/${HEALTH_TRIES} failed; retrying in ${HEALTH_DELAY}s"
    sleep "${HEALTH_DELAY}"
  done
  return 1
}

prune_old_releases() {
  local live count
  local -a releases=()
  live="$(live_release)"
  while IFS= read -r rel; do releases+=("${rel}"); done < <(all_releases)
  count="${#releases[@]}"
  local i
  for ((i = 0; i < count - KEEP_RELEASES; i++)); do
    # Never delete the live release, whatever its age (e.g. after a rollback).
    [[ "${releases[i]}" == "${live}" ]] && continue
    log "pruning old release ${releases[i]}"
    rm -rf -- "${RELEASES_DIR:?}/${releases[i]}"
  done
}

# ---------------------------------------------------------------- commands

cmd_deploy() {
  local artifact="${1:-}"
  [[ -f "${artifact}" ]] || die "artifact not found: ${artifact:-<none>}"
  acquire_lock

  local release previous new_dir
  release="$(date -u +%Y%m%dT%H%M%SZ)"
  previous="$(live_release)"
  new_dir="${RELEASES_DIR}/${release}"
  [[ -e "${new_dir}" ]] && die "release ${release} already exists"

  # 1. Prepare the new release completely BEFORE touching `current`.
  #    Any failure here leaves production untouched.
  log "preparing release ${release} from ${artifact}"
  mkdir -p "${new_dir}" "${SHARED_DIR}"
  tar -xzf "${artifact}" -C "${new_dir}"
  # Link shared, persistent state into the release.
  [[ -e "${SHARED_DIR}/.env" ]] && ln -sfn "${SHARED_DIR}/.env" "${new_dir}/.env"
  # Hook for build steps (dependency install, asset build, migrations that are
  # backward compatible with the previous release!) - add yours here.

  # 2. The switch: one atomic rename.
  switch_to "${release}"
  reload_service

  # 3. Verify. On failure, put the previous release back.
  if healthy; then
    log "deploy ${release} OK (previous: ${previous:-none})"
    prune_old_releases
    return 0
  fi

  log "deploy ${release} FAILED health checks"
  if [[ -n "${previous}" ]]; then
    log "auto-rollback to ${previous}"
    switch_to "${previous}"
    reload_service
    healthy || die "previous release ${previous} is ALSO unhealthy - manual intervention needed"
  fi
  die "release ${release} rolled back; it is kept in ${new_dir} for debugging"
}

cmd_rollback() {
  local target="${1:-}"
  acquire_lock
  [[ -n "${target}" ]] || target="$(previous_release)"
  [[ -n "${target}" ]] || die "no previous release to roll back to"
  log "rolling back from $(live_release) to ${target}"
  switch_to "${target}"
  reload_service
  healthy || die "release ${target} is unhealthy after rollback"
  log "rollback OK"
}

cmd_list() {
  local live
  live="$(live_release)"
  while IFS= read -r rel; do
    if [[ "${rel}" == "${live}" ]]; then
      printf '* %s (current)\n' "${rel}"
    else
      printf '  %s\n' "${rel}"
    fi
  done < <(all_releases)
}

main() {
  local cmd="${1:-}"
  shift || true
  case "${cmd}" in
    deploy) cmd_deploy "$@" ;;
    rollback) cmd_rollback "$@" ;;
    list) cmd_list ;;
    *) usage ;;
  esac
}

main "$@"
