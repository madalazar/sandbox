#!/usr/bin/env bash
set -euo pipefail

SUITE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IT_DIR="$(cd "${SUITE_DIR}/.." && pwd)"
FIXTURES_DIR="${IT_DIR}/fixtures"
SUITE_NAME="pinning"

# shellcheck source=./lib.sh
source "${SUITE_DIR}/lib.sh"

ENV_FILE="${1:-}"
[[ -n "${ENV_FILE}" ]] || die "Usage: $0 <path-to-env.json>"

load_env_descriptor "${ENV_FILE}"

verify_pinning_profile_requirements() {
  if (( PROFILE_ISOLATED_COUNT < 2 )); then
    die "Profile '${PROFILE_NAME}' must declare at least 2 isolated CPUs for pinning suite (got: ${PROFILE_ISOLATED_COUNT})"
  fi
  pass "Profile '${PROFILE_NAME}' provides ${PROFILE_ISOLATED_COUNT} isolated CPUs: ${PROFILE_ISOLATED_CPUS_JSON}"
}

verify_compose_component_pinned() {
  local docker_host="$1"
  local run_id="$2"
  local component="$3"

  local cid
  cid="$(wait_compose_component_container_id "${docker_host}" "${run_id}" "${component}" 45)" \
    || die "Compose container for component '${component}' (run=${run_id}) not running on ${docker_host}"

  local cpuset_cfg proc_allowed cgroup_eff
  cpuset_cfg="$(DOCKER_HOST="${docker_host}" docker inspect --format '{{.HostConfig.CpusetCpus}}' "${cid}" | tr -d '[:space:]')"
  proc_allowed="$(DOCKER_HOST="${docker_host}" docker exec "${cid}" sh -c "awk '/^Cpus_allowed_list:/ {print \$2}' /proc/1/status" | tr -d '[:space:]')"
  cgroup_eff="$(DOCKER_HOST="${docker_host}" docker exec "${cid}" cat /sys/fs/cgroup/cpuset.cpus.effective | tr -d '[:space:]')"

  assert_single_isolated_cpu "${cpuset_cfg}" "Compose ${component} HostConfig.CpusetCpus"
  assert_single_isolated_cpu "${proc_allowed}" "Compose ${component} /proc/1/status Cpus_allowed_list"
  assert_single_isolated_cpu "${cgroup_eff}" "Compose ${component} /sys/fs/cgroup/cpuset.cpus.effective"

  if [[ "${proc_allowed}" != "${cpuset_cfg}" || "${cgroup_eff}" != "${cpuset_cfg}" ]]; then
    die "Compose ${component} CPU pinning mismatch: HostConfig.CpusetCpus=${cpuset_cfg}, Cpus_allowed_list=${proc_allowed}, cpuset.cpus.effective=${cgroup_eff}"
  fi

  pass "Compose component '${component}' (container=${cid}) pinned to isolated CPU ${cpuset_cfg} (CpusetCpus=${cpuset_cfg}, Cpus_allowed_list=${proc_allowed}, cpuset.cpus.effective=${cgroup_eff})" >&2
  printf '%s\n' "${cpuset_cfg}"
}

verify_compose_two_component_disjoint_pinning() {
  local docker_host="$1"
  local run_id="$2"
  local phase="$3"

  local cpu_a cpu_b
  cpu_a="$(verify_compose_component_pinned "${docker_host}" "${run_id}" "worker-a")"
  cpu_b="$(verify_compose_component_pinned "${docker_host}" "${run_id}" "worker-b")"

  if [[ "${cpu_a}" == "${cpu_b}" ]]; then
    die "Compose (${phase}): worker-a and worker-b overlap on CPU ${cpu_a}; expected disjoint CPUs from ${PROFILE_ISOLATED_CPUS_JSON}"
  fi
  pass "Compose (${phase}): worker-a (CPU ${cpu_a}) and worker-b (CPU ${cpu_b}) pinned to disjoint isolated CPUs from ${PROFILE_ISOLATED_CPUS_JSON}"
}

build_two_component_dep_payload() {
  local dep_name="$1"
  local pkg_id="$2"
  local dev_id="$3"
  local profile_type="$4"
  local repo_a="$5"
  local rev_a="$6"
  local repo_b="$7"
  local rev_b="$8"

  jq -nc \
    --arg name "${dep_name}" \
    --arg pkgId "${pkg_id}" \
    --arg devId "${dev_id}" \
    --arg ptype "${profile_type}" \
    --arg repoA "${repo_a}" \
    --arg revA "${rev_a}" \
    --arg repoB "${repo_b}" \
    --arg revB "${rev_b}" \
    '{
      metadata: { name: $name },
      spec: {
        appPackageRef: { id: $pkgId },
        deviceRef: { id: $devId },
        deploymentProfile: {
          type: $ptype,
          components: [
            {
              name: "worker-a",
              properties: { repository: $repoA, revision: $revA, wait: false },
              deviceConstraints: {
                capacityRequirements: {
                  cpu: [
                    { name: "worker-a", cores: 1, class: "performance", type: "isolated", architectures: ["amd64"] }
                  ]
                }
              }
            },
            {
              name: "worker-b",
              properties: { repository: $repoB, revision: $revB, wait: false },
              deviceConstraints: {
                capacityRequirements: {
                  cpu: [
                    { name: "worker-b", cores: 1, class: "performance", type: "isolated", architectures: ["amd64"] }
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

build_three_component_overcap_dep_payload() {
  local dep_name="$1"
  local pkg_id="$2"
  local dev_id="$3"
  local profile_type="$4"
  local repo_a="$5"
  local rev_a="$6"
  local repo_b="$7"
  local rev_b="$8"
  local repo_c="$9"
  local rev_c="${10}"

  jq -nc \
    --arg name "${dep_name}" \
    --arg pkgId "${pkg_id}" \
    --arg devId "${dev_id}" \
    --arg ptype "${profile_type}" \
    --arg repoA "${repo_a}" \
    --arg revA "${rev_a}" \
    --arg repoB "${repo_b}" \
    --arg revB "${rev_b}" \
    --arg repoC "${repo_c}" \
    --arg revC "${rev_c}" \
    '{
      metadata: { name: $name },
      spec: {
        appPackageRef: { id: $pkgId },
        deviceRef: { id: $devId },
        deploymentProfile: {
          type: $ptype,
          components: [
            {
              name: "worker-a",
              properties: { repository: $repoA, revision: $revA, wait: false },
              deviceConstraints: {
                capacityRequirements: {
                  cpu: [
                    { name: "worker-a", cores: 1, class: "performance", type: "isolated", architectures: ["amd64"] }
                  ]
                }
              }
            },
            {
              name: "worker-b",
              properties: { repository: $repoB, revision: $revB, wait: false },
              deviceConstraints: {
                capacityRequirements: {
                  cpu: [
                    { name: "worker-b", cores: 1, class: "performance", type: "isolated", architectures: ["amd64"] }
                  ]
                }
              }
            },
            {
              name: "worker-c",
              properties: { repository: $repoC, revision: $revC, wait: false },
              deviceConstraints: {
                capacityRequirements: {
                  cpu: [
                    { name: "worker-c", cores: 1, class: "performance", type: "isolated", architectures: ["amd64"] }
                  ]
                }
              }
            }
          ],
          deviceConstraints: {
            capacityRequirements: {
              memory: { size: "192Mi" },
              storage: "192Mi"
            }
          }
        }
      }
    }'
}

run_pinning_for_compose() {
  local dev_id docker_host
  dev_id="$(device_field compose id)"
  docker_host="$(device_field compose dockerHost)"

  [[ "${docker_host}" == tcp://* || "${docker_host}" == unix://* ]] \
    || die "compose.dockerHost must be tcp://... or unix://... (got: ${docker_host})"

  verify_device_onboarded_capabilities "compose" "${dev_id}"

  DOCKER_HOST="${docker_host}" docker info >/dev/null 2>&1 \
    || die "Cannot reach Compose inner Docker daemon at ${docker_host}"

  local run_id="pin-$(date +%s)-$$"
  local fixture_2_dir="${FIXTURES_DIR}/compose/pinning"
  local fixture_3_dir="${FIXTURES_DIR}/compose/pinning-overcap"
  local work_dir
  work_dir="$(mktemp -d)"

  local rev="0.1.0-${run_id}"
  local repo_a_path="library/vl-pinning-compose-worker-a"
  local repo_b_path="library/vl-pinning-compose-worker-b"
  local repo_c_path="library/vl-pinning-compose-worker-c"
  local oci_a="oci://${REGISTRY_ALIAS}/${repo_a_path}"
  local oci_b="oci://${REGISTRY_ALIAS}/${repo_b_path}"
  local oci_c="oci://${REGISTRY_ALIAS}/${repo_c_path}"

  local pkg2_repo="library/vl-pinning-compose-app"
  local pkg3_repo="library/vl-pinning-overcap-compose-app"
  local pkg_tag="${run_id}"
  local pkg2_name="vl-pinning-compose-pkg-${run_id}"
  local pkg3_name="vl-pinning-overcap-compose-pkg-${run_id}"

  log "Rendering and pushing Compose pinning fixtures (run_id=${run_id})..."
  local comp repo_path
  for comp in worker-a worker-b worker-c; do
    repo_path="library/vl-pinning-compose-${comp}"
    render_template \
      "${fixture_2_dir}/code/compose/compose.yaml" \
      "${work_dir}/${comp}-compose.yaml" \
      "REGISTRY_ALIAS=${REGISTRY_ALIAS}" \
      "COMPONENT_NAME=${comp}" \
      "RUN_ID=${run_id}"
    push_compose_archive "${work_dir}/${comp}-compose.yaml" "${comp}" "${repo_path}" "${rev}"
  done

  render_template \
    "${fixture_2_dir}/margo-package/margo.yaml" \
    "${work_dir}/margo-2core.yaml" \
    "COMPONENT_A_REPO=${oci_a}" \
    "COMPONENT_A_REVISION=${rev}" \
    "COMPONENT_B_REPO=${oci_b}" \
    "COMPONENT_B_REVISION=${rev}"
  push_margo_package "${work_dir}/margo-2core.yaml" "${pkg2_repo}" "${pkg_tag}"

  render_template \
    "${fixture_3_dir}/margo-package/margo.yaml" \
    "${work_dir}/margo-3core.yaml" \
    "COMPONENT_A_REPO=${oci_a}" \
    "COMPONENT_A_REVISION=${rev}" \
    "COMPONENT_B_REPO=${oci_b}" \
    "COMPONENT_B_REVISION=${rev}" \
    "COMPONENT_C_REPO=${oci_c}" \
    "COMPONENT_C_REVISION=${rev}"
  push_margo_package "${work_dir}/margo-3core.yaml" "${pkg3_repo}" "${pkg_tag}"
  rm -rf "${work_dir}"
  pass "Pushed Compose pinning component archives and Margo packages (2-core + 3-core overcap)"

  log "Onboarding Compose pinning packages via NBI..."
  local pkg2_id pkg3_id
  pkg2_id="$(nbi_onboard_package "${pkg2_name}" "${pkg2_repo}" "${pkg_tag}")"
  pkg3_id="$(nbi_onboard_package "${pkg3_name}" "${pkg3_repo}" "${pkg_tag}")"
  nbi_wait_package_onboarded "${pkg2_id}" 60
  nbi_wait_package_onboarded "${pkg3_id}" 60
  pass "Onboarded Compose 2-core package (${pkg2_id}) and 3-core overcap package (${pkg3_id})"

  # 1. Deploy 2-component isolated-core fixture and verify disjoint pinning
  local dep1_name="vl-pinning-compose-dep1-${run_id}"
  local dep1_payload dep1_id
  dep1_payload="$(build_two_component_dep_payload "${dep1_name}" "${pkg2_id}" "${dev_id}" "compose" "${oci_a}" "${rev}" "${oci_b}" "${rev}")"
  log "Deploying initial 2-core Compose deployment '${dep1_name}'..."
  dep1_id="$(nbi_create_deployment "${dep1_payload}")"
  nbi_wait_deployment_state "${dep1_id}" "INSTALLED" 90
  pass "Compose deployment '${dep1_name}' (${dep1_id}) reached INSTALLED"

  verify_compose_two_component_disjoint_pinning "${docker_host}" "${run_id}" "initial"

  # 2. Delete active 2-core deployment and verify container removal
  log "Deleting Compose deployment '${dep1_name}' (${dep1_id})..."
  nbi_delete_deployment "${dep1_id}"
  nbi_wait_deployment_deleted "${dep1_id}" 90
  wait_compose_containers_removed "${docker_host}" "margo.it/run=${run_id}" 45 \
    || die "Compose containers for run '${run_id}' remained after deleting ${dep1_id}"
  pass "Compose deployment '${dep1_name}' deleted and containers removed"

  # 3. Attempt over-capacity 3-core deployment (must be rejected or transition to FAILED without leaking)
  local overcap_name="vl-pinning-compose-overcap-${run_id}"
  local overcap_payload
  overcap_payload="$(build_three_component_overcap_dep_payload "${overcap_name}" "${pkg3_id}" "${dev_id}" "compose" "${oci_a}" "${rev}" "${oci_b}" "${rev}" "${oci_c}" "${rev}")"
  log "Testing over-capacity 3-core Compose deployment '${overcap_name}'..."
  assert_overcap_deployment_rejected_or_failed "Compose" "${overcap_name}" "${overcap_payload}"
  wait_compose_containers_removed "${docker_host}" "margo.it/run=${run_id}" 30 \
    || die "Compose containers remained after rejected/failed over-capacity deployment"

  # 4. Re-deploy 2-core fixture immediately to prove isolated cores were released & no reservations leaked
  local dep2_name="vl-pinning-compose-dep2-${run_id}"
  local dep2_payload dep2_id
  dep2_payload="$(build_two_component_dep_payload "${dep2_name}" "${pkg2_id}" "${dev_id}" "compose" "${oci_a}" "${rev}" "${oci_b}" "${rev}")"
  log "Re-deploying 2-core Compose deployment '${dep2_name}' to verify core release and reuse..."
  dep2_id="$(nbi_create_deployment "${dep2_payload}")"
  nbi_wait_deployment_state "${dep2_id}" "INSTALLED" 90
  pass "Compose re-deployment '${dep2_name}' (${dep2_id}) reached INSTALLED"

  verify_compose_two_component_disjoint_pinning "${docker_host}" "${run_id}" "redeploy"

  # 5. Clean up re-deployed 2-core deployment and both packages
  log "Cleaning up Compose deployment '${dep2_name}' and packages..."
  nbi_delete_deployment "${dep2_id}"
  nbi_wait_deployment_deleted "${dep2_id}" 90
  wait_compose_containers_removed "${docker_host}" "margo.it/suite=pinning" 45 \
    || die "Leftover pinning-suite containers remain on ${docker_host} after cleanup"

  nbi_delete_package "${pkg2_id}"
  nbi_delete_package "${pkg3_id}"
  nbi_wait_package_deleted "${pkg2_id}" 30
  nbi_wait_package_deleted "${pkg3_id}" 30
  pass "Compose pinning cleanup complete (deployment, containers, and packages removed)"
}

verify_helm_component_pinned() {
  local kubeconfig="$1"
  local run_id="$2"
  local component="$3"
  local enforce_cpuset="$4"

  local pod_ref pod_ns pod_name
  pod_ref="$(wait_helm_component_pod "${kubeconfig}" "${run_id}" "${component}" 60)" \
    || die "Helm pod for component '${component}' (run=${run_id}) is not Running/Ready"
  read -r pod_ns pod_name <<< "${pod_ref}"

  local balloon
  balloon="$(kubectl_run "${kubeconfig}" -n "${pod_ns}" get pod "${pod_name}" -o json \
    | jq -r '.metadata.annotations["balloon.balloons.resource-policy.nri.io/pod"] // ""')"

  if [[ ! "${balloon}" =~ ^ipc([0-9]+)$ ]]; then
    die "Helm ${component} pod ${pod_ns}/${pod_name} has invalid or missing balloon annotation 'balloon.balloons.resource-policy.nri.io/pod' (got: '${balloon}')"
  fi
  local balloon_cpu="${BASH_REMATCH[1]}"
  assert_single_isolated_cpu "${balloon_cpu}" "Helm ${component} balloon annotation '${balloon}'"

  local actual_cpu=""
  if [[ "${enforce_cpuset}" == "true" ]]; then
    local proc_allowed cgroup_eff
    proc_allowed="$(kubectl_run "${kubeconfig}" -n "${pod_ns}" exec "${pod_name}" -- sh -c "awk '/^Cpus_allowed_list:/ {print \$2}' /proc/1/status" | tr -d '[:space:]')"
    cgroup_eff="$(kubectl_run "${kubeconfig}" -n "${pod_ns}" exec "${pod_name}" -- cat /sys/fs/cgroup/cpuset.cpus.effective | tr -d '[:space:]')"

    assert_single_isolated_cpu "${proc_allowed}" "Helm ${component} /proc/1/status Cpus_allowed_list"
    assert_single_isolated_cpu "${cgroup_eff}" "Helm ${component} /sys/fs/cgroup/cpuset.cpus.effective"

    if [[ "${proc_allowed}" != "${cgroup_eff}" ]]; then
      die "Helm ${component} pod ${pod_ns}/${pod_name} CPU pinning mismatch: Cpus_allowed_list=${proc_allowed}, cpuset.cpus.effective=${cgroup_eff}"
    fi
    actual_cpu="${proc_allowed}"
    pass "Helm component '${component}' (pod=${pod_ns}/${pod_name}) pinned to balloon '${balloon}' and isolated CPU ${actual_cpu} (Cpus_allowed_list=${proc_allowed}, cpuset.cpus.effective=${cgroup_eff})" >&2
  else
    log "Helm enforceCpuset=false: falling back to balloon-annotation verification for '${component}' (pod=${pod_ns}/${pod_name}, balloon=${balloon})" >&2
    pass "Helm component '${component}' (pod=${pod_ns}/${pod_name}) annotated with isolated balloon '${balloon}' (enforceCpuset=false fallback)" >&2
  fi

  printf '%s %s\n' "${balloon}" "${actual_cpu}"
}

verify_helm_two_component_disjoint_pinning() {
  local kubeconfig="$1"
  local run_id="$2"
  local enforce_cpuset="$3"
  local phase="$4"

  local res_a res_b balloon_a cpu_a balloon_b cpu_b
  res_a="$(verify_helm_component_pinned "${kubeconfig}" "${run_id}" "worker-a" "${enforce_cpuset}")"
  res_b="$(verify_helm_component_pinned "${kubeconfig}" "${run_id}" "worker-b" "${enforce_cpuset}")"
  read -r balloon_a cpu_a <<< "${res_a}"
  read -r balloon_b cpu_b <<< "${res_b}"

  if [[ "${balloon_a}" == "${balloon_b}" ]]; then
    die "Helm (${phase}): worker-a and worker-b share the same balloon annotation '${balloon_a}'; expected distinct isolated balloons"
  fi

  if [[ "${enforce_cpuset}" == "true" ]]; then
    if [[ "${cpu_a}" == "${cpu_b}" ]]; then
      die "Helm (${phase}): worker-a and worker-b overlap on CPU ${cpu_a}; expected disjoint CPUs from ${PROFILE_ISOLATED_CPUS_JSON}"
    fi
    pass "Helm (${phase}): worker-a (balloon=${balloon_a}, CPU=${cpu_a}) and worker-b (balloon=${balloon_b}, CPU=${cpu_b}) pinned to distinct balloons and disjoint isolated CPUs from ${PROFILE_ISOLATED_CPUS_JSON}"
  else
    pass "Helm (${phase}): worker-a (balloon=${balloon_a}) and worker-b (balloon=${balloon_b}) assigned distinct isolated balloons (enforceCpuset=false fallback)"
  fi
}

run_pinning_for_helm() {
  local dev_id kubeconfig policy_ns policy_name enforce_cpuset
  dev_id="$(device_field helm id)"
  kubeconfig="$(device_field helm kubeconfig)"
  policy_ns="$(device_field helm policyNamespace)"
  policy_name="$(device_field helm policyName)"
  enforce_cpuset="$(device_field helm enforceCpuset)"

  [[ -s "${kubeconfig}" ]] \
    || die "helm.kubeconfig missing or empty: ${kubeconfig}"
  [[ -n "${policy_ns}" && -n "${policy_name}" ]] \
    || die "helm.policyNamespace and helm.policyName must be non-empty"
  [[ "${enforce_cpuset}" == "true" || "${enforce_cpuset}" == "false" ]] \
    || die "helm.enforceCpuset must be boolean (got: ${enforce_cpuset})"

  verify_device_onboarded_capabilities "helm" "${dev_id}"

  kubectl_run "${kubeconfig}" -n "${policy_ns}" get "balloonspolicies.config.nri/${policy_name}" >/dev/null 2>&1 \
    || die "BalloonsPolicy ${policy_ns}/${policy_name} not found in cluster"

  local run_id="pin-$(date +%s)-$$"
  local fixture_2_dir="${FIXTURES_DIR}/helm/pinning"
  local fixture_3_dir="${FIXTURES_DIR}/helm/pinning-overcap"
  local work_dir
  work_dir="$(mktemp -d)"

  local org="library"
  local rev="0.1.0-${run_id}"
  local oci_a="oci://${REGISTRY_ALIAS}/${org}/vl-pinning-helm-worker-a"
  local oci_b="oci://${REGISTRY_ALIAS}/${org}/vl-pinning-helm-worker-b"
  local oci_c="oci://${REGISTRY_ALIAS}/${org}/vl-pinning-helm-worker-c"

  local pkg2_repo="${org}/vl-pinning-helm-app"
  local pkg3_repo="${org}/vl-pinning-overcap-helm-app"
  local pkg_tag="${run_id}"
  local pkg2_name="vl-pinning-helm-pkg-${run_id}"
  local pkg3_name="vl-pinning-overcap-helm-pkg-${run_id}"

  log "Rendering and pushing Helm pinning fixtures (run_id=${run_id}, enforceCpuset=${enforce_cpuset})..."
  local comp chart_work
  for comp in worker-a worker-b worker-c; do
    chart_work="${work_dir}/helm-${comp}"
    cp -R "${fixture_2_dir}/code/helm" "${chart_work}"
    render_template \
      "${fixture_2_dir}/code/helm/Chart.yaml" \
      "${chart_work}/Chart.yaml" \
      "COMPONENT_NAME=${comp}"
    render_template \
      "${fixture_2_dir}/code/helm/values.yaml" \
      "${chart_work}/values.yaml" \
      "REGISTRY_ALIAS=${REGISTRY_ALIAS}" \
      "COMPONENT_NAME=${comp}" \
      "RUN_ID=${run_id}"
    push_helm_chart "${chart_work}" "${org}" "${rev}"
  done

  render_template \
    "${fixture_2_dir}/margo-package/margo.yaml" \
    "${work_dir}/margo-2core.yaml" \
    "COMPONENT_A_REPO=${oci_a}" \
    "COMPONENT_A_REVISION=${rev}" \
    "COMPONENT_B_REPO=${oci_b}" \
    "COMPONENT_B_REVISION=${rev}"
  push_margo_package "${work_dir}/margo-2core.yaml" "${pkg2_repo}" "${pkg_tag}"

  render_template \
    "${fixture_3_dir}/margo-package/margo.yaml" \
    "${work_dir}/margo-3core.yaml" \
    "COMPONENT_A_REPO=${oci_a}" \
    "COMPONENT_A_REVISION=${rev}" \
    "COMPONENT_B_REPO=${oci_b}" \
    "COMPONENT_B_REVISION=${rev}" \
    "COMPONENT_C_REPO=${oci_c}" \
    "COMPONENT_C_REVISION=${rev}"
  push_margo_package "${work_dir}/margo-3core.yaml" "${pkg3_repo}" "${pkg_tag}"
  rm -rf "${work_dir}"
  pass "Pushed Helm pinning charts and Margo packages (2-core + 3-core overcap)"

  log "Onboarding Helm pinning packages via NBI..."
  local pkg2_id pkg3_id
  pkg2_id="$(nbi_onboard_package "${pkg2_name}" "${pkg2_repo}" "${pkg_tag}")"
  pkg3_id="$(nbi_onboard_package "${pkg3_name}" "${pkg3_repo}" "${pkg_tag}")"
  nbi_wait_package_onboarded "${pkg2_id}" 60
  nbi_wait_package_onboarded "${pkg3_id}" 60
  pass "Onboarded Helm 2-core package (${pkg2_id}) and 3-core overcap package (${pkg3_id})"

  # 1. Deploy 2-component isolated-core fixture and verify disjoint pinning
  local dep1_name="vl-pinning-helm-dep1-${run_id}"
  local dep1_payload dep1_id
  dep1_payload="$(build_two_component_dep_payload "${dep1_name}" "${pkg2_id}" "${dev_id}" "helm" "${oci_a}" "${rev}" "${oci_b}" "${rev}")"
  log "Deploying initial 2-core Helm deployment '${dep1_name}'..."
  dep1_id="$(nbi_create_deployment "${dep1_payload}")"
  nbi_wait_deployment_state "${dep1_id}" "INSTALLED" 90
  pass "Helm deployment '${dep1_name}' (${dep1_id}) reached INSTALLED"

  verify_helm_two_component_disjoint_pinning "${kubeconfig}" "${run_id}" "${enforce_cpuset}" "initial"

  # 2. Delete active 2-core deployment and verify pod removal
  log "Deleting Helm deployment '${dep1_name}' (${dep1_id})..."
  nbi_delete_deployment "${dep1_id}"
  nbi_wait_deployment_deleted "${dep1_id}" 90
  wait_helm_pods_removed "${kubeconfig}" "margo.it/run=${run_id}" 60 \
    || die "Helm pods for run '${run_id}' remained after deleting ${dep1_id}"
  pass "Helm deployment '${dep1_name}' deleted and pods removed"

  # 3. Attempt over-capacity 3-core deployment (must be rejected or transition to FAILED without leaking)
  local overcap_name="vl-pinning-helm-overcap-${run_id}"
  local overcap_payload
  overcap_payload="$(build_three_component_overcap_dep_payload "${overcap_name}" "${pkg3_id}" "${dev_id}" "helm" "${oci_a}" "${rev}" "${oci_b}" "${rev}" "${oci_c}" "${rev}")"
  log "Testing over-capacity 3-core Helm deployment '${overcap_name}'..."
  assert_overcap_deployment_rejected_or_failed "Helm" "${overcap_name}" "${overcap_payload}"
  wait_helm_pods_removed "${kubeconfig}" "margo.it/run=${run_id}" 30 \
    || die "Helm pods remained after rejected/failed over-capacity deployment"

  # 4. Re-deploy 2-core fixture immediately to prove isolated cores were released & no reservations leaked
  local dep2_name="vl-pinning-helm-dep2-${run_id}"
  local dep2_payload dep2_id
  dep2_payload="$(build_two_component_dep_payload "${dep2_name}" "${pkg2_id}" "${dev_id}" "helm" "${oci_a}" "${rev}" "${oci_b}" "${rev}")"
  log "Re-deploying 2-core Helm deployment '${dep2_name}' to verify core release and reuse..."
  dep2_id="$(nbi_create_deployment "${dep2_payload}")"
  nbi_wait_deployment_state "${dep2_id}" "INSTALLED" 90
  pass "Helm re-deployment '${dep2_name}' (${dep2_id}) reached INSTALLED"

  verify_helm_two_component_disjoint_pinning "${kubeconfig}" "${run_id}" "${enforce_cpuset}" "redeploy"

  # 5. Clean up re-deployed 2-core deployment and both packages
  log "Cleaning up Helm deployment '${dep2_name}' and packages..."
  nbi_delete_deployment "${dep2_id}"
  nbi_wait_deployment_deleted "${dep2_id}" 90
  wait_helm_pods_removed "${kubeconfig}" "margo.it/suite=pinning" 60 \
    || die "Leftover pinning-suite pods remain in Kubernetes cluster after cleanup"

  nbi_delete_package "${pkg2_id}"
  nbi_delete_package "${pkg3_id}"
  nbi_wait_package_deleted "${pkg2_id}" 30
  nbi_wait_package_deleted "${pkg3_id}" 30
  pass "Helm pinning cleanup complete (deployment, pods, and packages removed)"
}

main() {
  verify_pinning_profile_requirements

  local ran_any=0
  if has_device compose; then
    run_pinning_for_compose
    ran_any=1
  fi
  if has_device helm; then
    run_pinning_for_helm
    ran_any=1
  fi

  if (( ran_any == 0 )); then
    die "No supported devices found in ${ENV_FILE}"
  fi
}

main "$@"
