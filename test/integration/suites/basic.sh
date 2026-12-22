#!/usr/bin/env bash
set -euo pipefail

SUITE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IT_DIR="$(cd "${SUITE_DIR}/.." && pwd)"
FIXTURES_DIR="${IT_DIR}/fixtures"
SUITE_NAME="basic"

# shellcheck source=./lib.sh
source "${SUITE_DIR}/lib.sh"

ENV_FILE="${1:-}"
[[ -n "${ENV_FILE}" ]] || die "Usage: $0 <path-to-env.json>"

load_env_descriptor "${ENV_FILE}"

verify_env_descriptor_schema() {
  jq -e '
    (.nbiUrl | type == "string" and startswith("https://127.0.0.1:")) and
    (.caCert | type == "string" and length > 0) and
    (.registry.url | type == "string" and startswith("127.0.0.1:")) and
    (.registry.alias | type == "string" and length > 0) and
    (.registry.caCert | type == "string" and length > 0) and
    (.profile.name | type == "string" and length > 0) and
    (.profile.isolatedCpus | type == "array" and length > 0) and
    (.profile.sharedCpus | type == "array" and length > 0) and
    (.profile.l3Ways | type == "number" and . > 0) and
    (.profile.waySizeKi | type == "number" and . > 0) and
    (.profile.maxClos | type == "number" and . > 0) and
    (.devices | type == "object" and (keys | length > 0))
  ' "${ENV_FILE}" >/dev/null || die "env.json failed schema validation"
  pass "Environment Descriptor schema valid (profile=${PROFILE_NAME})"
}

wait_compose_container_running() {
  local docker_host="$1"
  local label_filter="$2"
  local timeout_s="${3:-30}"

  local i out
  for i in $(seq 1 "${timeout_s}"); do
    out="$(DOCKER_HOST="${docker_host}" docker ps \
      --filter "label=${label_filter}" \
      --filter "status=running" \
      --format '{{.ID}} {{.Names}} {{.Status}}' 2>/dev/null || true)"
    if [[ -n "${out}" ]]; then
      printf '%s\n' "${out}"
      return 0
    fi
    sleep 1
  done
  return 1
}

wait_compose_container_removed() {
  local docker_host="$1"
  local label_filter="$2"
  local timeout_s="${3:-30}"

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

run_basic_for_compose() {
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
  pass "Compose inner Docker daemon reachable at ${docker_host}"

  local run_id="basic-$(date +%s)-$$"
  local fixture_dir="${FIXTURES_DIR}/compose/basic"
  local work_dir
  work_dir="$(mktemp -d)"

  local component_name="basic-worker"
  local component_repo_path="library/vl-basic-compose-worker"
  local component_rev="0.1.0"
  local component_oci_ref="oci://${REGISTRY_ALIAS}/${component_repo_path}"
  local pkg_repo_path="library/vl-basic-compose-app"
  local pkg_tag="${run_id}"
  local pkg_name="vl-basic-compose-pkg-${run_id}"
  local dep_name="vl-basic-compose-dep-${run_id}"

  log "Rendering and pushing Compose basic fixture (run_id=${run_id})..."
  render_template \
    "${fixture_dir}/code/compose/compose.yaml" \
    "${work_dir}/compose.yaml" \
    "REGISTRY_ALIAS=${REGISTRY_ALIAS}" \
    "RUN_ID=${run_id}"

  render_template \
    "${fixture_dir}/margo-package/margo.yaml" \
    "${work_dir}/margo.yaml" \
    "COMPONENT_REPO=${component_oci_ref}" \
    "COMPONENT_REVISION=${component_rev}"

  push_compose_archive "${work_dir}/compose.yaml" "${component_name}" "${component_repo_path}" "${component_rev}"
  push_margo_package "${work_dir}/margo.yaml" "${pkg_repo_path}" "${pkg_tag}"
  rm -rf "${work_dir}"
  pass "Pushed Compose component archive and Margo package to ${REGISTRY_URL}"

  log "Onboarding Compose Margo package '${pkg_name}' via NBI..."
  local pkg_id
  pkg_id="$(nbi_onboard_package "${pkg_name}" "${pkg_repo_path}" "${pkg_tag}")"
  nbi_wait_package_onboarded "${pkg_id}" 60
  pass "Package '${pkg_name}' (${pkg_id}) reached ONBOARDED"

  log "Deploying '${dep_name}' to Compose device '${dev_id}'..."
  local dep_payload dep_id
  dep_payload="$(jq -nc \
    --arg name "${dep_name}" \
    --arg pkgId "${pkg_id}" \
    --arg devId "${dev_id}" \
    --arg compName "${component_name}" \
    --arg compRepo "${component_oci_ref}" \
    --arg compRev "${component_rev}" \
    '{
      metadata: { name: $name },
      spec: {
        appPackageRef: { id: $pkgId },
        deviceRef: { id: $devId },
        deploymentProfile: {
          type: "compose",
          components: [
            {
              name: $compName,
              properties: {
                repository: $compRepo,
                revision: $compRev,
                wait: false
              }
            }
          ],
          deviceConstraints: {
            capacityRequirements: {
              cpu: [
                {
                  cores: 1,
                  class: "performance",
                  type: "shared",
                  architectures: ["amd64"]
                }
              ],
              memory: { size: "64Mi" },
              storage: "64Mi"
            }
          }
        }
      }
    }')"

  dep_id="$(nbi_create_deployment "${dep_payload}")"
  nbi_wait_deployment_state "${dep_id}" "INSTALLED" 90
  pass "Deployment '${dep_name}' (${dep_id}) reached INSTALLED"

  local running_info
  running_info="$(wait_compose_container_running "${docker_host}" "margo.it/run=${run_id}" 30)" \
    || die "Workload container for run '${run_id}' is not running on ${docker_host}"
  pass "Workload container running on Compose inner daemon: ${running_info}"

  log "Deleting deployment '${dep_name}' (${dep_id})..."
  nbi_delete_deployment "${dep_id}"
  nbi_wait_deployment_deleted "${dep_id}" 90
  pass "Deployment '${dep_name}' (${dep_id}) deleted via NBI"

  wait_compose_container_removed "${docker_host}" "margo.it/run=${run_id}" 30 \
    || die "Workload container for run '${run_id}' still present on ${docker_host} after deletion"
  wait_compose_container_removed "${docker_host}" "margo.it/suite=basic" 10 \
    || die "Leftover basic-suite containers remain on ${docker_host} after deletion"
  pass "Workload container removed from Compose inner daemon"

  log "Deleting package '${pkg_name}' (${pkg_id})..."
  nbi_delete_package "${pkg_id}"
  nbi_wait_package_deleted "${pkg_id}" 30
  pass "Package '${pkg_name}' (${pkg_id}) deleted via NBI"
}

wait_helm_pod_running() {
  local kubeconfig="$1"
  local label_selector="$2"
  local timeout_s="${3:-60}"

  local i out
  for i in $(seq 1 "${timeout_s}"); do
    out="$(kubectl_run "${kubeconfig}" get pods -A -l "${label_selector}" \
      -o json 2>/dev/null \
      | jq -r '.items[]? | select(.status.phase == "Running" and ([.status.containerStatuses[]? | select(.ready == true)] | length > 0)) | "\(.metadata.namespace)/\(.metadata.name) \(.status.phase)"' \
      || true)"
    if [[ -n "${out}" ]]; then
      printf '%s\n' "${out}"
      return 0
    fi
    sleep 1
  done
  return 1
}

wait_helm_pod_removed() {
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

run_basic_for_helm() {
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

  kubectl_run "${kubeconfig}" get nodes >/dev/null 2>&1 \
    || die "Cannot reach Helm Kubernetes cluster using kubeconfig ${kubeconfig}"
  kubectl_run "${kubeconfig}" -n "${policy_ns}" get "balloonspolicies.config.nri/${policy_name}" >/dev/null 2>&1 \
    || die "BalloonsPolicy ${policy_ns}/${policy_name} not found in cluster"
  pass "Helm Kubernetes cluster and BalloonsPolicy ${policy_ns}/${policy_name} reachable (enforceCpuset=${enforce_cpuset})"

  local run_id="basic-$(date +%s)-$$"
  local fixture_dir="${FIXTURES_DIR}/helm/basic"
  local work_dir
  work_dir="$(mktemp -d)"

  local component_name="basic-worker"
  local chart_name="vl-basic-helm-worker"
  local component_repo_org="library"
  local component_repo_path="${component_repo_org}/${chart_name}"
  local component_rev="0.1.0-${run_id}"
  local component_oci_ref="oci://${REGISTRY_ALIAS}/${component_repo_path}"
  local pkg_repo_path="library/vl-basic-helm-app"
  local pkg_tag="${run_id}"
  local pkg_name="vl-basic-helm-pkg-${run_id}"
  local dep_name="vl-basic-helm-dep-${run_id}"

  log "Rendering and pushing Helm basic fixture (run_id=${run_id})..."
  cp -R "${fixture_dir}/code/helm" "${work_dir}/helm"
  render_template \
    "${fixture_dir}/code/helm/values.yaml" \
    "${work_dir}/helm/values.yaml" \
    "REGISTRY_ALIAS=${REGISTRY_ALIAS}" \
    "RUN_ID=${run_id}"

  render_template \
    "${fixture_dir}/margo-package/margo.yaml" \
    "${work_dir}/margo.yaml" \
    "COMPONENT_REPO=${component_oci_ref}" \
    "COMPONENT_REVISION=${component_rev}"

  push_helm_chart "${work_dir}/helm" "${component_repo_org}" "${component_rev}"
  push_margo_package "${work_dir}/margo.yaml" "${pkg_repo_path}" "${pkg_tag}"
  rm -rf "${work_dir}"
  pass "Pushed Helm chart (${component_rev}) and Margo package to ${REGISTRY_URL}"

  log "Onboarding Helm Margo package '${pkg_name}' via NBI..."
  local pkg_id
  pkg_id="$(nbi_onboard_package "${pkg_name}" "${pkg_repo_path}" "${pkg_tag}")"
  nbi_wait_package_onboarded "${pkg_id}" 60
  pass "Package '${pkg_name}' (${pkg_id}) reached ONBOARDED"

  log "Deploying '${dep_name}' to Helm device '${dev_id}'..."
  local dep_payload dep_id
  dep_payload="$(jq -nc \
    --arg name "${dep_name}" \
    --arg pkgId "${pkg_id}" \
    --arg devId "${dev_id}" \
    --arg compName "${component_name}" \
    --arg compRepo "${component_oci_ref}" \
    --arg compRev "${component_rev}" \
    '{
      metadata: { name: $name },
      spec: {
        appPackageRef: { id: $pkgId },
        deviceRef: { id: $devId },
        deploymentProfile: {
          type: "helm",
          components: [
            {
              name: $compName,
              properties: {
                repository: $compRepo,
                revision: $compRev,
                wait: false
              }
            }
          ],
          deviceConstraints: {
            capacityRequirements: {
              cpu: [
                {
                  cores: 1,
                  class: "performance",
                  type: "shared",
                  architectures: ["amd64"]
                }
              ],
              memory: { size: "64Mi" },
              storage: "64Mi"
            }
          }
        }
      }
    }')"

  dep_id="$(nbi_create_deployment "${dep_payload}")"
  nbi_wait_deployment_state "${dep_id}" "INSTALLED" 90
  pass "Deployment '${dep_name}' (${dep_id}) reached INSTALLED"

  local running_info
  running_info="$(wait_helm_pod_running "${kubeconfig}" "margo.it/run=${run_id}" 60)" \
    || die "Workload pod for run '${run_id}' is not Running/Ready in Kubernetes cluster"
  pass "Workload pod Running in Helm Kubernetes cluster: ${running_info}"

  log "Deleting deployment '${dep_name}' (${dep_id})..."
  nbi_delete_deployment "${dep_id}"
  nbi_wait_deployment_deleted "${dep_id}" 90
  pass "Deployment '${dep_name}' (${dep_id}) deleted via NBI"

  wait_helm_pod_removed "${kubeconfig}" "margo.it/run=${run_id}" 60 \
    || die "Workload pod for run '${run_id}' still present in Kubernetes cluster after deletion"
  wait_helm_pod_removed "${kubeconfig}" "margo.it/suite=basic" 15 \
    || die "Leftover basic-suite pods remain in Kubernetes cluster after deletion"
  pass "Workload pod removed from Helm Kubernetes cluster"

  log "Deleting package '${pkg_name}' (${pkg_id})..."
  nbi_delete_package "${pkg_id}"
  nbi_wait_package_deleted "${pkg_id}" 30
  pass "Package '${pkg_name}' (${pkg_id}) deleted via NBI"
}

main() {
  verify_env_descriptor_schema

  local ran_any=0
  if has_device compose; then
    run_basic_for_compose
    ran_any=1
  fi
  if has_device helm; then
    if declare -F run_basic_for_helm >/dev/null 2>&1; then
      run_basic_for_helm
      ran_any=1
    else
      die "Helm device present in env.json but run_basic_for_helm is not implemented yet"
    fi
  fi

  if (( ran_any == 0 )); then
    die "No supported devices found in ${ENV_FILE}"
  fi
}

main "$@"
