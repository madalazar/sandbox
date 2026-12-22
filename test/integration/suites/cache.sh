#!/usr/bin/env bash
set -euo pipefail

SUITE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IT_DIR="$(cd "${SUITE_DIR}/.." && pwd)"
FIXTURES_DIR="${IT_DIR}/fixtures"
SUITE_NAME="cache"

# shellcheck source=./lib.sh
source "${SUITE_DIR}/lib.sh"

ENV_FILE="${1:-}"
[[ -n "${ENV_FILE}" ]] || die "Usage: $0 <path-to-env.json>"

load_env_descriptor "${ENV_FILE}"

# Integer Ki sizes matching the checked-in cache and cache-overcap fixtures
# so Symphony's quantity parser and the agent's binary size parser agree.
REQUESTED_CACHE_KI=2048
OVERCAP_CACHE_KI=9216

verify_cache_profile_requirements() {
  if (( PROFILE_ISOLATED_COUNT < 2 )); then
    die "Profile '${PROFILE_NAME}' must declare at least 2 isolated CPUs for cache suite (got: ${PROFILE_ISOLATED_COUNT})"
  fi
  if (( PROFILE_WAY_SIZE_KI <= 0 || PROFILE_L3_WAYS < 2 )); then
    die "Profile '${PROFILE_NAME}' must declare at least 2 L3 cache ways with positive waySizeKi (got ways=${PROFILE_L3_WAYS}, waySizeKi=${PROFILE_WAY_SIZE_KI})"
  fi
  if (( PROFILE_MAX_CLOS < 2 )); then
    die "Profile '${PROFILE_NAME}' must declare maxClos >= 2 so at least one non-default COS exists (got: ${PROFILE_MAX_CLOS})"
  fi
  if (( REQUESTED_CACHE_KI % PROFILE_WAY_SIZE_KI != 0 )); then
    die "Requested cache ${REQUESTED_CACHE_KI}Ki is not a whole multiple of profile waySizeKi=${PROFILE_WAY_SIZE_KI}Ki"
  fi
  EXPECTED_WAYS="$(( REQUESTED_CACHE_KI / PROFILE_WAY_SIZE_KI ))"
  if (( EXPECTED_WAYS < 1 || EXPECTED_WAYS > PROFILE_L3_WAYS )); then
    die "Expected ways (${EXPECTED_WAYS}) out of bounds for profile l3Ways=${PROFILE_L3_WAYS}"
  fi
  if (( OVERCAP_CACHE_KI <= PROFILE_L3_SIZE_KI )); then
    die "Over-capacity fixture (${OVERCAP_CACHE_KI}Ki) does not exceed profile total L3 size (${PROFILE_L3_SIZE_KI}Ki)"
  fi
  FULL_WAY_MASK="$(( (1 << PROFILE_L3_WAYS) - 1 ))"
  FULL_WAY_MASK_HEX="$(printf '0x%X' "${FULL_WAY_MASK}")"

  pass "Profile '${PROFILE_NAME}' validated (L3=${PROFILE_L3_WAYS}x${PROFILE_WAY_SIZE_KI}Ki=${PROFILE_L3_SIZE_KI}Ki, maxClos=${PROFILE_MAX_CLOS}, expectedWays=${EXPECTED_WAYS}, fullMask=${FULL_WAY_MASK_HEX})"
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

assert_contiguous_way_mask() {
  local mask_hex="$1"
  local expected_bits="$2"
  local label="$3"

  mask_hex="$(tr -d '[:space:]' <<<"${mask_hex}")"
  if [[ ! "${mask_hex}" =~ ^0[xX][0-9a-fA-F]+$ ]]; then
    die "${label}: expected hex bitmask (0x...), got '${mask_hex}'"
  fi

  local mask_int=$(( mask_hex ))
  if (( mask_int <= 0 )); then
    die "${label}: bitmask '${mask_hex}' must be non-zero"
  fi
  if (( (mask_int & ~FULL_WAY_MASK) != 0 )); then
    die "${label}: bitmask '${mask_hex}' sets bits outside profile ${PROFILE_L3_WAYS}-way width (${FULL_WAY_MASK_HEX})"
  fi

  # Strip trailing zero bits; a contiguous run of 1 bits satisfies (m & (m + 1)) == 0.
  local shifted="${mask_int}"
  while (( (shifted & 1) == 0 )); do
    shifted=$(( shifted >> 1 ))
  done
  if (( (shifted & (shifted + 1)) != 0 )); then
    die "${label}: bitmask '${mask_hex}' is NOT contiguous"
  fi

  local bits=0
  local tmp="${shifted}"
  while (( tmp > 0 )); do
    bits=$(( bits + (tmp & 1) ))
    tmp=$(( tmp >> 1 ))
  done

  if (( bits != expected_bits )); then
    die "${label}: bitmask '${mask_hex}' has ${bits} set bit(s), expected ${expected_bits} (${REQUESTED_CACHE_KI}Ki / ${PROFILE_WAY_SIZE_KI}Ki)"
  fi
}

build_cache_two_component_dep_payload() {
  local dep_name="$1"
  local pkg_id="$2"
  local dev_id="$3"
  local profile_type="$4"
  local repo_cache="$5"
  local rev_cache="$6"
  local repo_nocache="$7"
  local rev_nocache="$8"

  jq -nc \
    --arg name "${dep_name}" \
    --arg pkgId "${pkg_id}" \
    --arg devId "${dev_id}" \
    --arg ptype "${profile_type}" \
    --arg repoCache "${repo_cache}" \
    --arg revCache "${rev_cache}" \
    --arg repoNoCache "${repo_nocache}" \
    --arg revNoCache "${rev_nocache}" \
    --arg cacheSize "${REQUESTED_CACHE_KI}Ki" \
    '{
      metadata: { name: $name },
      spec: {
        appPackageRef: { id: $pkgId },
        deviceRef: { id: $devId },
        deploymentProfile: {
          type: $ptype,
          components: [
            {
              name: "cache-worker",
              properties: { repository: $repoCache, revision: $revCache, wait: false },
              deviceConstraints: {
                capacityRequirements: {
                  cpu: [
                    { name: "cache-worker", cores: 1, class: "performance", type: "isolated", architectures: ["amd64"] }
                  ],
                  cache: [
                    { level: "L3", allocation: "exclusive", size: $cacheSize }
                  ]
                }
              }
            },
            {
              name: "nocache-worker",
              properties: { repository: $repoNoCache, revision: $revNoCache, wait: false },
              deviceConstraints: {
                capacityRequirements: {
                  cpu: [
                    { name: "nocache-worker", cores: 1, class: "performance", type: "isolated", architectures: ["amd64"] }
                  ]
                }
              }
            }
          ],
          deviceConstraints: {
            capacityRequirements: {
              memory: { size: "128Mi" },
              storage: "128Mi"
            }
          }
        }
      }
    }'
}

build_cache_overcap_dep_payload() {
  local dep_name="$1"
  local pkg_id="$2"
  local dev_id="$3"
  local profile_type="$4"
  local repo_overcap="$5"
  local rev_overcap="$6"

  jq -nc \
    --arg name "${dep_name}" \
    --arg pkgId "${pkg_id}" \
    --arg devId "${dev_id}" \
    --arg ptype "${profile_type}" \
    --arg repoOvercap "${repo_overcap}" \
    --arg revOvercap "${rev_overcap}" \
    --arg cacheSize "${OVERCAP_CACHE_KI}Ki" \
    '{
      metadata: { name: $name },
      spec: {
        appPackageRef: { id: $pkgId },
        deviceRef: { id: $devId },
        deploymentProfile: {
          type: $ptype,
          components: [
            {
              name: "overcap-worker",
              properties: { repository: $repoOvercap, revision: $revOvercap, wait: false },
              deviceConstraints: {
                capacityRequirements: {
                  cpu: [
                    { name: "overcap-worker", cores: 1, class: "performance", type: "isolated", architectures: ["amd64"] }
                  ],
                  cache: [
                    { level: "L3", allocation: "exclusive", size: $cacheSize }
                  ]
                }
              }
            }
          ],
          deviceConstraints: {
            capacityRequirements: {
              memory: { size: "64Mi" },
              storage: "64Mi"
            }
          }
        }
      }
    }'
}

assert_overcap_deployment_rejected_or_failed() {
  local label="$1"
  local dep_name="$2"
  local payload="$3"

  nbi_request POST "/app-deployments" "${payload}"
  if [[ ! "${NBI_HTTP_CODE}" =~ ^2 ]]; then
    pass "${label}: over-capacity cache deployment '${dep_name}' (${OVERCAP_CACHE_KI}Ki) rejected synchronously at NBI (HTTP ${NBI_HTTP_CODE})"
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

  log "${label}: over-capacity cache deployment '${dep_name}' (${dep_id}) accepted by NBI (HTTP ${NBI_HTTP_CODE}); waiting for FAILED state..."
  local i state=""
  for i in $(seq 1 90); do
    nbi_request GET "/app-deployments"
    nbi_expect_status "^200$" "GET /app-deployments (waiting for FAILED)"
    state="$(jq -r --arg id "${dep_id}" '.items[]? | select(.id == $id) | .status.state // ""' <<<"${NBI_RESPONSE}")"
    if [[ "${state}" == "FAILED" ]]; then
      pass "${label}: over-capacity cache deployment '${dep_name}' (${dep_id}) transitioned to FAILED"
      nbi_delete_deployment "${dep_id}"
      nbi_wait_deployment_deleted "${dep_id}" 90
      pass "${label}: cleaned up FAILED over-capacity deployment '${dep_name}' (${dep_id})"
      return 0
    fi
    if [[ "${state}" == "INSTALLED" ]]; then
      die "${label}: over-capacity cache deployment '${dep_name}' (${dep_id}) unexpectedly reached INSTALLED"
    fi
    sleep 1
  done
  die "${label}: timed out waiting for over-capacity cache deployment '${dep_name}' (${dep_id}) to reach FAILED (last state: '${state}')"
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

verify_compose_pqos_default_state() {
  local fake_pqos_state="$1"
  local phase="$2"
  local timeout_s="${3:-15}"

  local i ok
  for i in $(seq 1 "${timeout_s}"); do
    if [[ -s "${fake_pqos_state}" ]]; then
      ok="$(jq -r --arg full "${FULL_WAY_MASK_HEX}" '
        ((.classes // {}) | length > 0) and
        ((.core_assoc // {}) | length > 0) and
        ([.classes[] | to_entries[] | (.value | ascii_upcase == ($full | ascii_upcase))] | all) and
        ([.core_assoc[] | . == 0] | all)
      ' "${fake_pqos_state}" 2>/dev/null || echo "false")"
      if [[ "${ok}" == "true" ]]; then
        pass "Compose (${phase}): fake pqos state is default (all COS=${FULL_WAY_MASK_HEX}, all cores associated with COS 0)"
        return 0
      fi
    fi
    sleep 1
  done

  die "Compose (${phase}): fake pqos state at ${fake_pqos_state} is NOT default (expected all COS=${FULL_WAY_MASK_HEX} and all core_assoc=0); actual: $(cat "${fake_pqos_state}" 2>/dev/null || echo '<missing>')"
}

verify_compose_cache_applied() {
  local docker_host="$1"
  local fake_pqos_state="$2"
  local run_id="$3"
  local phase="$4"

  local cache_cid nocache_cid
  cache_cid="$(wait_compose_component_container_id "${docker_host}" "${run_id}" "cache-worker" 45)" \
    || die "Compose (${phase}): container for 'cache-worker' (run=${run_id}) not running on ${docker_host}"
  nocache_cid="$(wait_compose_component_container_id "${docker_host}" "${run_id}" "nocache-worker" 45)" \
    || die "Compose (${phase}): container for 'nocache-worker' (run=${run_id}) not running on ${docker_host}"

  local cache_cpu nocache_cpu
  cache_cpu="$(DOCKER_HOST="${docker_host}" docker inspect --format '{{.HostConfig.CpusetCpus}}' "${cache_cid}" | tr -d '[:space:]')"
  nocache_cpu="$(DOCKER_HOST="${docker_host}" docker inspect --format '{{.HostConfig.CpusetCpus}}' "${nocache_cid}" | tr -d '[:space:]')"

  assert_single_isolated_cpu "${cache_cpu}" "Compose (${phase}) cache-worker HostConfig.CpusetCpus"
  assert_single_isolated_cpu "${nocache_cpu}" "Compose (${phase}) nocache-worker HostConfig.CpusetCpus"
  if [[ "${cache_cpu}" == "${nocache_cpu}" ]]; then
    die "Compose (${phase}): cache-worker and nocache-worker overlap on CPU ${cache_cpu}"
  fi

  [[ -s "${fake_pqos_state}" ]] \
    || die "Compose (${phase}): fake pqos state file missing or empty at ${fake_pqos_state}"

  local cache_cos nocache_cos
  cache_cos="$(jq -er --arg cpu "${cache_cpu}" '.core_assoc[$cpu]' "${fake_pqos_state}")" \
    || die "Compose (${phase}): core_assoc missing CPU '${cache_cpu}' in ${fake_pqos_state}"
  nocache_cos="$(jq -er --arg cpu "${nocache_cpu}" '.core_assoc[$cpu]' "${fake_pqos_state}")" \
    || die "Compose (${phase}): core_assoc missing CPU '${nocache_cpu}' in ${fake_pqos_state}"

  if [[ ! "${cache_cos}" =~ ^[0-9]+$ ]] || (( cache_cos <= 0 || cache_cos >= PROFILE_MAX_CLOS )); then
    die "Compose (${phase}): cache-worker CPU ${cache_cpu} expected non-default COS in [1, $((PROFILE_MAX_CLOS - 1))], got '${cache_cos}'"
  fi
  if [[ "${nocache_cos}" != "0" ]]; then
    die "Compose (${phase}): nocache-worker CPU ${nocache_cpu} expected COS 0 (no exclusive COS), got '${nocache_cos}'"
  fi

  # Verify only cache_cpu is associated with cache_cos (no unintended core associations).
  local assoc_cpus
  assoc_cpus="$(jq -r --argjson cos "${cache_cos}" '[.core_assoc | to_entries[] | select(.value == $cos) | .key] | join(",")' "${fake_pqos_state}")"
  if [[ "${assoc_cpus}" != "${cache_cpu}" ]]; then
    die "Compose (${phase}): COS ${cache_cos} associated with cores '${assoc_cpus}', expected only cache-worker CPU '${cache_cpu}'"
  fi

  # Verify mask on L3 cache for cache_cos is contiguous with EXPECTED_WAYS set bits.
  local cache_id mask_hex
  cache_id="$(jq -er '.classes | keys | first' "${fake_pqos_state}")" \
    || die "Compose (${phase}): no L3 cache entries in fake pqos state ${fake_pqos_state}"
  mask_hex="$(jq -er --arg cid "${cache_id}" --arg cos "${cache_cos}" '.classes[$cid][$cos]' "${fake_pqos_state}")" \
    || die "Compose (${phase}): missing mask for cache '${cache_id}' COS '${cache_cos}' in ${fake_pqos_state}"

  assert_contiguous_way_mask "${mask_hex}" "${EXPECTED_WAYS}" "Compose (${phase}) fake pqos cache ${cache_id} COS ${cache_cos}"

  # Verify no other COS was modified from full-way default.
  local other_modified
  other_modified="$(jq -r --arg cid "${cache_id}" --arg cos "${cache_cos}" --arg full "${FULL_WAY_MASK_HEX}" '
    [.classes[$cid] | to_entries[] | select(.key != $cos and (.value | ascii_upcase != ($full | ascii_upcase))) | "\(.key)=\(.value)"] | join(",")
  ' "${fake_pqos_state}")"
  if [[ -n "${other_modified}" ]]; then
    die "Compose (${phase}): unexpected non-default COS masks in fake pqos state: ${other_modified}"
  fi

  pass "Compose (${phase}): cache-worker (CPU ${cache_cpu}) assigned COS ${cache_cos} with contiguous ${EXPECTED_WAYS}-way mask ${mask_hex}; nocache-worker (CPU ${nocache_cpu}) remains on COS 0"
}

run_cache_for_compose() {
  local dev_id docker_host fake_pqos_state
  dev_id="$(device_field compose id)"
  docker_host="$(device_field compose dockerHost)"
  fake_pqos_state="$(device_field compose fakePqosState)"

  [[ "${docker_host}" == tcp://127.0.0.1:* ]] \
    || die "compose.dockerHost must be tcp://127.0.0.1:<port> (got: ${docker_host})"
  [[ -n "${fake_pqos_state}" ]] \
    || die "compose.fakePqosState must be non-empty"

  verify_device_onboarded_capabilities "compose" "${dev_id}"

  DOCKER_HOST="${docker_host}" docker info >/dev/null 2>&1 \
    || die "Cannot reach Compose inner Docker daemon at ${docker_host}"

  verify_compose_pqos_default_state "${fake_pqos_state}" "pre-flight" 5

  local run_id="cache-$(date +%s)-$$"
  local fixture_dir="${FIXTURES_DIR}/compose/cache"
  local fixture_overcap_dir="${FIXTURES_DIR}/compose/cache-overcap"
  local work_dir
  work_dir="$(mktemp -d)"

  local rev="0.1.0-${run_id}"
  local repo_cache_path="library/vl-cache-compose-cache-worker"
  local repo_nocache_path="library/vl-cache-compose-nocache-worker"
  local repo_overcap_path="library/vl-cache-compose-overcap-worker"
  local oci_cache="oci://${REGISTRY_ALIAS}/${repo_cache_path}"
  local oci_nocache="oci://${REGISTRY_ALIAS}/${repo_nocache_path}"
  local oci_overcap="oci://${REGISTRY_ALIAS}/${repo_overcap_path}"

  local pkg_repo="library/vl-cache-compose-app"
  local pkg_overcap_repo="library/vl-cache-overcap-compose-app"
  local pkg_tag="${run_id}"
  local pkg_name="vl-cache-compose-pkg-${run_id}"
  local pkg_overcap_name="vl-cache-overcap-compose-pkg-${run_id}"

  log "Rendering and pushing Compose cache fixtures (run_id=${run_id})..."
  local comp repo_path
  for comp in cache-worker nocache-worker overcap-worker; do
    repo_path="library/vl-cache-compose-${comp}"
    render_template \
      "${fixture_dir}/code/compose/compose.yaml" \
      "${work_dir}/${comp}-compose.yaml" \
      "REGISTRY_ALIAS=${REGISTRY_ALIAS}" \
      "COMPONENT_NAME=${comp}" \
      "RUN_ID=${run_id}"
    push_compose_archive "${work_dir}/${comp}-compose.yaml" "${comp}" "${repo_path}" "${rev}"
  done

  render_template \
    "${fixture_dir}/margo-package/margo.yaml" \
    "${work_dir}/margo-cache.yaml" \
    "COMPONENT_CACHE_REPO=${oci_cache}" \
    "COMPONENT_CACHE_REVISION=${rev}" \
    "COMPONENT_NOCACHE_REPO=${oci_nocache}" \
    "COMPONENT_NOCACHE_REVISION=${rev}"
  push_margo_package "${work_dir}/margo-cache.yaml" "${pkg_repo}" "${pkg_tag}"

  render_template \
    "${fixture_overcap_dir}/margo-package/margo.yaml" \
    "${work_dir}/margo-overcap.yaml" \
    "COMPONENT_OVERCAP_REPO=${oci_overcap}" \
    "COMPONENT_OVERCAP_REVISION=${rev}"
  push_margo_package "${work_dir}/margo-overcap.yaml" "${pkg_overcap_repo}" "${pkg_tag}"
  rm -rf "${work_dir}"
  pass "Pushed Compose cache component archives and Margo packages (${REQUESTED_CACHE_KI}Ki + ${OVERCAP_CACHE_KI}Ki overcap)"

  log "Onboarding Compose cache packages via NBI..."
  local pkg_id pkg_overcap_id
  pkg_id="$(nbi_onboard_package "${pkg_name}" "${pkg_repo}" "${pkg_tag}")"
  pkg_overcap_id="$(nbi_onboard_package "${pkg_overcap_name}" "${pkg_overcap_repo}" "${pkg_tag}")"
  nbi_wait_package_onboarded "${pkg_id}" 60
  nbi_wait_package_onboarded "${pkg_overcap_id}" 60
  pass "Onboarded Compose cache package (${pkg_id}) and overcap package (${pkg_overcap_id})"

  # 1. Deploy exclusive-cache + no-cache fixture and verify fake pqos Applied Intent
  local dep1_name="vl-cache-compose-dep1-${run_id}"
  local dep1_payload dep1_id
  dep1_payload="$(build_cache_two_component_dep_payload "${dep1_name}" "${pkg_id}" "${dev_id}" "compose" "${oci_cache}" "${rev}" "${oci_nocache}" "${rev}")"
  log "Deploying initial Compose cache deployment '${dep1_name}'..."
  dep1_id="$(nbi_create_deployment "${dep1_payload}")"
  nbi_wait_deployment_state "${dep1_id}" "INSTALLED" 90
  pass "Compose deployment '${dep1_name}' (${dep1_id}) reached INSTALLED"

  verify_compose_cache_applied "${docker_host}" "${fake_pqos_state}" "${run_id}" "initial"

  # 2. Delete active cache deployment, confirm containers removed and fake pqos reset to default
  log "Deleting Compose cache deployment '${dep1_name}' (${dep1_id})..."
  nbi_delete_deployment "${dep1_id}"
  nbi_wait_deployment_deleted "${dep1_id}" 90
  wait_compose_containers_removed "${docker_host}" "margo.it/run=${run_id}" 45 \
    || die "Compose containers for run '${run_id}' remained after deleting ${dep1_id}"
  verify_compose_pqos_default_state "${fake_pqos_state}" "after-delete" 15

  # 3. Attempt over-capacity (9216Ki) cache deployment — must reject/FAIL without leaking ways or COS
  local overcap_name="vl-cache-compose-overcap-${run_id}"
  local overcap_payload
  overcap_payload="$(build_cache_overcap_dep_payload "${overcap_name}" "${pkg_overcap_id}" "${dev_id}" "compose" "${oci_overcap}" "${rev}")"
  log "Testing over-capacity (${OVERCAP_CACHE_KI}Ki) Compose cache deployment '${overcap_name}'..."
  assert_overcap_deployment_rejected_or_failed "Compose" "${overcap_name}" "${overcap_payload}"
  wait_compose_containers_removed "${docker_host}" "margo.it/run=${run_id}" 30 \
    || die "Compose containers remained after rejected/failed over-capacity cache deployment"
  verify_compose_pqos_default_state "${fake_pqos_state}" "after-overcap" 15

  # 4. Re-deploy exclusive-cache + no-cache fixture to prove clean release & reuse
  local dep2_name="vl-cache-compose-dep2-${run_id}"
  local dep2_payload dep2_id
  dep2_payload="$(build_cache_two_component_dep_payload "${dep2_name}" "${pkg_id}" "${dev_id}" "compose" "${oci_cache}" "${rev}" "${oci_nocache}" "${rev}")"
  log "Re-deploying Compose cache deployment '${dep2_name}' to verify release and reuse..."
  dep2_id="$(nbi_create_deployment "${dep2_payload}")"
  nbi_wait_deployment_state "${dep2_id}" "INSTALLED" 90
  pass "Compose re-deployment '${dep2_name}' (${dep2_id}) reached INSTALLED"

  verify_compose_cache_applied "${docker_host}" "${fake_pqos_state}" "${run_id}" "redeploy"

  # 5. Clean up re-deployment, verify reset to default, and delete packages
  log "Cleaning up Compose cache deployment '${dep2_name}' and packages..."
  nbi_delete_deployment "${dep2_id}"
  nbi_wait_deployment_deleted "${dep2_id}" 90
  wait_compose_containers_removed "${docker_host}" "margo.it/suite=cache" 45 \
    || die "Leftover cache-suite containers remain on ${docker_host} after cleanup"
  verify_compose_pqos_default_state "${fake_pqos_state}" "final-cleanup" 15

  nbi_delete_package "${pkg_id}"
  nbi_delete_package "${pkg_overcap_id}"
  nbi_wait_package_deleted "${pkg_id}" 30
  nbi_wait_package_deleted "${pkg_overcap_id}" 30
  pass "Compose cache cleanup complete (deployment, containers, pqos state, and packages clean)"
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

verify_helm_balloons_policy_rdt_clean() {
  local kubeconfig="$1"
  local policy_ns="$2"
  local policy_name="$3"
  local phase="$4"
  local removed_part="${5:-}"
  local removed_class="${6:-}"
  local timeout_s="${7:-15}"

  local i policy_json ok
  for i in $(seq 1 "${timeout_s}"); do
    policy_json="$(kubectl_run "${kubeconfig}" -n "${policy_ns}" get "balloonspolicies.config.nri/${policy_name}" -o json 2>/dev/null || true)"
    if [[ -n "${policy_json}" ]]; then
      ok="$(jq -r --arg part "${removed_part}" --arg cls "${removed_class}" '
        ((.spec.control.rdt.partitions // {}) | length == 0) and
        ((.spec.control.rdt.classes // {}) | length == 0) and
        (if $part != "" then ((.spec.control.rdt.partitions // {}) | has($part) | not) else true end) and
        (if $cls != "" then
          ((.spec.control.rdt.classes // {}) | has($cls) | not) and
          ([(.spec.control.rdt.partitions // {})[] | (.classes // {}) | has($cls)] | any | not)
        else true end)
      ' <<<"${policy_json}" 2>/dev/null || echo "false")"
      if [[ "${ok}" == "true" ]]; then
        if [[ -n "${removed_part}" ]]; then
          pass "Helm (${phase}): BalloonsPolicy ${policy_ns}/${policy_name} RDT partition '${removed_part}' and class '${removed_class}' removed (0 partitions remain)"
        else
          pass "Helm (${phase}): BalloonsPolicy ${policy_ns}/${policy_name} has no RDT partitions or classes"
        fi
        return 0
      fi
    fi
    sleep 1
  done

  die "Helm (${phase}): BalloonsPolicy ${policy_ns}/${policy_name} still has RDT entries: $(jq -c '.spec.control.rdt' <<<"${policy_json:-{}}")"
}

verify_helm_cache_applied() {
  local kubeconfig="$1"
  local policy_ns="$2"
  local policy_name="$3"
  local run_id="$4"
  local phase="$5"

  local cache_ref nocache_ref cache_ns cache_pod nocache_ns nocache_pod
  cache_ref="$(wait_helm_component_pod "${kubeconfig}" "${run_id}" "cache-worker" 60)" \
    || die "Helm (${phase}): pod for 'cache-worker' (run=${run_id}) is not Running/Ready"
  nocache_ref="$(wait_helm_component_pod "${kubeconfig}" "${run_id}" "nocache-worker" 60)" \
    || die "Helm (${phase}): pod for 'nocache-worker' (run=${run_id}) is not Running/Ready"
  read -r cache_ns cache_pod <<< "${cache_ref}"
  read -r nocache_ns nocache_pod <<< "${nocache_ref}"

  local cache_pod_json nocache_pod_json
  cache_pod_json="$(kubectl_run "${kubeconfig}" -n "${cache_ns}" get pod "${cache_pod}" -o json)"
  nocache_pod_json="$(kubectl_run "${kubeconfig}" -n "${nocache_ns}" get pod "${nocache_pod}" -o json)"

  local cache_balloon nocache_balloon
  cache_balloon="$(jq -r '.metadata.annotations["balloon.balloons.resource-policy.nri.io/pod"] // ""' <<<"${cache_pod_json}")"
  nocache_balloon="$(jq -r '.metadata.annotations["balloon.balloons.resource-policy.nri.io/pod"] // ""' <<<"${nocache_pod_json}")"

  if [[ ! "${cache_balloon}" =~ ^ipc([0-9]+)$ ]]; then
    die "Helm (${phase}): cache-worker pod ${cache_ns}/${cache_pod} missing/invalid balloon annotation (got: '${cache_balloon}')"
  fi
  assert_single_isolated_cpu "${BASH_REMATCH[1]}" "Helm (${phase}) cache-worker balloon '${cache_balloon}'"

  if [[ ! "${nocache_balloon}" =~ ^ipc([0-9]+)$ ]]; then
    die "Helm (${phase}): nocache-worker pod ${nocache_ns}/${nocache_pod} missing/invalid balloon annotation (got: '${nocache_balloon}')"
  fi
  assert_single_isolated_cpu "${BASH_REMATCH[1]}" "Helm (${phase}) nocache-worker balloon '${nocache_balloon}'"

  if [[ "${cache_balloon}" == "${nocache_balloon}" ]]; then
    die "Helm (${phase}): cache-worker and nocache-worker share balloon '${cache_balloon}'"
  fi

  local cache_rdt_class nocache_rdt_class
  cache_rdt_class="$(jq -r '.metadata.annotations["rdtclass.resource-policy.nri.io/pod"] // ""' <<<"${cache_pod_json}")"
  nocache_rdt_class="$(jq -r '.metadata.annotations["rdtclass.resource-policy.nri.io/pod"] // ""' <<<"${nocache_pod_json}")"

  [[ -n "${cache_rdt_class}" ]] \
    || die "Helm (${phase}): cache-worker pod ${cache_ns}/${cache_pod} missing 'rdtclass.resource-policy.nri.io/pod' annotation"
  if [[ -n "${nocache_rdt_class}" ]]; then
    die "Helm (${phase}): nocache-worker pod ${nocache_ns}/${nocache_pod} unexpectedly carries 'rdtclass.resource-policy.nri.io/pod=${nocache_rdt_class}'"
  fi

  local policy_json part_count part_name cache_id class_l3_unified mask_hex
  policy_json="$(kubectl_run "${kubeconfig}" -n "${policy_ns}" get "balloonspolicies.config.nri/${policy_name}" -o json)"

  part_count="$(jq -r '(.spec.control.rdt.partitions // {}) | length' <<<"${policy_json}")"
  if [[ "${part_count}" != "1" ]]; then
    die "Helm (${phase}): expected exactly 1 RDT partition in BalloonsPolicy ${policy_ns}/${policy_name}, got ${part_count}: $(jq -c '.spec.control.rdt.partitions // {}' <<<"${policy_json}")"
  fi

  part_name="$(jq -r --arg cls "${cache_rdt_class}" '
    .spec.control.rdt.partitions // {} | to_entries[] | select((.value.classes // {}) | has($cls)) | .key
  ' <<<"${policy_json}" | head -n 1)"
  [[ -n "${part_name}" ]] \
    || die "Helm (${phase}): BalloonsPolicy ${policy_ns}/${policy_name} has no RDT partition defining class '${cache_rdt_class}': $(jq -c '.spec.control.rdt' <<<"${policy_json}")"

  cache_id="$(jq -er --arg part "${part_name}" --arg cls "${cache_rdt_class}" '
    .spec.control.rdt.partitions[$part].classes[$cls].l3Allocation | keys | first
  ' <<<"${policy_json}")" \
    || die "Helm (${phase}): RDT class '${cache_rdt_class}' in partition '${part_name}' missing l3Allocation"

  class_l3_unified="$(jq -er --arg part "${part_name}" --arg cls "${cache_rdt_class}" --arg cid "${cache_id}" '
    .spec.control.rdt.partitions[$part].classes[$cls].l3Allocation[$cid].unified
  ' <<<"${policy_json}")" \
    || die "Helm (${phase}): RDT class '${cache_rdt_class}' missing l3Allocation['${cache_id}'].unified"
  if [[ "${class_l3_unified}" != "100%" ]]; then
    die "Helm (${phase}): RDT class '${cache_rdt_class}' l3Allocation['${cache_id}'].unified='${class_l3_unified}', expected '100%'"
  fi

  mask_hex="$(jq -er --arg part "${part_name}" --arg cid "${cache_id}" '
    .spec.control.rdt.partitions[$part].l3Allocation[$cid].unified
  ' <<<"${policy_json}")" \
    || die "Helm (${phase}): RDT partition '${part_name}' missing l3Allocation['${cache_id}'].unified mask"

  assert_contiguous_way_mask "${mask_hex}" "${EXPECTED_WAYS}" "Helm (${phase}) BalloonsPolicy partition '${part_name}' cache ${cache_id}"

  pass "Helm (${phase}): cache-worker (pod=${cache_ns}/${cache_pod}, balloon=${cache_balloon}) annotated with rdtclass='${cache_rdt_class}' matching BalloonsPolicy partition '${part_name}' contiguous ${EXPECTED_WAYS}-way mask ${mask_hex}; nocache-worker (pod=${nocache_ns}/${nocache_pod}, balloon=${nocache_balloon}) has no rdtclass annotation" >&2
  printf '%s %s\n' "${part_name}" "${cache_rdt_class}"
}

run_cache_for_helm() {
  local dev_id kubeconfig policy_ns policy_name
  dev_id="$(device_field helm id)"
  kubeconfig="$(device_field helm kubeconfig)"
  policy_ns="$(device_field helm policyNamespace)"
  policy_name="$(device_field helm policyName)"

  [[ -s "${kubeconfig}" ]] \
    || die "helm.kubeconfig missing or empty: ${kubeconfig}"
  [[ -n "${policy_ns}" && -n "${policy_name}" ]] \
    || die "helm.policyNamespace and helm.policyName must be non-empty"

  verify_device_onboarded_capabilities "helm" "${dev_id}"

  kubectl_run "${kubeconfig}" -n "${policy_ns}" get "balloonspolicies.config.nri/${policy_name}" >/dev/null 2>&1 \
    || die "BalloonsPolicy ${policy_ns}/${policy_name} not found in cluster"

  verify_helm_balloons_policy_rdt_clean "${kubeconfig}" "${policy_ns}" "${policy_name}" "pre-flight" "" "" 5

  local run_id="cache-$(date +%s)-$$"
  local fixture_dir="${FIXTURES_DIR}/helm/cache"
  local fixture_overcap_dir="${FIXTURES_DIR}/helm/cache-overcap"
  local work_dir
  work_dir="$(mktemp -d)"

  local org="library"
  local rev="0.1.0-${run_id}"
  local oci_cache="oci://${REGISTRY_ALIAS}/${org}/vl-cache-helm-cache-worker"
  local oci_nocache="oci://${REGISTRY_ALIAS}/${org}/vl-cache-helm-nocache-worker"
  local oci_overcap="oci://${REGISTRY_ALIAS}/${org}/vl-cache-helm-overcap-worker"

  local pkg_repo="${org}/vl-cache-helm-app"
  local pkg_overcap_repo="${org}/vl-cache-overcap-helm-app"
  local pkg_tag="${run_id}"
  local pkg_name="vl-cache-helm-pkg-${run_id}"
  local pkg_overcap_name="vl-cache-overcap-helm-pkg-${run_id}"

  log "Rendering and pushing Helm cache fixtures (run_id=${run_id})..."
  local comp chart_work
  for comp in cache-worker nocache-worker overcap-worker; do
    chart_work="${work_dir}/helm-${comp}"
    cp -R "${fixture_dir}/code/helm" "${chart_work}"
    render_template \
      "${fixture_dir}/code/helm/Chart.yaml" \
      "${chart_work}/Chart.yaml" \
      "COMPONENT_NAME=${comp}"
    render_template \
      "${fixture_dir}/code/helm/values.yaml" \
      "${chart_work}/values.yaml" \
      "REGISTRY_ALIAS=${REGISTRY_ALIAS}" \
      "COMPONENT_NAME=${comp}" \
      "RUN_ID=${run_id}"
    push_helm_chart "${chart_work}" "${org}" "${rev}"
  done

  render_template \
    "${fixture_dir}/margo-package/margo.yaml" \
    "${work_dir}/margo-cache.yaml" \
    "COMPONENT_CACHE_REPO=${oci_cache}" \
    "COMPONENT_CACHE_REVISION=${rev}" \
    "COMPONENT_NOCACHE_REPO=${oci_nocache}" \
    "COMPONENT_NOCACHE_REVISION=${rev}"
  push_margo_package "${work_dir}/margo-cache.yaml" "${pkg_repo}" "${pkg_tag}"

  render_template \
    "${fixture_overcap_dir}/margo-package/margo.yaml" \
    "${work_dir}/margo-overcap.yaml" \
    "COMPONENT_OVERCAP_REPO=${oci_overcap}" \
    "COMPONENT_OVERCAP_REVISION=${rev}"
  push_margo_package "${work_dir}/margo-overcap.yaml" "${pkg_overcap_repo}" "${pkg_tag}"
  rm -rf "${work_dir}"
  pass "Pushed Helm cache charts and Margo packages (${REQUESTED_CACHE_KI}Ki + ${OVERCAP_CACHE_KI}Ki overcap)"

  log "Onboarding Helm cache packages via NBI..."
  local pkg_id pkg_overcap_id
  pkg_id="$(nbi_onboard_package "${pkg_name}" "${pkg_repo}" "${pkg_tag}")"
  pkg_overcap_id="$(nbi_onboard_package "${pkg_overcap_name}" "${pkg_overcap_repo}" "${pkg_tag}")"
  nbi_wait_package_onboarded "${pkg_id}" 60
  nbi_wait_package_onboarded "${pkg_overcap_id}" 60
  pass "Onboarded Helm cache package (${pkg_id}) and overcap package (${pkg_overcap_id})"

  # 1. Deploy exclusive-cache + no-cache fixture and verify BalloonsPolicy + pod annotations
  local dep1_name="vl-cache-helm-dep1-${run_id}"
  local dep1_payload dep1_id
  dep1_payload="$(build_cache_two_component_dep_payload "${dep1_name}" "${pkg_id}" "${dev_id}" "helm" "${oci_cache}" "${rev}" "${oci_nocache}" "${rev}")"
  log "Deploying initial Helm cache deployment '${dep1_name}'..."
  dep1_id="$(nbi_create_deployment "${dep1_payload}")"
  nbi_wait_deployment_state "${dep1_id}" "INSTALLED" 90
  pass "Helm deployment '${dep1_name}' (${dep1_id}) reached INSTALLED"

  local rdt_ref1 part1 class1
  rdt_ref1="$(verify_helm_cache_applied "${kubeconfig}" "${policy_ns}" "${policy_name}" "${run_id}" "initial")"
  read -r part1 class1 <<< "${rdt_ref1}"

  # 2. Delete active cache deployment, confirm pods removed and RDT partition/class removed from BalloonsPolicy
  log "Deleting Helm cache deployment '${dep1_name}' (${dep1_id})..."
  nbi_delete_deployment "${dep1_id}"
  nbi_wait_deployment_deleted "${dep1_id}" 90
  wait_helm_pods_removed "${kubeconfig}" "margo.it/run=${run_id}" 60 \
    || die "Helm pods for run '${run_id}' remained after deleting ${dep1_id}"
  verify_helm_balloons_policy_rdt_clean "${kubeconfig}" "${policy_ns}" "${policy_name}" "after-delete" "${part1}" "${class1}" 15

  # 3. Attempt over-capacity (9216Ki) cache deployment — must reject/FAIL without leaking RDT entries
  local overcap_name="vl-cache-helm-overcap-${run_id}"
  local overcap_payload
  overcap_payload="$(build_cache_overcap_dep_payload "${overcap_name}" "${pkg_overcap_id}" "${dev_id}" "helm" "${oci_overcap}" "${rev}")"
  log "Testing over-capacity (${OVERCAP_CACHE_KI}Ki) Helm cache deployment '${overcap_name}'..."
  assert_overcap_deployment_rejected_or_failed "Helm" "${overcap_name}" "${overcap_payload}"
  wait_helm_pods_removed "${kubeconfig}" "margo.it/run=${run_id}" 30 \
    || die "Helm pods remained after rejected/failed over-capacity cache deployment"
  verify_helm_balloons_policy_rdt_clean "${kubeconfig}" "${policy_ns}" "${policy_name}" "after-overcap" "" "" 15

  # 4. Re-deploy exclusive-cache + no-cache fixture to prove clean release & reuse
  local dep2_name="vl-cache-helm-dep2-${run_id}"
  local dep2_payload dep2_id
  dep2_payload="$(build_cache_two_component_dep_payload "${dep2_name}" "${pkg_id}" "${dev_id}" "helm" "${oci_cache}" "${rev}" "${oci_nocache}" "${rev}")"
  log "Re-deploying Helm cache deployment '${dep2_name}' to verify release and reuse..."
  dep2_id="$(nbi_create_deployment "${dep2_payload}")"
  nbi_wait_deployment_state "${dep2_id}" "INSTALLED" 90
  pass "Helm re-deployment '${dep2_name}' (${dep2_id}) reached INSTALLED"

  local rdt_ref2 part2 class2
  rdt_ref2="$(verify_helm_cache_applied "${kubeconfig}" "${policy_ns}" "${policy_name}" "${run_id}" "redeploy")"
  read -r part2 class2 <<< "${rdt_ref2}"

  # 5. Clean up re-deployment, verify BalloonsPolicy clean, and delete packages
  log "Cleaning up Helm cache deployment '${dep2_name}' and packages..."
  nbi_delete_deployment "${dep2_id}"
  nbi_wait_deployment_deleted "${dep2_id}" 90
  wait_helm_pods_removed "${kubeconfig}" "margo.it/suite=cache" 60 \
    || die "Leftover cache-suite pods remain in Kubernetes cluster after cleanup"
  verify_helm_balloons_policy_rdt_clean "${kubeconfig}" "${policy_ns}" "${policy_name}" "final-cleanup" "${part2}" "${class2}" 15

  nbi_delete_package "${pkg_id}"
  nbi_delete_package "${pkg_overcap_id}"
  nbi_wait_package_deleted "${pkg_id}" 30
  nbi_wait_package_deleted "${pkg_overcap_id}" 30
  pass "Helm cache cleanup complete (deployment, pods, BalloonsPolicy RDT, and packages clean)"
}

main() {
  verify_cache_profile_requirements

  local ran_any=0
  if has_device compose; then
    run_cache_for_compose
    ran_any=1
  fi
  if has_device helm; then
    run_cache_for_helm
    ran_any=1
  fi

  if (( ran_any == 0 )); then
    die "No supported devices found in ${ENV_FILE}"
  fi
}

main "$@"
