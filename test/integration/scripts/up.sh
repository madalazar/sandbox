#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PROFILE="${PROFILE:-ci-4cpu}"

# shellcheck source=../versions.env
source "${IT_DIR}/versions.env"

RUN_DIR="${IT_DIR}/run"
CONFIG_DIR="${RUN_DIR}/config"
PROFILE_DIR="${IT_DIR}/profile/${PROFILE}"
COMPOSE_NODE_DIR="${RUN_DIR}/compose-node"
COMPOSE_AGENT_CONFIG_DIR="${COMPOSE_NODE_DIR}/config"
COMPOSE_AGENT_DATA_DIR="${COMPOSE_NODE_DIR}/data"
FAKE_PQOS_DIR="${RUN_DIR}/fake-pqos"
FAKE_PQOS_STATE="${FAKE_PQOS_DIR}/state.json"
ENV_FILE="${RUN_DIR}/env.json"
HTTPS_CA="${RUN_DIR}/pki/mis/certs/https-ca.crt"
ZOT_CA="${RUN_DIR}/pki/zot/ca.crt"
COMPOSE_NODE_CONTAINER="${IT_PROJECT_NAME}-compose-node"
COMPOSE_DOCKER_HOST="tcp://127.0.0.1:${IT_COMPOSE_DOCKER_PORT}"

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

render_compose_agent_config() {
  log "Rendering Compose device agent configuration for profile '${PROFILE}'..."
  mkdir -p \
    "${COMPOSE_AGENT_CONFIG_DIR}/identity" \
    "${COMPOSE_AGENT_CONFIG_DIR}/mis" \
    "${COMPOSE_AGENT_DATA_DIR}" \
    "${COMPOSE_NODE_DIR}/docker-certs.d/harbor.machine:${IT_ZOT_PORT}" \
    "${FAKE_PQOS_DIR}"

  cp "${ZOT_CA}" "${COMPOSE_NODE_DIR}/docker-certs.d/harbor.machine:${IT_ZOT_PORT}/ca.crt"
  chmod 644 "${COMPOSE_NODE_DIR}/docker-certs.d/harbor.machine:${IT_ZOT_PORT}/ca.crt"

  local base_device_id
  base_device_id="$(jq -er '.properties.id' "${PROFILE_DIR}/capabilities.json")"
  COMPOSE_DEVICE_ID="${base_device_id}-compose"

  jq \
    --arg id "${COMPOSE_DEVICE_ID}" \
    '.properties.id = $id | .properties.supportedDeploymentTypes = ["compose"]' \
    "${PROFILE_DIR}/capabilities.json" > "${COMPOSE_AGENT_CONFIG_DIR}/capabilities.json"

  cp "${PROFILE_DIR}/host-topology.json" "${COMPOSE_AGENT_CONFIG_DIR}/host-topology.json"
  cp "${RUN_DIR}/pki/agents/compose/authorized.json" "${COMPOSE_AGENT_CONFIG_DIR}/authorized.json"
  cp "${RUN_DIR}/pki/agents/compose/payload-cert.pem" "${COMPOSE_AGENT_CONFIG_DIR}/identity/payload-cert.pem"
  cp "${RUN_DIR}/pki/agents/compose/payload-key.pem" "${COMPOSE_AGENT_CONFIG_DIR}/identity/payload-key.pem"
  cp "${RUN_DIR}/pki/agents/compose/https-ca.crt" "${COMPOSE_AGENT_CONFIG_DIR}/mis/https-ca.crt"

  cat > "${COMPOSE_AGENT_CONFIG_DIR}/config.yaml" <<'EOF'
logging:
  level: DEBUG
database:
  dataDir: "/var/lib/margo/device-agent/data"
miaf:
  x509:
    certPath: "./config/identity/payload-cert.pem"
    keyPath: "./config/identity/payload-key.pem"
  mis:
    endpoint: "https://mis.margo.org:9443"
    caPath: "./config/mis/https-ca.crt"
    cacheInterval: 60
  authzPath: "./config/authorized.json"
wfm:
  sbiUrl: https://symphony.machine:8084/v1alpha2/margo
stateSeeking:
  # Keep production default (15s) to avoid colliding with Symphony's 500ms
  # delete-before-upsert window in MargoDatabase.UpsertDeploymentBundle.
  interval: 15
runtimes:
  - type: DOCKER
    docker:
      url: unix:///var/run/docker.sock
capabilities:
  readFromFile: ./config/capabilities.json
EOF

  chmod 644 \
    "${COMPOSE_AGENT_CONFIG_DIR}/config.yaml" \
    "${COMPOSE_AGENT_CONFIG_DIR}/capabilities.json" \
    "${COMPOSE_AGENT_CONFIG_DIR}/host-topology.json" \
    "${COMPOSE_AGENT_CONFIG_DIR}/authorized.json" \
    "${COMPOSE_AGENT_CONFIG_DIR}/identity/payload-cert.pem" \
    "${COMPOSE_AGENT_CONFIG_DIR}/identity/payload-key.pem" \
    "${COMPOSE_AGENT_CONFIG_DIR}/mis/https-ca.crt"
}

wait_for_compose_node_dockerd() {
  log "Waiting for inner dockerd in ${COMPOSE_NODE_CONTAINER} (${COMPOSE_DOCKER_HOST})..."
  local i
  for i in $(seq 1 45); do
    if DOCKER_HOST="${COMPOSE_DOCKER_HOST}" docker info >/dev/null 2>&1; then
      log "Inner dockerd is ready on ${COMPOSE_DOCKER_HOST}."
      return 0
    fi
    sleep 1
  done
  docker logs "${COMPOSE_NODE_CONTAINER}" >&2 || true
  die "Inner dockerd in ${COMPOSE_NODE_CONTAINER} failed readiness probe on ${COMPOSE_DOCKER_HOST}"
}

start_compose_device() {
  render_compose_agent_config

  log "Starting ${COMPOSE_NODE_CONTAINER} (Docker-in-Docker)..."
  compose_cmd up -d compose-node
  wait_for_compose_node_dockerd

  log "Updating CA trust store inside ${COMPOSE_NODE_CONTAINER}..."
  docker exec "${COMPOSE_NODE_CONTAINER}" update-ca-certificates >/dev/null

  log "Initializing fake pqos state (${FAKE_PQOS_STATE})..."
  docker exec "${COMPOSE_NODE_CONTAINER}" pqos --iface=os --alloc-reset
  [[ -s "${FAKE_PQOS_STATE}" ]] || die "Fake pqos did not create state file at ${FAKE_PQOS_STATE}"

  log "Loading ${AGENT_IMAGE} into inner dockerd..."
  docker save "${AGENT_IMAGE}" | docker exec -i "${COMPOSE_NODE_CONTAINER}" docker load >/dev/null

  log "Launching unchanged docker-compose/docker-compose.yaml inside ${COMPOSE_NODE_CONTAINER}..."
  docker exec \
    -e "workload_Fleet_Management_Client_IMAGE_REF=${AGENT_IMAGE}" \
    -w /opt/margo-agent \
    "${COMPOSE_NODE_CONTAINER}" \
    docker compose up -d
}

wait_for_compose_device_onboarded() {
  log "Waiting for Compose device '${COMPOSE_DEVICE_ID}' to onboard with Symphony WFM..."

  local expected_isolated expected_shared expected_l3_ki
  expected_isolated="$(jq -er '[.cores[] | select(.type == "isolated")] | length' "${PROFILE_DIR}/host-topology.json")"
  expected_shared="$(jq -er '[.cores[] | select(.type == "shared")] | length' "${PROFILE_DIR}/host-topology.json")"
  expected_l3_ki="$(jq -er '.caches[] | select(.level == "L3") | .size_kb' "${PROFILE_DIR}/host-topology.json")"

  local i devices_json dev_json onboard_state iso_cores shr_cores l3_size l3_excl
  for i in $(seq 1 60); do
    devices_json="$(curl --noproxy '*' --cacert "${HTTPS_CA}" -fsS \
      "https://127.0.0.1:${IT_NBI_PORT}/v1alpha2/margo/nbi/v1/devices" 2>/dev/null || true)"
    if [[ -n "${devices_json}" ]]; then
      dev_json="$(jq -c --arg id "${COMPOSE_DEVICE_ID}" '.items[]? | select(.id == $id)' <<<"${devices_json}" 2>/dev/null || true)"
      if [[ -n "${dev_json}" ]]; then
        onboard_state="$(jq -r '.state.onboard // ""' <<<"${dev_json}")"
        if [[ "${onboard_state}" == "ONBOARDED" ]]; then
          iso_cores="$(jq -r '[.spec.capabilities.properties.cpus[]? | select(.type == "isolated") | .cores] | add // 0' <<<"${dev_json}")"
          shr_cores="$(jq -r '[.spec.capabilities.properties.cpus[]? | select(.type == "shared") | .cores] | add // 0' <<<"${dev_json}")"
          l3_size="$(jq -r '[.spec.capabilities.properties.cache[]? | select(.level == "L3") | .size] | first // ""' <<<"${dev_json}")"
          l3_excl="$(jq -r '[.spec.capabilities.properties.cache[]? | select(.level == "L3") | (.allocationTypes // []) | index("exclusive") != null] | any' <<<"${dev_json}")"

          if [[ "${iso_cores}" == "${expected_isolated}" ]] \
            && [[ "${shr_cores}" == "${expected_shared}" ]] \
            && [[ "${l3_size}" == "${expected_l3_ki}Ki" ]] \
            && [[ "${l3_excl}" == "true" ]]; then
            log "Compose device '${COMPOSE_DEVICE_ID}' is ONBOARDED with ${PROFILE} capabilities (isolated=${iso_cores}, shared=${shr_cores}, L3=${l3_size})."
            return 0
          fi

          die "Compose device '${COMPOSE_DEVICE_ID}' onboarded with mismatched capabilities: isolated=${iso_cores} (want ${expected_isolated}), shared=${shr_cores} (want ${expected_shared}), L3=${l3_size} exclusive=${l3_excl} (want ${expected_l3_ki}Ki)"
        fi
        if [[ "${onboard_state}" == "FAILED" ]]; then
          docker exec "${COMPOSE_NODE_CONTAINER}" docker logs workload-fleet-management-client >&2 || true
          die "Compose device '${COMPOSE_DEVICE_ID}' onboarding transitioned to FAILED"
        fi
      fi
    fi
    sleep 1
  done

  docker exec "${COMPOSE_NODE_CONTAINER}" docker logs workload-fleet-management-client >&2 || true
  die "Timed out waiting for Compose device '${COMPOSE_DEVICE_ID}' to onboard with Symphony WFM"
}

write_env_descriptor() {
  log "Writing Environment Descriptor to ${ENV_FILE}..."
  local isolated_cpus shared_cpus l3_ways way_size_ki max_clos
  isolated_cpus="$(jq -c '[.cores[] | select(.type == "isolated") | .id] | sort' "${PROFILE_DIR}/host-topology.json")"
  shared_cpus="$(jq -c '[.cores[] | select(.type == "shared") | .id] | sort' "${PROFILE_DIR}/host-topology.json")"
  l3_ways="$(jq -er '.caches[] | select(.level == "L3") | .ways' "${PROFILE_DIR}/host-topology.json")"
  way_size_ki="$(jq -er '.caches[] | select(.level == "L3") | .way_size_kb' "${PROFILE_DIR}/host-topology.json")"
  max_clos="$(jq -er '.max_clos' "${PROFILE_DIR}/host-topology.json")"

  jq -n \
    --arg nbiUrl "https://127.0.0.1:${IT_NBI_PORT}" \
    --arg caCert "${HTTPS_CA}" \
    --arg regUrl "127.0.0.1:${IT_ZOT_PORT}" \
    --arg regAlias "harbor.machine:${IT_ZOT_PORT}" \
    --arg regCa "${ZOT_CA}" \
    --arg profName "${PROFILE}" \
    --argjson isolatedCpus "${isolated_cpus}" \
    --argjson sharedCpus "${shared_cpus}" \
    --argjson l3Ways "${l3_ways}" \
    --argjson waySizeKi "${way_size_ki}" \
    --argjson maxClos "${max_clos}" \
    --arg composeId "${COMPOSE_DEVICE_ID}" \
    --arg dockerHost "${COMPOSE_DOCKER_HOST}" \
    --arg fakePqosState "${FAKE_PQOS_STATE}" \
    '{
      nbiUrl: $nbiUrl,
      caCert: $caCert,
      registry: {
        url: $regUrl,
        alias: $regAlias,
        caCert: $regCa
      },
      profile: {
        name: $profName,
        isolatedCpus: $isolatedCpus,
        sharedCpus: $sharedCpus,
        l3Ways: $l3Ways,
        waySizeKi: $waySizeKi,
        maxClos: $maxClos
      },
      devices: {
        compose: {
          id: $composeId,
          dockerHost: $dockerHost,
          fakePqosState: $fakePqosState
        }
      }
    }' > "${ENV_FILE}"
}

main() {
  log "Validating Device Profile '${PROFILE}'..."
  bash "${SCRIPT_DIR}/validate-profile.sh" "${PROFILE_DIR}"

  check_prereqs
  render_configs

  # Phase 1 PKI + start MIS + Phase 2 SVID minting
  bash "${SCRIPT_DIR}/bootstrap-pki.sh" all

  log "Starting remaining manager stack services (redis, zot, symphony-api)..."
  compose_cmd up -d redis zot symphony-api

  wait_for_zot
  wait_for_symphony
  seed_busybox

  start_compose_device
  wait_for_compose_device_onboarded
  write_env_descriptor

  log "Virtual Lane is UP and healthy on Docker network '${IT_NETWORK_NAME}'."
  log "  MIS        : https://127.0.0.1:${IT_MIS_PORT} (alias: mis.margo.org:9443)"
  log "  Symphony   : NBI https://127.0.0.1:${IT_NBI_PORT}, SBI mTLS 127.0.0.1:${IT_SBI_PORT} (alias: symphony.machine)"
  log "  zot        : https://127.0.0.1:${IT_ZOT_PORT} (alias: harbor.machine:8443)"
  log "  Compose    : id=${COMPOSE_DEVICE_ID}, dockerHost=${COMPOSE_DOCKER_HOST}"
  log "  Descriptor : ${ENV_FILE}"
}

main "$@"
