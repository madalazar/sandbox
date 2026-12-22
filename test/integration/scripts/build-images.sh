#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SANDBOX_DIR="$(cd "${IT_DIR}/../.." && pwd)"
WORKSPACE_ROOT="${WORKSPACE_ROOT:-$(cd "${SANDBOX_DIR}/.." && pwd)}"
SYMPHONY_DIR="${SYMPHONY_DIR:-${WORKSPACE_ROOT}/symphony}"

CALLER_SYMPHONY_REF="${SYMPHONY_REF:-}"

# shellcheck source=../versions.env
source "${IT_DIR}/versions.env"

SYMPHONY_REF="${CALLER_SYMPHONY_REF:-${SYMPHONY_REF:-feature/rt}}"

log() { printf '[it-build] %s\n' "$*"; }
die() { printf '[it-build] ERROR: %s\n' "$*" >&2; exit 1; }

if [[ ! -d "${SYMPHONY_DIR}" ]]; then
  die "Symphony repo not found at SYMPHONY_DIR=${SYMPHONY_DIR} (pass SYMPHONY_DIR=/path/to/symphony)"
fi

SYMPHONY_TMP_DIR=""
cleanup() {
  if [[ -n "${SYMPHONY_TMP_DIR}" && -d "${SYMPHONY_TMP_DIR}" ]]; then
    rm -rf "${SYMPHONY_TMP_DIR}"
  fi
}
trap cleanup EXIT

SYMPHONY_CONTEXT_DIR="${SYMPHONY_DIR}"
if [[ "${SYMPHONY_REF}" != "WORKTREE" ]] && git -C "${SYMPHONY_DIR}" rev-parse --verify --quiet "${SYMPHONY_REF}^{commit}" >/dev/null 2>&1; then
  SYMPHONY_TMP_DIR="$(mktemp -d)"
  log "Extracting Symphony ref '${SYMPHONY_REF}' ($(git -C "${SYMPHONY_DIR}" rev-parse --short "${SYMPHONY_REF}")) via git archive..."
  git -C "${SYMPHONY_DIR}" archive "${SYMPHONY_REF}" | tar -x -C "${SYMPHONY_TMP_DIR}"
  SYMPHONY_CONTEXT_DIR="${SYMPHONY_TMP_DIR}"
elif [[ "${SYMPHONY_REF}" != "WORKTREE" ]]; then
  die "Symphony ref '${SYMPHONY_REF}' not found in ${SYMPHONY_DIR} (set SYMPHONY_REF=WORKTREE to build current working tree)"
fi

if [[ ! -f "${SYMPHONY_CONTEXT_DIR}/api/go.mod" ]]; then
  die "Symphony api/go.mod not found in ${SYMPHONY_CONTEXT_DIR}"
fi

TARGETOS="${TARGETOS:-linux}"
if [[ -z "${TARGETARCH:-}" ]]; then
  case "$(uname -m)" in
    x86_64|amd64) TARGETARCH="amd64" ;;
    aarch64|arm64) TARGETARCH="arm64" ;;
    *) die "Unsupported host architecture: $(uname -m)" ;;
  esac
fi

PROXY_ARGS=()
for var in HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy; do
  if [[ -n "${!var:-}" ]]; then
    PROXY_ARGS+=(--build-arg "${var}=${!var}")
  fi
done

export DOCKER_BUILDKIT=1

log "Using SANDBOX_DIR=${SANDBOX_DIR}"
log "Using SYMPHONY_DIR=${SYMPHONY_DIR}"
log "Target platform: ${TARGETOS}/${TARGETARCH}"

log "Building MIS image (${MIS_IMAGE})..."
docker build \
  --file "${SANDBOX_DIR}/mis/Dockerfile" \
  --build-arg "TARGETOS=${TARGETOS}" \
  --build-arg "TARGETARCH=${TARGETARCH}" \
  "${PROXY_ARGS[@]}" \
  --tag "${MIS_IMAGE}" \
  "${SANDBOX_DIR}"

log "Building device agent image (${AGENT_IMAGE})..."
AGENT_COMMIT="$(git -C "${SANDBOX_DIR}" rev-parse --short HEAD 2>/dev/null || echo dev)"
AGENT_DATE="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
docker build \
  --file "${SANDBOX_DIR}/poc/device/agent/Dockerfile" \
  --build-arg "VERSION=it-local" \
  --build-arg "COMMIT=${AGENT_COMMIT}" \
  --build-arg "DATE=${AGENT_DATE}" \
  --build-arg "TARGETOS=${TARGETOS}" \
  --build-arg "TARGETARCH=${TARGETARCH}" \
  "${PROXY_ARGS[@]}" \
  --tag "${AGENT_IMAGE}" \
  "${SANDBOX_DIR}"

log "Verifying nsenter is present in ${AGENT_IMAGE}..."
docker run --rm --entrypoint sh "${AGENT_IMAGE}" -c 'command -v nsenter >/dev/null' \
  || die "nsenter not found in ${AGENT_IMAGE}"

log "Building compose-node image (${COMPOSE_NODE_IMAGE})..."
docker build \
  --file "${IT_DIR}/Dockerfile.compose-node" \
  --build-arg "GOLANG_IMAGE=${GOLANG_IMAGE}" \
  --build-arg "DIND_IMAGE=${DIND_IMAGE}" \
  --build-arg "TARGETOS=${TARGETOS}" \
  --build-arg "TARGETARCH=${TARGETARCH}" \
  "${PROXY_ARGS[@]}" \
  --tag "${COMPOSE_NODE_IMAGE}" \
  "${IT_DIR}/fakes/pqos"

log "Verifying static fake pqos binary in ${COMPOSE_NODE_IMAGE}..."
docker run --rm --entrypoint sh "${COMPOSE_NODE_IMAGE}" -c 'test -x /usr/local/bin/pqos && command -v pqos >/dev/null' \
  || die "fake pqos binary not found on PATH in ${COMPOSE_NODE_IMAGE}"

log "Building Symphony WFM image (${SYMPHONY_IMAGE}) with BUILDFLAG=azure..."
docker build \
  --file "${IT_DIR}/Dockerfile.symphony" \
  --build-context "sandbox=${SANDBOX_DIR}" \
  --build-context "symphony=${SYMPHONY_CONTEXT_DIR}" \
  --build-arg "GOLANG_IMAGE=${GOLANG_IMAGE}" \
  --build-arg "DEBIAN_RUNTIME_IMAGE=${DEBIAN_RUNTIME_IMAGE}" \
  --build-arg "ORAS_VERSION=${ORAS_VERSION}" \
  --build-arg "HELM_VERSION=${HELM_VERSION}" \
  --build-arg "BUILDFLAG=azure" \
  --build-arg "TARGETOS=${TARGETOS}" \
  --build-arg "TARGETARCH=${TARGETARCH}" \
  "${PROXY_ARGS[@]}" \
  --tag "${SYMPHONY_IMAGE}" \
  "${IT_DIR}"

log "All Virtual Lane images built successfully:"
docker images --format '  {{.Repository}}:{{.Tag}} ({{.Size}})' \
  --filter "reference=${MIS_IMAGE}" \
  --filter "reference=${AGENT_IMAGE}" \
  --filter "reference=${COMPOSE_NODE_IMAGE}" \
  --filter "reference=${SYMPHONY_IMAGE}"
