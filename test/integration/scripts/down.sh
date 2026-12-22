#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ -d "${IT_DIR}/.bin" ]]; then
  export PATH="${IT_DIR}/.bin:${PATH}"
fi

# shellcheck source=../versions.env
source "${IT_DIR}/versions.env"

log() { printf '[it-down] %s\n' "$*"; }

log "Tearing down Virtual Lane '${IT_PROJECT_NAME}'..."

# 1. Delete k3d cluster first so its containers detach cleanly from the Docker network
if command -v k3d >/dev/null 2>&1; then
  if k3d cluster list -o json 2>/dev/null | jq -e --arg name "${IT_PROJECT_NAME}" '.[]? | select(.name == $name)' >/dev/null 2>&1; then
    log "Deleting k3d cluster '${IT_PROJECT_NAME}'..."
    k3d cluster delete "${IT_PROJECT_NAME}" >/dev/null 2>&1 || true
  fi
fi

# 2. Stop and remove Docker Compose managed resources (ignore errors if already absent)
if [[ -f "${IT_DIR}/docker-compose.manager.yaml" ]]; then
  docker compose \
    --env-file "${IT_DIR}/versions.env" \
    -p "${IT_PROJECT_NAME}" \
    -f "${IT_DIR}/docker-compose.manager.yaml" \
    down -v --remove-orphans >/dev/null 2>&1 || true
fi

# 3. Force-remove any lingering containers belonging to margo-it or k3d-margo-it (e.g. after partial/failed startup)
lingering_containers="$(
  {
    docker ps -aq --filter "label=com.docker.compose.project=${IT_PROJECT_NAME}" 2>/dev/null || true
    docker ps -aq --filter "name=^${IT_PROJECT_NAME}-" 2>/dev/null || true
    docker ps -aq --filter "name=^k3d-${IT_PROJECT_NAME}-" 2>/dev/null || true
    docker ps -aq --filter "label=k3d.cluster=${IT_PROJECT_NAME}" 2>/dev/null || true
  } | sort -u
)"
if [[ -n "$lingering_containers" ]]; then
  log "Removing lingering containers..."
  # shellcheck disable=SC2086
  docker rm -f $lingering_containers >/dev/null 2>&1 || true
fi

# 4. Remove any lingering volumes belonging to margo-it or k3d-margo-it
lingering_volumes="$(
  {
    docker volume ls -q --filter "label=com.docker.compose.project=${IT_PROJECT_NAME}" 2>/dev/null || true
    docker volume ls -q --filter "name=^${IT_PROJECT_NAME}_" 2>/dev/null || true
    docker volume ls -q --filter "name=^k3d-${IT_PROJECT_NAME}-" 2>/dev/null || true
    docker volume ls -q --filter "label=k3d.cluster=${IT_PROJECT_NAME}" 2>/dev/null || true
  } | sort -u
)"
if [[ -n "$lingering_volumes" ]]; then
  log "Removing lingering volumes..."
  # shellcheck disable=SC2086
  docker volume rm -f $lingering_volumes >/dev/null 2>&1 || true
fi

# 5. Remove the margo-it Docker network if it still exists
if docker network inspect "${IT_NETWORK_NAME}" >/dev/null 2>&1; then
  log "Removing Docker network '${IT_NETWORK_NAME}'..."
  docker network rm "${IT_NETWORK_NAME}" >/dev/null 2>&1 || true
fi

# 6. Remove untracked run/ state directory (handle root-owned files from DinD/agent containers)
if [[ -d "${IT_DIR}/run" ]]; then
  log "Removing ${IT_DIR}/run..."
  if ! rm -rf "${IT_DIR}/run" 2>/dev/null; then
    docker run --rm -v "${IT_DIR}/run:/cleanup" "${ALPINE_IMAGE}" sh -c 'rm -rf /cleanup/* /cleanup/.[!.]* /cleanup/..?*' >/dev/null 2>&1 || true
    rm -rf "${IT_DIR}/run"
  fi
fi

log "Teardown complete."
