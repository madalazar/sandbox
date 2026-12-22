#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PROFILE="${PROFILE:-ci-4cpu}"

# shellcheck source=../versions.env
source "${IT_DIR}/versions.env"

RUN_DIR="${IT_DIR}/run"
CONFIG_DIR="${RUN_DIR}/config"
HTTPS_CA="${RUN_DIR}/pki/mis/certs/https-ca.crt"
ZOT_CA="${RUN_DIR}/pki/zot/ca.crt"

log() { printf '[it-up] %s\n' "$*"; }
die() { printf '[it-up] ERROR: %s\n' "$*" >&2; exit 1; }

compose_cmd() {
  docker compose \
    --env-file "${IT_DIR}/versions.env" \
    -p "${IT_PROJECT_NAME}" \
    -f "${IT_DIR}/docker-compose.manager.yaml" \
    "$@"
}

check_prereqs() {
  local tool
  for tool in docker jq curl openssl oras; do
    command -v "$tool" >/dev/null 2>&1 || die "Required tool not found on PATH: ${tool}"
  done

  local img
  for img in "${MIS_IMAGE}" "${SYMPHONY_IMAGE}" "${AGENT_IMAGE}" "${COMPOSE_NODE_IMAGE}"; do
    if ! docker image inspect "$img" >/dev/null 2>&1; then
      die "Local image '${img}' not found. Run 'make -C test/integration it-build' first."
    fi
  done
}

render_configs() {
  mkdir -p "${CONFIG_DIR}"

  log "Rendering zot TLS configuration..."
  cat > "${CONFIG_DIR}/zot-config.json" <<'EOF'
{
  "distSpecVersion": "1.1.0",
  "storage": {
    "rootDirectory": "/var/lib/registry"
  },
  "http": {
    "address": "0.0.0.0",
    "port": "8443",
    "tls": {
      "cert": "/certs/zot.crt",
      "key": "/certs/zot.key"
    }
  },
  "log": {
    "level": "info"
  }
}
EOF

  log "Rendering Symphony configuration from ${SYMPHONY_IMAGE} (Redis -> redis:6379)..."
  docker run --rm --entrypoint cat "${SYMPHONY_IMAGE}" /symphony-api-margo.json \
    | jq 'walk(if type == "object" and .type? == "providers.state.redis" and (.config? | type == "object") then .config.host = "redis:6379" else . end)' \
    > "${CONFIG_DIR}/symphony-api-margo.json"

  if grep -q 'localhost:6379' "${CONFIG_DIR}/symphony-api-margo.json"; then
    die "Rendered symphony-api-margo.json still contains localhost:6379"
  fi
}

wait_for_zot() {
  log "Waiting for zot registry on 127.0.0.1:${IT_ZOT_PORT}..."
  local i
  for i in $(seq 1 30); do
    if curl --noproxy '*' --cacert "${ZOT_CA}" -fsS "https://127.0.0.1:${IT_ZOT_PORT}/v2/" >/dev/null 2>&1; then
      log "zot /v2/ is ready."
      return 0
    fi
    sleep 1
  done
  docker logs "${IT_PROJECT_NAME}-zot" >&2 || true
  die "zot failed readiness probe on 127.0.0.1:${IT_ZOT_PORT}"
}

wait_for_symphony() {
  log "Waiting for Symphony NBI (127.0.0.1:${IT_NBI_PORT})..."
  local i code
  for i in $(seq 1 45); do
    code="$(curl --noproxy '*' --cacert "${HTTPS_CA}" -s -o /dev/null -w '%{http_code}' \
      "https://127.0.0.1:${IT_NBI_PORT}/health" 2>/dev/null || true)"
    if [[ "$code" =~ ^[1-5][0-9]{2}$ ]] \
      && curl --noproxy '*' --cacert "${HTTPS_CA}" -fsS \
           "https://127.0.0.1:${IT_NBI_PORT}/v1alpha2/margo/nbi/v1/devices" 2>/dev/null \
           | jq -e 'has("items")' >/dev/null 2>&1; then
      log "Symphony NBI is ready (/health HTTP ${code}, /v1alpha2/margo/nbi/v1/devices HTTP 200)."
      break
    fi
    if (( i == 45 )); then
      docker logs "${IT_PROJECT_NAME}-symphony-api" >&2 || true
      die "Symphony NBI failed readiness probe after 45s"
    fi
    sleep 1
  done

  log "Waiting for Symphony SBI mTLS TCP port (127.0.0.1:${IT_SBI_PORT})..."
  for i in $(seq 1 30); do
    if timeout 2 bash -c "cat < /dev/null > /dev/tcp/127.0.0.1/${IT_SBI_PORT}" 2>/dev/null; then
      log "Symphony SBI TCP port ${IT_SBI_PORT} is listening."
      return 0
    fi
    sleep 1
  done
  docker logs "${IT_PROJECT_NAME}-symphony-api" >&2 || true
  die "Symphony SBI TCP port ${IT_SBI_PORT} never opened"
}

seed_busybox() {
  log "Pre-seeding ${BUSYBOX_IMAGE} into zot (127.0.0.1:${IT_ZOT_PORT}/library/busybox:${BUSYBOX_TAG},latest)..."

  local target_arch
  case "$(uname -m)" in
    x86_64|amd64) target_arch="amd64" ;;
    aarch64|arm64) target_arch="arm64" ;;
    *) die "Unsupported host architecture: $(uname -m)" ;;
  esac

  local merged_no_proxy="127.0.0.1,localhost,harbor.machine"
  if [[ -n "${NO_PROXY:-}" ]]; then
    merged_no_proxy="${NO_PROXY},${merged_no_proxy}"
  fi

  # Prefer copying from local Docker image cache (OCI layout tar from docker save) to avoid repeated Docker Hub pulls.
  if ! docker image inspect "${BUSYBOX_IMAGE}" >/dev/null 2>&1; then
    docker pull --platform "linux/${target_arch}" "${BUSYBOX_IMAGE}"
  fi

  local tmp_dir oci_tar
  tmp_dir="$(mktemp -d)"
  oci_tar="${tmp_dir}/busybox.tar"
  docker save "${BUSYBOX_IMAGE}" -o "${oci_tar}"

  if ! NO_PROXY="${merged_no_proxy}" no_proxy="${merged_no_proxy}" \
    oras cp --from-oci-layout --platform "linux/${target_arch}" --to-ca-file "${ZOT_CA}" \
      "${oci_tar}:${BUSYBOX_TAG}" \
      "127.0.0.1:${IT_ZOT_PORT}/library/busybox:${BUSYBOX_TAG},latest" >/dev/null 2>&1; then
    log "Fallback: seeding ${BUSYBOX_IMAGE} directly via oras cp..."
    NO_PROXY="${merged_no_proxy}" no_proxy="${merged_no_proxy}" \
      oras cp --platform "linux/${target_arch}" --to-ca-file "${ZOT_CA}" \
        "docker.io/library/busybox:${BUSYBOX_TAG}" \
        "127.0.0.1:${IT_ZOT_PORT}/library/busybox:${BUSYBOX_TAG},latest"
  fi
  rm -rf "${tmp_dir}"

  NO_PROXY="${merged_no_proxy}" no_proxy="${merged_no_proxy}" \
    oras manifest fetch --ca-file "${ZOT_CA}" \
      "127.0.0.1:${IT_ZOT_PORT}/library/busybox:${BUSYBOX_TAG}" >/dev/null \
    || die "Failed to verify seeded library/busybox:${BUSYBOX_TAG} in zot"

  log "Pre-seeded library/busybox:${BUSYBOX_TAG} (and :latest) in zot."
}

main() {
  log "Validating Device Profile '${PROFILE}'..."
  bash "${SCRIPT_DIR}/validate-profile.sh" "${IT_DIR}/profile/${PROFILE}"

  check_prereqs
  render_configs

  # Phase 1 PKI + start MIS + Phase 2 SVID minting
  bash "${SCRIPT_DIR}/bootstrap-pki.sh" all

  log "Starting remaining manager stack services (redis, zot, symphony-api)..."
  compose_cmd up -d redis zot symphony-api

  wait_for_zot
  wait_for_symphony
  seed_busybox

  log "Manager stack is UP and healthy on Docker network '${IT_NETWORK_NAME}'."
  log "  MIS        : https://127.0.0.1:${IT_MIS_PORT} (alias: mis.margo.org:9443)"
  log "  Symphony   : NBI https://127.0.0.1:${IT_NBI_PORT}, SBI mTLS 127.0.0.1:${IT_SBI_PORT} (alias: symphony.machine)"
  log "  zot        : https://127.0.0.1:${IT_ZOT_PORT} (alias: harbor.machine:8443)"
}

main "$@"
