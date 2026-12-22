#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SANDBOX_DIR="$(cd "${IT_DIR}/../.." && pwd)"
PROFILE="${PROFILE:-ci-4cpu}"

# shellcheck source=../versions.env
source "${IT_DIR}/versions.env"
# shellcheck source=./ensure-tools.sh
source "${SCRIPT_DIR}/ensure-tools.sh"

RUN_DIR="${IT_DIR}/run"
CONFIG_DIR="${RUN_DIR}/config"
PROFILE_DIR="${IT_DIR}/profile/${PROFILE}"
COMPOSE_NODE_DIR="${RUN_DIR}/compose-node"
COMPOSE_AGENT_CONFIG_DIR="${COMPOSE_NODE_DIR}/config"
COMPOSE_AGENT_DATA_DIR="${COMPOSE_NODE_DIR}/data"
FAKE_PQOS_DIR="${RUN_DIR}/fake-pqos"
FAKE_PQOS_STATE="${FAKE_PQOS_DIR}/state.json"
K3D_DIR="${RUN_DIR}/k3d"
HELM_HOME_DIR="${RUN_DIR}/helm"
HELM_DEVICE_DIR="${RUN_DIR}/helm-device"
HELM_KUBECONFIG="${HELM_DEVICE_DIR}/kubeconfig.yaml"
HELM_CHART_COPY_DIR="${HELM_DEVICE_DIR}/chart"
HELM_AUTHZ_DIR="${HELM_DEVICE_DIR}/authorized"
HELM_AGENT_RELEASE="workload-fleet-management-client"
HELM_AGENT_NS="default"
HELM_POLICY_NS="kube-system"
HELM_POLICY_NAME="default"
ENV_FILE="${RUN_DIR}/env.json"
HTTPS_CA="${RUN_DIR}/pki/mis/certs/https-ca.crt"
ZOT_CA="${RUN_DIR}/pki/zot/ca.crt"
COMPOSE_NODE_CONTAINER="${IT_PROJECT_NAME}-compose-node"
COMPOSE_DOCKER_HOST="tcp://127.0.0.1:${IT_COMPOSE_DOCKER_PORT}"

log() { printf '[it-up] %s\n' "$*"; }
die() { printf '[it-up] ERROR: %s\n' "$*" >&2; exit 1; }

merged_local_no_proxy() {
  local extra="${1:-}"
  local base="127.0.0.1,localhost,harbor.machine,mis.margo.org,symphony.machine"
  if [[ -n "${extra}" ]]; then
    base="${base},${extra}"
  fi
  if [[ -n "${NO_PROXY:-}" ]]; then
    printf '%s,%s\n' "${NO_PROXY}" "${base}"
  else
    printf '%s\n' "${base}"
  fi
}

k3d_kubectl() {
  local np
  np="$(merged_local_no_proxy)"
  NO_PROXY="${np}" no_proxy="${np}" kubectl --kubeconfig "${HELM_KUBECONFIG}" "$@"
}

it_helm() {
  local np
  np="$(merged_local_no_proxy)"
  KUBECONFIG="${HELM_KUBECONFIG}" \
  HELM_CONFIG_HOME="${HELM_HOME_DIR}/config" \
  HELM_CACHE_HOME="${HELM_HOME_DIR}/cache" \
  HELM_DATA_HOME="${HELM_HOME_DIR}/data" \
  NO_PROXY="${np}" no_proxy="${np}" \
    helm "$@"
}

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

  ensure_it_tools
  for tool in k3d kubectl helm; do
    command -v "$tool" >/dev/null 2>&1 || die "Required tool not found after ensure_it_tools: ${tool}"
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

  # The Compose device agent runs with cap_drop: [ALL] (no CAP_DAC_OVERRIDE),
  # so nsenter -t 1 -- pqos (uid 0) needs world-write permission to atomically
  # create temp state files inside a host-user-owned bind-mounted directory.
  chmod 0777 "${FAKE_PQOS_DIR}"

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

wait_for_device_onboarded() {
  local dev_label="$1"
  local dev_id="$2"

  log "Waiting for ${dev_label} device '${dev_id}' to onboard with Symphony WFM..."

  local expected_isolated expected_shared expected_l3_ki
  expected_isolated="$(jq -er '[.cores[] | select(.type == "isolated")] | length' "${PROFILE_DIR}/host-topology.json")"
  expected_shared="$(jq -er '[.cores[] | select(.type == "shared")] | length' "${PROFILE_DIR}/host-topology.json")"
  expected_l3_ki="$(jq -er '.caches[] | select(.level == "L3") | .size_kb' "${PROFILE_DIR}/host-topology.json")"

  local i devices_json dev_json onboard_state iso_cores shr_cores l3_size l3_excl
  for i in $(seq 1 60); do
    devices_json="$(curl --noproxy '*' --cacert "${HTTPS_CA}" -fsS \
      "https://127.0.0.1:${IT_NBI_PORT}/v1alpha2/margo/nbi/v1/devices" 2>/dev/null || true)"
    if [[ -n "${devices_json}" ]]; then
      dev_json="$(jq -c --arg id "${dev_id}" '.items[]? | select(.id == $id)' <<<"${devices_json}" 2>/dev/null || true)"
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
            log "${dev_label} device '${dev_id}' is ONBOARDED with ${PROFILE} capabilities (isolated=${iso_cores}, shared=${shr_cores}, L3=${l3_size})."
            return 0
          fi

          die "${dev_label} device '${dev_id}' onboarded with mismatched capabilities: isolated=${iso_cores} (want ${expected_isolated}), shared=${shr_cores} (want ${expected_shared}), L3=${l3_size} exclusive=${l3_excl} (want ${expected_l3_ki}Ki)"
        fi
        if [[ "${onboard_state}" == "FAILED" ]]; then
          if [[ "${dev_label}" == "Compose" ]]; then
            docker exec "${COMPOSE_NODE_CONTAINER}" docker logs workload-fleet-management-client >&2 || true
          else
            k3d_kubectl -n "${HELM_AGENT_NS}" logs "deploy/${HELM_AGENT_RELEASE}-deploy" >&2 || true
          fi
          die "${dev_label} device '${dev_id}' onboarding transitioned to FAILED"
        fi
      fi
    fi
    sleep 1
  done

  if [[ "${dev_label}" == "Compose" ]]; then
    docker exec "${COMPOSE_NODE_CONTAINER}" docker logs workload-fleet-management-client >&2 || true
  else
    k3d_kubectl -n "${HELM_AGENT_NS}" logs "deploy/${HELM_AGENT_RELEASE}-deploy" >&2 || true
  fi
  die "Timed out waiting for ${dev_label} device '${dev_id}' to onboard with Symphony WFM"
}

container_ip_on_it_network() {
  local container_name="$1"
  local ip
  ip="$(docker inspect -f "{{(index .NetworkSettings.Networks \"${IT_NETWORK_NAME}\").IPAddress}}" "${container_name}" 2>/dev/null || true)"
  [[ -n "${ip}" ]] || die "Could not determine IP for container '${container_name}' on network '${IT_NETWORK_NAME}'"
  printf '%s\n' "${ip}"
}

create_k3d_cluster() {
  log "Provisioning k3d cluster '${IT_PROJECT_NAME}' on network '${IT_NETWORK_NAME}' (API 127.0.0.1:${IT_K3D_API_PORT})..."

  # Remove any stale cluster with the same name
  if k3d cluster list -o json 2>/dev/null | jq -e --arg name "${IT_PROJECT_NAME}" '.[]? | select(.name == $name)' >/dev/null 2>&1; then
    k3d cluster delete "${IT_PROJECT_NAME}" >/dev/null 2>&1 || true
  fi

  mkdir -p \
    "${K3D_DIR}" \
    "${HELM_HOME_DIR}/config" \
    "${HELM_HOME_DIR}/cache" \
    "${HELM_HOME_DIR}/data" \
    "${HELM_DEVICE_DIR}" \
    "${HELM_AUTHZ_DIR}"

  cp "${RUN_DIR}/pki/agents/helm/authorized.json" "${HELM_AUTHZ_DIR}/authorized.json"
  chmod 644 "${HELM_AUTHZ_DIR}/authorized.json"

  cat > "${K3D_DIR}/config.toml.tmpl" <<'EOF'
{{ template "base" . }}

[plugins."io.containerd.nri.v1.nri"]
  disable = false
  disable_connections = false
  plugin_config_path = "/etc/nri/conf.d"
  plugin_path = "/opt/nri/plugins"
  plugin_registration_timeout = "5s"
  plugin_request_timeout = "2s"
  socket_path = "/var/run/nri/nri.sock"
EOF
  chmod 644 "${K3D_DIR}/config.toml.tmpl"

  local net_subnet node_no_proxy mis_ip symphony_ip zot_ip
  mis_ip="$(container_ip_on_it_network "${IT_PROJECT_NAME}-mis")"
  symphony_ip="$(container_ip_on_it_network "${IT_PROJECT_NAME}-symphony-api")"
  zot_ip="$(container_ip_on_it_network "${IT_PROJECT_NAME}-zot")"

  net_subnet="$(docker network inspect -f '{{(index .IPAM.Config 0).Subnet}}' "${IT_NETWORK_NAME}" 2>/dev/null || true)"
  node_no_proxy="10.42.0.0/16,10.43.0.0/16,.svc,.cluster.local,mis,zot,redis,symphony-api"
  if [[ -n "${net_subnet}" ]]; then
    node_no_proxy="${node_no_proxy},${net_subnet}"
  fi
  node_no_proxy="$(merged_local_no_proxy "${node_no_proxy}")"

  local k3d_cfg="${K3D_DIR}/cluster-config.yaml"
  cat > "${k3d_cfg}" <<EOF
apiVersion: k3d.io/v1alpha5
kind: Simple
metadata:
  name: ${IT_PROJECT_NAME}
servers: 1
agents: 0
image: ${K3S_IMAGE}
network: ${IT_NETWORK_NAME}
kubeAPI:
  host: "127.0.0.1"
  hostIP: "127.0.0.1"
  hostPort: "${IT_K3D_API_PORT}"
hostAliases:
  - ip: "${mis_ip}"
    hostnames:
      - mis.margo.org
  - ip: "${symphony_ip}"
    hostnames:
      - symphony.machine
  - ip: "${zot_ip}"
    hostnames:
      - harbor.machine
volumes:
  - volume: "${ZOT_CA}:/etc/rancher/k3s/harbor-ca.crt"
    nodeFilters:
      - server:0
  - volume: "${K3D_DIR}/config.toml.tmpl:/var/lib/rancher/k3s/agent/etc/containerd/config.toml.tmpl"
    nodeFilters:
      - server:0
  - volume: "${HELM_AUTHZ_DIR}:/var/lib/margo/authorized"
    nodeFilters:
      - server:0
registries:
  config: |
    mirrors:
      "harbor.machine:${IT_ZOT_PORT}":
        endpoint:
          - "https://harbor.machine:${IT_ZOT_PORT}"
    configs:
      "harbor.machine:${IT_ZOT_PORT}":
        tls:
          ca_file: /etc/rancher/k3s/harbor-ca.crt
env:
  - envVar: "NO_PROXY=${node_no_proxy}"
    nodeFilters:
      - server:0
  - envVar: "no_proxy=${node_no_proxy}"
    nodeFilters:
      - server:0
EOF

  local host_http_proxy="${HTTP_PROXY:-${http_proxy:-}}"
  local host_https_proxy="${HTTPS_PROXY:-${https_proxy:-}}"
  if [[ -n "${host_http_proxy}" ]]; then
    cat >> "${k3d_cfg}" <<EOF
  - envVar: "HTTP_PROXY=${host_http_proxy}"
    nodeFilters:
      - server:0
  - envVar: "http_proxy=${host_http_proxy}"
    nodeFilters:
      - server:0
EOF
  fi
  if [[ -n "${host_https_proxy}" ]]; then
    cat >> "${k3d_cfg}" <<EOF
  - envVar: "HTTPS_PROXY=${host_https_proxy}"
    nodeFilters:
      - server:0
  - envVar: "https_proxy=${host_https_proxy}"
    nodeFilters:
      - server:0
EOF
  fi

  cat >> "${k3d_cfg}" <<'EOF'
options:
  k3d:
    wait: true
    timeout: "120s"
    disableLoadbalancer: false
    disableImageVolume: false
  k3s:
    extraArgs:
      - arg: "--disable=traefik"
        nodeFilters:
          - server:0
  kubeconfig:
    updateDefaultKubeconfig: false
    switchCurrentContext: false
EOF

  local np
  np="$(merged_local_no_proxy)"
  NO_PROXY="${np}" no_proxy="${np}" k3d cluster create --config "${k3d_cfg}"

  NO_PROXY="${np}" no_proxy="${np}" k3d kubeconfig get "${IT_PROJECT_NAME}" > "${HELM_KUBECONFIG}"
  chmod 600 "${HELM_KUBECONFIG}"

  log "Waiting for Kubernetes node Ready and containerd NRI socket..."
  local i
  for i in $(seq 1 60); do
    if k3d_kubectl get nodes --no-headers 2>/dev/null | grep -q ' Ready '; then
      break
    fi
    (( i < 60 )) || die "k3d node did not become Ready within 60s"
    sleep 1
  done

  for i in $(seq 1 30); do
    if docker exec "k3d-${IT_PROJECT_NAME}-server-0" test -S /var/run/nri/nri.sock 2>/dev/null; then
      log "containerd NRI socket /var/run/nri/nri.sock is active."
      break
    fi
    if (( i == 30 )); then
      docker exec "k3d-${IT_PROJECT_NAME}-server-0" cat /var/lib/rancher/k3s/agent/etc/containerd/config.toml >&2 || true
      die "containerd NRI socket /var/run/nri/nri.sock not found in k3d node"
    fi
    sleep 1
  done

  log "Importing ${AGENT_IMAGE} into k3d cluster '${IT_PROJECT_NAME}'..."
  NO_PROXY="${np}" no_proxy="${np}" k3d image import -c "${IT_PROJECT_NAME}" "${AGENT_IMAGE}" >/dev/null
}

configure_coredns_aliases() {
  local mis_ip symphony_ip zot_ip
  mis_ip="$(container_ip_on_it_network "${IT_PROJECT_NAME}-mis")"
  symphony_ip="$(container_ip_on_it_network "${IT_PROJECT_NAME}-symphony-api")"
  zot_ip="$(container_ip_on_it_network "${IT_PROJECT_NAME}-zot")"

  log "Waiting for CoreDNS deployment in kube-system..."
  local i
  for i in $(seq 1 90); do
    if k3d_kubectl -n kube-system get deploy coredns >/dev/null 2>&1; then
      break
    fi
    (( i < 90 )) || die "Timed out waiting for deploy/coredns to appear in kube-system"
    sleep 1
  done

  k3d_kubectl -n kube-system rollout status deploy/coredns --timeout=120s

  local node_hosts cleaned_hosts updated_hosts
  node_hosts="$(k3d_kubectl -n kube-system get cm coredns -o jsonpath='{.data.NodeHosts}' 2>/dev/null || true)"
  cleaned_hosts="$(printf '%s\n' "${node_hosts}" \
    | grep -Ev '(^|[[:space:]])(mis\.margo\.org|symphony\.machine|harbor\.machine)([[:space:]]|$)' \
    | sed '/^[[:space:]]*$/d' || true)"

  if [[ -n "${cleaned_hosts}" ]]; then
    updated_hosts="$(printf '%s\n%s mis.margo.org\n%s symphony.machine\n%s harbor.machine\n' \
      "${cleaned_hosts}" "${mis_ip}" "${symphony_ip}" "${zot_ip}")"
  else
    updated_hosts="$(printf '%s mis.margo.org\n%s symphony.machine\n%s harbor.machine\n' \
      "${mis_ip}" "${symphony_ip}" "${zot_ip}")"
  fi

  if [[ "${node_hosts}" != "${updated_hosts}" ]]; then
    log "Patching CoreDNS NodeHosts with Margo host aliases (mis.margo.org=${mis_ip}, symphony.machine=${symphony_ip}, harbor.machine=${zot_ip})..."
    k3d_kubectl -n kube-system patch cm coredns --type merge \
      -p "$(jq -nc --arg nh "${updated_hosts}" '{data: {NodeHosts: $nh}}')" >/dev/null
    k3d_kubectl -n kube-system rollout restart deploy/coredns >/dev/null
    k3d_kubectl -n kube-system rollout status deploy/coredns --timeout=120s
  fi

  log "CoreDNS rollout complete with Margo host aliases (mis=${mis_ip}, symphony=${symphony_ip}, harbor=${zot_ip})."
}

install_nri_balloons() {
  log "Installing NRI balloons chart (${NRI_BALLOONS_CHART} ${NRI_BALLOONS_CHART_VERSION} from ${NRI_BALLOONS_REPO}) with ${PROFILE} values..."
  local -a helm_args=(
    upgrade --install nri-resource-policy-balloons "${NRI_BALLOONS_CHART}"
    --version "${NRI_BALLOONS_CHART_VERSION}"
    --namespace "${HELM_POLICY_NS}"
    -f "${PROFILE_DIR}/nri-balloons-values.yaml"
    --wait --timeout 180s
  )
  if [[ -n "${NRI_BALLOONS_REPO:-}" && "${NRI_BALLOONS_CHART}" != oci://* ]]; then
    helm_args+=(--repo "${NRI_BALLOONS_REPO}")
  fi
  it_helm "${helm_args[@]}"

  log "Waiting for NRI balloons plugin pod to log '<= Synchronize'..."
  local i nri_pod
  for i in $(seq 1 90); do
    nri_pod="$(k3d_kubectl -n "${HELM_POLICY_NS}" get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
      | grep -m1 'nri-resource-policy-balloons' || true)"
    if [[ -n "${nri_pod}" ]] \
      && k3d_kubectl -n "${HELM_POLICY_NS}" logs "${nri_pod}" 2>/dev/null | grep -q '<= Synchronize'; then
      log "NRI balloons plugin '${nri_pod}' synchronized with containerd."
      break
    fi
    if (( i == 90 )); then
      if [[ -n "${nri_pod}" ]]; then
        k3d_kubectl -n "${HELM_POLICY_NS}" logs "${nri_pod}" >&2 || true
      fi
      die "Timed out waiting for '<= Synchronize' in nri-resource-policy-balloons logs"
    fi
    sleep 1
  done

  k3d_kubectl -n "${HELM_POLICY_NS}" get "balloonspolicies.config.nri/${HELM_POLICY_NAME}" >/dev/null 2>&1 \
    || die "BalloonsPolicy ${HELM_POLICY_NS}/${HELM_POLICY_NAME} not found after NRI balloons install"
}

install_helm_device_agent() {
  log "Rendering copy of helmchart/ into ${HELM_CHART_COPY_DIR} for profile '${PROFILE}'..."
  rm -rf "${HELM_CHART_COPY_DIR}"
  cp -R "${SANDBOX_DIR}/helmchart" "${HELM_CHART_COPY_DIR}"

  local base_device_id
  base_device_id="$(jq -er '.properties.id' "${PROFILE_DIR}/capabilities.json")"
  HELM_DEVICE_ID="${base_device_id}-helm"

  jq \
    --arg id "${HELM_DEVICE_ID}" \
    '.properties.id = $id | .properties.supportedDeploymentTypes = ["helm"]' \
    "${PROFILE_DIR}/capabilities.json" > "${HELM_CHART_COPY_DIR}/config/capabilities.json"

  cp "${PROFILE_DIR}/host-topology.json" "${HELM_CHART_COPY_DIR}/config/host-topology.json"

  cat > "${HELM_CHART_COPY_DIR}/config/config.yaml" <<'EOF'
logging:
  level: DEBUG
database:
  dataDir: "/data"
miaf:
  x509:
    certPath: "./config/identity/payload-cert.pem"
    keyPath: "./config/identity/payload-key.pem"
  mis:
    endpoint: "https://mis.margo.org:9443"
    caPath: "./config/mis/https-ca.crt"
    cacheInterval: 60
  authzPath: "/authorized/authorized.json"
wfm:
  sbiUrl: https://symphony.machine:8084/v1alpha2/margo
stateSeeking:
  # Keep production default (15s) to avoid colliding with Symphony's 500ms
  # delete-before-upsert window in MargoDatabase.UpsertDeploymentBundle.
  interval: 15
runtimes:
  - type: KUBERNETES
    kubernetes:
      kubeconfigPath: ""
capabilities:
  readFromFile: ./config/capabilities.json
EOF

  local secret_name="${HELM_AGENT_RELEASE}-certs"
  log "Creating agent certificate Secret '${secret_name}' in namespace '${HELM_AGENT_NS}'..."
  k3d_kubectl -n "${HELM_AGENT_NS}" create secret generic "${secret_name}" \
    --from-file=harbor.crt="${ZOT_CA}" \
    --from-file=https-ca.crt="${RUN_DIR}/pki/agents/helm/https-ca.crt" \
    --from-file=payload-cert.pem="${RUN_DIR}/pki/agents/helm/payload-cert.pem" \
    --from-file=payload-key.pem="${RUN_DIR}/pki/agents/helm/payload-key.pem" \
    --dry-run=client -o yaml | k3d_kubectl apply -f - >/dev/null

  local agent_repo="${AGENT_IMAGE%:*}"
  local agent_tag="${AGENT_IMAGE##*:}"

  log "Installing Helm device agent release '${HELM_AGENT_RELEASE}' from rendered chart copy..."
  it_helm upgrade --install "${HELM_AGENT_RELEASE}" "${HELM_CHART_COPY_DIR}" \
    --namespace "${HELM_AGENT_NS}" \
    --set "image.repository=${agent_repo}" \
    --set "image.tag=${agent_tag}" \
    --set "image.pullPolicy=Never" \
    --set "secrets.create=false" \
    --set "secrets.existingSecret=${secret_name}" \
    --set "persistence.enabled=true" \
    --set "persistence.size=1Gi" \
    --set "authorizedFileDirectory.hostPath=/var/lib/margo/authorized" \
    --set "authorizedFileDirectory.type=Directory" \
    --wait --timeout 180s

  k3d_kubectl -n "${HELM_AGENT_NS}" rollout status "deploy/${HELM_AGENT_RELEASE}-deploy" --timeout=120s

  log "Verifying in-pod DNS resolution to mis.margo.org, symphony.machine, and harbor.machine..."
  local host resolved
  for host in mis.margo.org symphony.machine harbor.machine; do
    resolved="$(k3d_kubectl -n "${HELM_AGENT_NS}" exec "deploy/${HELM_AGENT_RELEASE}-deploy" -- getent hosts "${host}" 2>/dev/null || true)"
    [[ -n "${resolved}" ]] \
      || die "In-pod DNS resolution failed for '${host}' inside ${HELM_AGENT_RELEASE}-deploy"
    log "  DNS OK: ${resolved}"
  done
}

detect_helm_enforce_cpuset() {
  if docker exec "k3d-${IT_PROJECT_NAME}-server-0" sh -c '
    grep -qw cpuset /sys/fs/cgroup/cgroup.controllers 2>/dev/null && (
      grep -qw cpuset /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null ||
      grep -qw cpuset /sys/fs/cgroup/kubepods/cgroup.controllers 2>/dev/null ||
      grep -qw cpuset /sys/fs/cgroup/kubepods.slice/cgroup.controllers 2>/dev/null
    )
  '; then
    HELM_ENFORCE_CPUSET=true
  else
    HELM_ENFORCE_CPUSET=false
  fi
}

start_helm_device() {
  create_k3d_cluster
  configure_coredns_aliases
  install_nri_balloons
  install_helm_device_agent
  detect_helm_enforce_cpuset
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
    --arg helmId "${HELM_DEVICE_ID}" \
    --arg helmKubeconfig "${HELM_KUBECONFIG}" \
    --arg helmPolicyNs "${HELM_POLICY_NS}" \
    --arg helmPolicyName "${HELM_POLICY_NAME}" \
    --argjson helmEnforceCpuset "${HELM_ENFORCE_CPUSET}" \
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
        },
        helm: {
          id: $helmId,
          kubeconfig: $helmKubeconfig,
          policyNamespace: $helmPolicyNs,
          policyName: $helmPolicyName,
          enforceCpuset: $helmEnforceCpuset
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
  wait_for_device_onboarded "Compose" "${COMPOSE_DEVICE_ID}"

  start_helm_device
  wait_for_device_onboarded "Helm" "${HELM_DEVICE_ID}"

  write_env_descriptor

  log "Virtual Lane is UP and healthy on Docker network '${IT_NETWORK_NAME}'."
  log "  MIS        : https://127.0.0.1:${IT_MIS_PORT} (alias: mis.margo.org:9443)"
  log "  Symphony   : NBI https://127.0.0.1:${IT_NBI_PORT}, SBI mTLS 127.0.0.1:${IT_SBI_PORT} (alias: symphony.machine)"
  log "  zot        : https://127.0.0.1:${IT_ZOT_PORT} (alias: harbor.machine:8443)"
  log "  Compose    : id=${COMPOSE_DEVICE_ID}, dockerHost=${COMPOSE_DOCKER_HOST}"
  log "  Helm       : id=${HELM_DEVICE_ID}, kubeconfig=${HELM_KUBECONFIG}, enforceCpuset=${HELM_ENFORCE_CPUSET}"
  log "  Descriptor : ${ENV_FILE}"
}

main "$@"
