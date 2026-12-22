#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ -d "${IT_DIR}/.bin" ]]; then
  export PATH="${IT_DIR}/.bin:${PATH}"
fi

# shellcheck source=../versions.env
source "${IT_DIR}/versions.env"

RUN_DIR="${IT_DIR}/run"
ARTIFACTS_DIR="${RUN_DIR}/artifacts"
COMPOSE_NODE_CONTAINER="${IT_PROJECT_NAME}-compose-node"
HELM_KUBECONFIG="${RUN_DIR}/helm-device/kubeconfig.yaml"
ENV_FILE="${RUN_DIR}/env.json"

log() { printf '[it-logs] %s\n' "$*"; }

mkdir -p "${RUN_DIR}"
if [[ -d "${ARTIFACTS_DIR}" ]]; then
  if ! rm -rf "${ARTIFACTS_DIR}" 2>/dev/null; then
    docker run --rm -v "${ARTIFACTS_DIR}:/cleanup" "${ALPINE_IMAGE}" sh -c 'rm -rf /cleanup/* /cleanup/.[!.]* /cleanup/..?*' >/dev/null 2>&1 || true
    rm -rf "${ARTIFACTS_DIR}" || true
  fi
fi
mkdir -p "${ARTIFACTS_DIR}/compose-agent-db" "${ARTIFACTS_DIR}/helm-agent-db"

log "Collecting Virtual Lane diagnostics into ${ARTIFACTS_DIR}..."

# 1. Outer Docker container status (including k3d cluster containers)
docker ps -a \
  --filter "name=^${IT_PROJECT_NAME}-" \
  --filter "name=^k3d-${IT_PROJECT_NAME}-" \
  --no-trunc > "${ARTIFACTS_DIR}/outer-ps.txt" 2>&1 || true

# 2. Manager stack and compose-node container logs
for svc in mis symphony-api zot redis compose-node; do
  cname="${IT_PROJECT_NAME}-${svc}"
  if docker container inspect "${cname}" >/dev/null 2>&1; then
    docker logs --timestamps "${cname}" > "${ARTIFACTS_DIR}/${svc}.log" 2>&1 || true
  fi
done

# 3. Compose device inner Docker status & agent logs
if docker container inspect "${COMPOSE_NODE_CONTAINER}" >/dev/null 2>&1; then
  docker exec "${COMPOSE_NODE_CONTAINER}" docker ps -a --no-trunc \
    > "${ARTIFACTS_DIR}/compose-inner-ps.txt" 2>&1 || true
  docker exec "${COMPOSE_NODE_CONTAINER}" docker logs --timestamps workload-fleet-management-client \
    > "${ARTIFACTS_DIR}/compose-agent.log" 2>&1 || true

  # Collect agent DB listing and files (explicitly excluding any key/pem files)
  docker exec "${COMPOSE_NODE_CONTAINER}" sh -c 'ls -laR /opt/margo-agent/data' \
    > "${ARTIFACTS_DIR}/compose-agent-db-files.txt" 2>&1 || true
  docker exec "${COMPOSE_NODE_CONTAINER}" sh -c \
    'cd /opt/margo-agent/data && tar --exclude="*.key" --exclude="*-key.pem" --exclude="*_key.pem" --exclude="*.pem" -cf - .' \
    2>/dev/null | tar -xf - -C "${ARTIFACTS_DIR}/compose-agent-db" 2>/dev/null || true
elif [[ -d "${RUN_DIR}/compose-node/data" ]]; then
  ls -laR "${RUN_DIR}/compose-node/data" > "${ARTIFACTS_DIR}/compose-agent-db-files.txt" 2>&1 || true
fi

# 4. Fake pqos state
if [[ -f "${RUN_DIR}/fake-pqos/state.json" ]]; then
  cp "${RUN_DIR}/fake-pqos/state.json" "${ARTIFACTS_DIR}/fake-pqos-state.json" 2>/dev/null || true
fi

# 5. Helm / Kubernetes (k3d) diagnostics (never dump Secrets or kubeconfig)
if [[ -s "${HELM_KUBECONFIG}" ]] && command -v kubectl >/dev/null 2>&1; then
  k_no_proxy="127.0.0.1,localhost"
  if [[ -n "${NO_PROXY:-}" ]]; then
    k_no_proxy="${NO_PROXY},${k_no_proxy}"
  fi
  kctl() {
    NO_PROXY="${k_no_proxy}" no_proxy="${k_no_proxy}" \
      kubectl --kubeconfig "${HELM_KUBECONFIG}" "$@"
  }

  kctl get pods -A -o wide > "${ARTIFACTS_DIR}/helm-pods.txt" 2>&1 || true
  kctl get events -A --sort-by='.lastTimestamp' > "${ARTIFACTS_DIR}/helm-events.txt" 2>&1 || true

  kctl -n default logs --timestamps -l app=workload-fleet-management-client-pod --all-containers=true --tail=-1 \
    > "${ARTIFACTS_DIR}/helm-agent.log" 2>&1 || true
  if [[ ! -s "${ARTIFACTS_DIR}/helm-agent.log" ]]; then
    kctl -n default logs --timestamps deploy/workload-fleet-management-client-deploy --all-containers=true --tail=-1 \
      > "${ARTIFACTS_DIR}/helm-agent.log" 2>&1 || true
  fi

  helm_agent_pod="$(kctl -n default get pods -l app=workload-fleet-management-client-pod \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  if [[ -n "${helm_agent_pod}" ]]; then
    kctl -n default exec "${helm_agent_pod}" -- sh -c 'ls -laR /data' \
      > "${ARTIFACTS_DIR}/helm-agent-db-files.txt" 2>&1 || true
    kctl -n default cp "${helm_agent_pod}:/data" "${ARTIFACTS_DIR}/helm-agent-db" \
      >/dev/null 2>&1 || true
  fi

  nri_pod="$(kctl -n kube-system get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | grep -m1 'nri-resource-policy-balloons' || true)"
  if [[ -n "${nri_pod}" ]]; then
    kctl -n kube-system logs --timestamps "${nri_pod}" --all-containers=true --tail=-1 \
      > "${ARTIFACTS_DIR}/nri-balloons.log" 2>&1 || true
  fi

  kctl -n kube-system get balloonspolicies.config.nri -o yaml \
    > "${ARTIFACTS_DIR}/balloons-policy.yaml" 2>&1 || true
  kctl -n kube-system get balloonspolicies.config.nri -o json \
    > "${ARTIFACTS_DIR}/balloons-policy.json" 2>&1 || true
fi

# 6. Environment Descriptor and NBI snapshots (read-only, no private keys)
if [[ -s "${ENV_FILE}" ]]; then
  cp "${ENV_FILE}" "${ARTIFACTS_DIR}/env.json"

  nbi_url="$(jq -r '.nbiUrl // ""' "${ENV_FILE}" 2>/dev/null || true)"
  ca_cert="$(jq -r '.caCert // ""' "${ENV_FILE}" 2>/dev/null || true)"
  if [[ -n "${nbi_url}" && -s "${ca_cert}" ]]; then
    curl --noproxy '*' --cacert "${ca_cert}" -fsS "${nbi_url}/v1alpha2/margo/nbi/v1/devices" \
      > "${ARTIFACTS_DIR}/nbi-devices.json" 2>&1 || true
    curl --noproxy '*' --cacert "${ca_cert}" -fsS "${nbi_url}/v1alpha2/margo/nbi/v1/app-packages" \
      > "${ARTIFACTS_DIR}/nbi-packages.json" 2>&1 || true
    curl --noproxy '*' --cacert "${ca_cert}" -fsS "${nbi_url}/v1alpha2/margo/nbi/v1/app-deployments" \
      > "${ARTIFACTS_DIR}/nbi-deployments.json" 2>&1 || true
  fi
fi

# 7. Defense-in-depth scrub: ensure no private key files ever remain in artifacts
find "${ARTIFACTS_DIR}" -type f \
  \( -name '*.key' -o -name '*-key.pem' -o -name '*_key.pem' -o -name 'ca.key' -o -name '*private*.pem' -o -name 'kubeconfig*' \) \
  -delete 2>/dev/null || true

log "Diagnostics collected in ${ARTIFACTS_DIR}."
