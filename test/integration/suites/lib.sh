#!/usr/bin/env bash
# Shared helper library for Virtual Lane bash integration test suites.
# Consumes ONLY the Environment Descriptor JSON (env.json) — no Docker Compose,
# k3d, or host-layout assumptions.

set -euo pipefail

SUITE_NAME="${SUITE_NAME:-suite}"

log()  { printf '[%s] %s\n' "${SUITE_NAME}" "$*"; }
pass() { printf '[%s] PASS: %s\n' "${SUITE_NAME}" "$*"; }
die()  { printf '[%s] ERROR: %s\n' "${SUITE_NAME}" "$*" >&2; exit 1; }

load_env_descriptor() {
  local env_file="$1"
  [[ -s "${env_file}" ]] || die "Environment Descriptor missing or empty: ${env_file}"

  ENV_FILE="${env_file}"
  NBI_URL="$(jq -er '.nbiUrl' "${ENV_FILE}")"
  CA_CERT="$(jq -er '.caCert' "${ENV_FILE}")"
  REGISTRY_URL="$(jq -er '.registry.url' "${ENV_FILE}")"
  REGISTRY_ALIAS="$(jq -er '.registry.alias' "${ENV_FILE}")"
  REGISTRY_CA_CERT="$(jq -er '.registry.caCert' "${ENV_FILE}")"

  PROFILE_NAME="$(jq -er '.profile.name' "${ENV_FILE}")"
  PROFILE_ISOLATED_CPUS_JSON="$(jq -ec '.profile.isolatedCpus' "${ENV_FILE}")"
  PROFILE_ISOLATED_COUNT="$(jq -er '.profile.isolatedCpus | length' "${ENV_FILE}")"
  PROFILE_SHARED_CPUS_JSON="$(jq -ec '.profile.sharedCpus' "${ENV_FILE}")"
  PROFILE_SHARED_COUNT="$(jq -er '.profile.sharedCpus | length' "${ENV_FILE}")"
  PROFILE_L3_WAYS="$(jq -er '.profile.l3Ways' "${ENV_FILE}")"
  PROFILE_WAY_SIZE_KI="$(jq -er '.profile.waySizeKi' "${ENV_FILE}")"
  PROFILE_L3_SIZE_KI="$(( PROFILE_L3_WAYS * PROFILE_WAY_SIZE_KI ))"
  PROFILE_MAX_CLOS="$(jq -er '.profile.maxClos' "${ENV_FILE}")"

  [[ -s "${CA_CERT}" ]] || die "CA cert referenced by env.json not found: ${CA_CERT}"
  [[ -s "${REGISTRY_CA_CERT}" ]] || die "Registry CA cert referenced by env.json not found: ${REGISTRY_CA_CERT}"

  export ENV_FILE NBI_URL CA_CERT REGISTRY_URL REGISTRY_ALIAS REGISTRY_CA_CERT \
    PROFILE_NAME PROFILE_ISOLATED_CPUS_JSON PROFILE_ISOLATED_COUNT \
    PROFILE_SHARED_CPUS_JSON PROFILE_SHARED_COUNT \
    PROFILE_L3_WAYS PROFILE_WAY_SIZE_KI PROFILE_L3_SIZE_KI PROFILE_MAX_CLOS
}

has_device() {
  local dev_type="$1"
  jq -e --arg t "${dev_type}" '(.devices[$t] // null) != null' "${ENV_FILE}" >/dev/null 2>&1
}

device_field() {
  local dev_type="$1"
  local field="$2"
  jq -r --arg t "${dev_type}" --arg f "${field}" \
    'if (.devices[$t] | type == "object") and (.devices[$t] | has($f)) and (.devices[$t][$f] != null) then (.devices[$t][$f] | tostring) else (null | halt_error(1)) end' \
    "${ENV_FILE}"
}

nbi_request() {
  local method="$1"
  local path="$2"
  local body="${3:-}"

  local url="${NBI_URL}/v1alpha2/margo/nbi/v1${path}"
  local -a args=(
    --noproxy '*'
    --cacert "${CA_CERT}"
    -sS
    -X "${method}"
    -H "Accept: application/json"
  )
  if [[ -n "${body}" ]]; then
    args+=(-H "Content-Type: application/json" --data "${body}")
  fi

  local tmp_out http_code
  tmp_out="$(mktemp)"
  http_code="$(curl "${args[@]}" -o "${tmp_out}" -w '%{http_code}' "${url}")"
  NBI_HTTP_CODE="${http_code}"
  NBI_RESPONSE="$(cat "${tmp_out}")"
  rm -f "${tmp_out}"
}

nbi_expect_status() {
  local expected_regex="$1"
  local context="$2"
  if [[ ! "${NBI_HTTP_CODE}" =~ ${expected_regex} ]]; then
    die "${context}: expected HTTP ${expected_regex}, got ${NBI_HTTP_CODE}; body=${NBI_RESPONSE}"
  fi
}

oras_run() {
  local reg_host="${REGISTRY_ALIAS%%:*}"
  local merged_no_proxy="127.0.0.1,localhost,${reg_host}"
  if [[ -n "${NO_PROXY:-}" ]]; then
    merged_no_proxy="${NO_PROXY},${merged_no_proxy}"
  fi
  NO_PROXY="${merged_no_proxy}" no_proxy="${merged_no_proxy}" \
    oras "$@" --ca-file "${REGISTRY_CA_CERT}"
}

render_template() {
  local src="$1"
  local dst="$2"
  shift 2

  [[ -f "${src}" ]] || die "Template file not found: ${src}"
  cp "${src}" "${dst}"

  local pair key val
  for pair in "$@"; do
    key="${pair%%=*}"
    val="${pair#*=}"
    # Escape & and | for sed replacement
    val="${val//\\/\\\\}"
    val="${val//&/\\&}"
    val="${val//|/\\|}"
    sed -i "s|{{${key}}}|${val}|g" "${dst}"
  done
}

push_compose_archive() {
  local compose_yaml="$1"
  local component_name="$2"
  local repo_path="$3"
  local tag="$4"

  [[ -f "${compose_yaml}" ]] || die "compose.yaml not found: ${compose_yaml}"

  local staging_dir archive_name
  staging_dir="$(mktemp -d)"
  archive_name="${component_name}-${tag}.tar.gz"

  mkdir -p "${staging_dir}/src/${component_name}"
  cp "${compose_yaml}" "${staging_dir}/src/${component_name}/compose.yaml"
  tar -czf "${staging_dir}/${archive_name}" -C "${staging_dir}/src" "${component_name}"

  (
    cd "${staging_dir}"
    oras_run push \
      "${REGISTRY_URL}/${repo_path}:${tag}" \
      --artifact-type "application/vnd.org.margo.component.compose+json" \
      "${archive_name}:application/vnd.org.margo.component.compose.tar+gzip" >/dev/null
  )
  rm -rf "${staging_dir}"
}

push_margo_package() {
  local margo_yaml="$1"
  local repo_path="$2"
  local tag="$3"

  [[ -f "${margo_yaml}" ]] || die "margo.yaml not found: ${margo_yaml}"

  local staging_dir
  staging_dir="$(mktemp -d)"
  cp "${margo_yaml}" "${staging_dir}/margo.yaml"

  (
    cd "${staging_dir}"
    oras_run push \
      "${REGISTRY_URL}/${repo_path}:${tag}" \
      --artifact-type "application/vnd.margo.app.v1+json" \
      "margo.yaml:application/vnd.margo.app.description.v1+yaml" >/dev/null
  )
  rm -rf "${staging_dir}"
}

push_helm_chart() {
  local chart_dir="$1"
  local repo_org="$2"
  local version="$3"

  [[ -d "${chart_dir}" ]] || die "Helm chart directory not found: ${chart_dir}"
  [[ -f "${chart_dir}/Chart.yaml" ]] || die "Chart.yaml not found in ${chart_dir}"

  local staging_dir chart_tgz chart_tgz_name chart_name config_json
  staging_dir="$(mktemp -d)"
  mkdir -p "${staging_dir}/helm-config" "${staging_dir}/helm-cache" "${staging_dir}/helm-data"

  HELM_CONFIG_HOME="${staging_dir}/helm-config" \
  HELM_CACHE_HOME="${staging_dir}/helm-cache" \
  HELM_DATA_HOME="${staging_dir}/helm-data" \
    helm package "${chart_dir}" --version "${version}" --destination "${staging_dir}" >/dev/null

  chart_tgz="$(find "${staging_dir}" -maxdepth 1 -name '*.tgz' | head -n 1)"
  [[ -f "${chart_tgz}" ]] || die "helm package produced no .tgz in ${staging_dir}"
  chart_tgz_name="$(basename "${chart_tgz}")"
  chart_name="$(awk '/^name:[[:space:]]*/ {print $2; exit}' "${chart_dir}/Chart.yaml" | tr -d '"'\''')"
  [[ -n "${chart_name}" ]] || die "Could not parse chart name from ${chart_dir}/Chart.yaml"

  # Build Helm OCI chart config JSON and push via oras over HTTPS
  # (helm push forces plain HTTP for 127.0.0.1 even with --ca-file).
  config_json="${staging_dir}/chart-config.json"
  jq -nc \
    --arg name "${chart_name}" \
    --arg version "${version}" \
    '{apiVersion: "v2", name: $name, version: $version, type: "application"}' \
    > "${config_json}"

  (
    cd "${staging_dir}"
    oras_run push \
      "${REGISTRY_URL}/${repo_org}/${chart_name}:${version}" \
      --config "chart-config.json:application/vnd.cncf.helm.config.v1+json" \
      "${chart_tgz_name}:application/vnd.cncf.helm.chart.content.v1.tar+gzip" >/dev/null
  )

  rm -rf "${staging_dir}"
}

kubectl_run() {
  local kubeconfig="$1"
  shift
  local merged_no_proxy="127.0.0.1,localhost"
  if [[ -n "${NO_PROXY:-}" ]]; then
    merged_no_proxy="${NO_PROXY},${merged_no_proxy}"
  fi
  NO_PROXY="${merged_no_proxy}" no_proxy="${merged_no_proxy}" \
    kubectl --kubeconfig "${kubeconfig}" "$@"
}

nbi_onboard_package() {
  local pkg_name="$1"
  local repo_path="$2"
  local tag="$3"

  local payload
  payload="$(jq -nc \
    --arg name "${pkg_name}" \
    --arg reg "https://${REGISTRY_ALIAS}" \
    --arg repo "${repo_path}" \
    --arg tag "${tag}" \
    '{
      apiVersion: "non-margo.org",
      metadata: { name: $name },
      spec: {
        sourceType: "OCI_REPO",
        source: {
          registryUrl: $reg,
          repository: $repo,
          tag: $tag,
          authentication: { type: "none" }
        }
      }
    }')"

  nbi_request POST "/app-packages" "${payload}"
  nbi_expect_status "^202$" "POST /app-packages (${pkg_name})"

  local pkg_id
  pkg_id="$(jq -er '.Package.id // .id' <<<"${NBI_RESPONSE}")" \
    || die "POST /app-packages did not return package id: ${NBI_RESPONSE}"
  printf '%s\n' "${pkg_id}"
}

nbi_wait_package_onboarded() {
  local pkg_id="$1"
  local timeout_s="${2:-60}"

  local i state
  for i in $(seq 1 "${timeout_s}"); do
    nbi_request GET "/app-packages"
    nbi_expect_status "^200$" "GET /app-packages"

    state="$(jq -r --arg id "${pkg_id}" '.items[]? | select(.id == $id) | .status.state // ""' <<<"${NBI_RESPONSE}")"
    case "${state}" in
      ONBOARDED)
        return 0
        ;;
      FAILED)
        die "Package ${pkg_id} failed onboarding: $(jq -c --arg id "${pkg_id}" '.items[]? | select(.id == $id)' <<<"${NBI_RESPONSE}")"
        ;;
    esac
    sleep 1
  done
  die "Timed out waiting for package ${pkg_id} to reach ONBOARDED (last state: '${state:-missing}')"
}

nbi_delete_package() {
  local pkg_id="$1"
  nbi_request DELETE "/app-packages/${pkg_id}"
  nbi_expect_status "^(200|202|204)$" "DELETE /app-packages/${pkg_id}"
}

nbi_wait_package_deleted() {
  local pkg_id="$1"
  local timeout_s="${2:-30}"

  local i found
  for i in $(seq 1 "${timeout_s}"); do
    nbi_request GET "/app-packages"
    nbi_expect_status "^200$" "GET /app-packages"

    found="$(jq -r --arg id "${pkg_id}" '[.items[]? | select(.id == $id)] | length' <<<"${NBI_RESPONSE}")"
    if [[ "${found}" == "0" ]]; then
      return 0
    fi
    sleep 1
  done
  die "Timed out waiting for package ${pkg_id} to be deleted"
}

nbi_create_deployment() {
  local payload="$1"
  nbi_request POST "/app-deployments" "${payload}"
  nbi_expect_status "^202$" "POST /app-deployments"

  local dep_id
  dep_id="$(jq -er '.id' <<<"${NBI_RESPONSE}")" \
    || die "POST /app-deployments did not return deployment id: ${NBI_RESPONSE}"
  printf '%s\n' "${dep_id}"
}

nbi_wait_deployment_state() {
  local dep_id="$1"
  local target_state="$2"
  local timeout_s="${3:-90}"

  local i state
  for i in $(seq 1 "${timeout_s}"); do
    nbi_request GET "/app-deployments"
    nbi_expect_status "^200$" "GET /app-deployments"

    state="$(jq -r --arg id "${dep_id}" '.items[]? | select(.id == $id) | .status.state // ""' <<<"${NBI_RESPONSE}")"
    if [[ "${state}" == "${target_state}" ]]; then
      return 0
    fi
    if [[ "${state}" == "FAILED" && "${target_state}" != "FAILED" ]]; then
      die "Deployment ${dep_id} transitioned to FAILED while waiting for ${target_state}: $(jq -c --arg id "${dep_id}" '.items[]? | select(.id == $id)' <<<"${NBI_RESPONSE}")"
    fi
    sleep 1
  done
  die "Timed out waiting for deployment ${dep_id} to reach ${target_state} (last state: '${state:-missing}')"
}

nbi_delete_deployment() {
  local dep_id="$1"
  nbi_request DELETE "/app-deployments/${dep_id}"
  nbi_expect_status "^(200|202|204)$" "DELETE /app-deployments/${dep_id}"
}

nbi_wait_deployment_deleted() {
  local dep_id="$1"
  local timeout_s="${2:-90}"

  local i state
  for i in $(seq 1 "${timeout_s}"); do
    nbi_request GET "/app-deployments"
    nbi_expect_status "^200$" "GET /app-deployments"

    state="$(jq -r --arg id "${dep_id}" '.items[]? | select(.id == $id) | .status.state // "ABSENT"' <<<"${NBI_RESPONSE}")"
    if [[ -z "${state}" || "${state}" == "ABSENT" || "${state}" == "REMOVED" ]]; then
      return 0
    fi
    sleep 1
  done
  die "Timed out waiting for deployment ${dep_id} deletion (last state: '${state}')"
}

verify_device_onboarded_capabilities() {
  local dev_type="$1"
  local dev_id="$2"

  nbi_request GET "/devices"
  nbi_expect_status "^200$" "GET /devices"

  local dev_json
  dev_json="$(jq -c --arg id "${dev_id}" '.items[]? | select(.id == $id)' <<<"${NBI_RESPONSE}")"
  [[ -n "${dev_json}" ]] || die "Device '${dev_id}' (${dev_type}) not found in GET /devices"

  local onboard_state
  onboard_state="$(jq -r '.state.onboard // ""' <<<"${dev_json}")"
  [[ "${onboard_state}" == "ONBOARDED" ]] \
    || die "Device '${dev_id}' onboard state is '${onboard_state}', expected ONBOARDED"

  local isolated_cores shared_cores l3_size_ki l3_has_exclusive
  isolated_cores="$(jq -r '[.spec.capabilities.properties.cpus[]? | select(.type == "isolated") | .cores] | add // 0' <<<"${dev_json}")"
  shared_cores="$(jq -r '[.spec.capabilities.properties.cpus[]? | select(.type == "shared") | .cores] | add // 0' <<<"${dev_json}")"
  l3_size_ki="$(jq -r '[.spec.capabilities.properties.cache[]? | select(.level == "L3") | .size] | first // ""' <<<"${dev_json}")"
  l3_has_exclusive="$(jq -r '[.spec.capabilities.properties.cache[]? | select(.level == "L3") | (.allocationTypes // []) | index("exclusive") != null] | any' <<<"${dev_json}")"

  [[ "${isolated_cores}" == "${PROFILE_ISOLATED_COUNT}" ]] \
    || die "Device '${dev_id}' isolated cores=${isolated_cores}, expected ${PROFILE_ISOLATED_COUNT}"
  [[ "${shared_cores}" == "${PROFILE_SHARED_COUNT}" ]] \
    || die "Device '${dev_id}' shared cores=${shared_cores}, expected ${PROFILE_SHARED_COUNT}"
  [[ "${l3_size_ki}" == "${PROFILE_L3_SIZE_KI}Ki" ]] \
    || die "Device '${dev_id}' L3 cache size='${l3_size_ki}', expected '${PROFILE_L3_SIZE_KI}Ki'"
  [[ "${l3_has_exclusive}" == "true" ]] \
    || die "Device '${dev_id}' L3 cache missing 'exclusive' allocation type"

  pass "Device '${dev_id}' (${dev_type}) is ONBOARDED with ${PROFILE_NAME} capabilities (isolated=${isolated_cores}, shared=${shared_cores}, L3=${l3_size_ki})"
}

assert_single_isolated_cpu() {
  local value="$1"
  local label="$2"

  value="$(tr -d '[:space:]' <<<"${value}")"
  if [[ ! "${value}" =~ ^[0-9]+$ ]]; then
    die "${label}: expected a single integer CPU ID, got '${value}'"
  fi

  if ! jq -en --argjson iso "${PROFILE_ISOLATED_CPUS_JSON}" --argjson cpu "${value}" \
    '($iso | index($cpu)) != null' >/dev/null; then
    die "${label}: CPU '${value}' is not in profile.isolatedCpus (${PROFILE_ISOLATED_CPUS_JSON})"
  fi
}

wait_compose_component_container_id() {
  local docker_host="$1"
  local run_id="$2"
  local component="$3"
  local timeout_s="${4:-45}"

  local i cid
  for i in $(seq 1 "${timeout_s}"); do
    cid="$(DOCKER_HOST="${docker_host}" docker ps \
      --filter "label=margo.it/run=${run_id}" \
      --filter "label=margo.it/component=${component}" \
      --filter "status=running" \
      --format '{{.ID}}' 2>/dev/null | head -n 1 || true)"
    if [[ -n "${cid}" ]]; then
      printf '%s\n' "${cid}"
      return 0
    fi
    sleep 1
  done
  return 1
}

wait_compose_containers_removed() {
  local docker_host="$1"
  local label_filter="$2"
  local timeout_s="${3:-45}"

  local i out
  for i in $(seq 1 "${timeout_s}"); do
    out="$(DOCKER_HOST="${docker_host}" docker ps -a \
      --filter "label=${label_filter}" \
      --format '{{.ID}}' 2>/dev/null || true)"
    if [[ -z "${out}" ]]; then
      return 0
    fi
    sleep 1
  done
  return 1
}

wait_helm_component_pod() {
  local kubeconfig="$1"
  local run_id="$2"
  local component="$3"
  local timeout_s="${4:-60}"

  local i out
  for i in $(seq 1 "${timeout_s}"); do
    out="$(kubectl_run "${kubeconfig}" get pods -A \
      -l "margo.it/run=${run_id},margo.it/component=${component}" \
      -o json 2>/dev/null \
      | jq -r '.items[]? | select(.status.phase == "Running" and ([.status.containerStatuses[]? | select(.ready == true)] | length > 0)) | "\(.metadata.namespace) \(.metadata.name)"' \
      | head -n 1 || true)"
    if [[ -n "${out}" ]]; then
      printf '%s\n' "${out}"
      return 0
    fi
    sleep 1
  done
  return 1
}

wait_helm_pods_removed() {
  local kubeconfig="$1"
  local label_selector="$2"
  local timeout_s="${3:-60}"

  local i count
  for i in $(seq 1 "${timeout_s}"); do
    count="$(kubectl_run "${kubeconfig}" get pods -A -l "${label_selector}" \
      -o json 2>/dev/null \
      | jq -r '.items | length' 2>/dev/null || echo "1")"
    if [[ "${count}" == "0" ]]; then
      return 0
    fi
    sleep 1
  done
  return 1
}

assert_overcap_deployment_rejected_or_failed() {
  local label="$1"
  local dep_name="$2"
  local payload="$3"

  nbi_request POST "/app-deployments" "${payload}"
  if [[ ! "${NBI_HTTP_CODE}" =~ ^2 ]]; then
    if ! grep -Eqi 'resource|capacity|insufficient|isolated|cache|match|exceed|way|clos' <<<"${NBI_RESPONSE}"; then
      die "${label}: over-capacity deployment '${dep_name}' rejected with unexpected non-capacity error (HTTP ${NBI_HTTP_CODE}): ${NBI_RESPONSE}"
    fi
    pass "${label}: over-capacity deployment '${dep_name}' rejected synchronously at NBI (HTTP ${NBI_HTTP_CODE})"
    nbi_request GET "/app-deployments"
    nbi_expect_status "^200$" "GET /app-deployments after NBI rejection"
    local stray_id
    stray_id="$(jq -r --arg name "${dep_name}" '.items[]? | select(.metadata.name == $name) | .id // ""' <<<"${NBI_RESPONSE}" | head -n 1)"
    if [[ -n "${stray_id}" ]]; then
      log "Cleaning up stray rejected deployment '${dep_name}' (${stray_id})..."
      nbi_delete_deployment "${stray_id}"
      nbi_wait_deployment_deleted "${stray_id}" 90
    fi
    return 0
  fi

  local dep_id
  dep_id="$(jq -er '.id' <<<"${NBI_RESPONSE}")" \
    || die "${label}: POST /app-deployments returned HTTP ${NBI_HTTP_CODE} without deployment id: ${NBI_RESPONSE}"

  log "${label}: over-capacity deployment '${dep_name}' (${dep_id}) accepted by NBI (HTTP ${NBI_HTTP_CODE}); waiting for FAILED state..."
  local i state=""
  for i in $(seq 1 90); do
    nbi_request GET "/app-deployments"
    nbi_expect_status "^200$" "GET /app-deployments (waiting for FAILED)"
    state="$(jq -r --arg id "${dep_id}" '.items[]? | select(.id == $id) | .status.state // ""' <<<"${NBI_RESPONSE}")"
    if [[ "${state}" == "FAILED" ]]; then
      pass "${label}: over-capacity deployment '${dep_name}' (${dep_id}) transitioned to FAILED"
      nbi_delete_deployment "${dep_id}"
      nbi_wait_deployment_deleted "${dep_id}" 90
      pass "${label}: cleaned up FAILED over-capacity deployment '${dep_name}' (${dep_id})"
      return 0
    fi
    if [[ "${state}" == "INSTALLED" ]]; then
      die "${label}: over-capacity deployment '${dep_name}' (${dep_id}) unexpectedly reached INSTALLED"
    fi
    sleep 1
  done
  die "${label}: timed out waiting for over-capacity deployment '${dep_name}' (${dep_id}) to reach FAILED (last state: '${state}')"
}
