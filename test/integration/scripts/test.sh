#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ -d "${IT_DIR}/.bin" ]]; then
  export PATH="${IT_DIR}/.bin:${PATH}"
fi

ENV_FILE="${ENV_FILE:-${IT_DIR}/run/env.json}"
SUITES_RAW="${1:-${SUITES:-all}}"

log() { printf '[it-test] %s\n' "$*"; }
die() { printf '[it-test] ERROR: %s\n' "$*" >&2; exit 1; }

collect_logs_on_failure() {
  if [[ "${SKIP_LOGS_ON_FAIL:-0}" == "1" ]]; then
    return 0
  fi
  if [[ -f "${SCRIPT_DIR}/logs.sh" ]]; then
    log "Test failure detected — collecting diagnostics via scripts/logs.sh..."
    bash "${SCRIPT_DIR}/logs.sh" || printf '[it-test] WARNING: logs.sh exited non-zero\n' >&2
  fi
}

if [[ ! -s "${ENV_FILE}" ]]; then
  collect_logs_on_failure
  die "Environment Descriptor not found or empty: ${ENV_FILE}. Run 'make -C test/integration it-up' first."
fi

if ! jq -e 'type == "object"' "${ENV_FILE}" >/dev/null 2>&1; then
  collect_logs_on_failure
  die "Environment Descriptor is not valid JSON: ${ENV_FILE}"
fi

# Normalize comma- or space-separated suite list and expand 'all'
SUITES_NORM="${SUITES_RAW//,/ }"
read -r -a RAW_SUITE_LIST <<< "${SUITES_NORM}"
SUITE_LIST=()
for token in "${RAW_SUITE_LIST[@]}"; do
  if [[ "${token}" == "all" ]]; then
    SUITE_LIST+=(basic pinning cache)
  else
    SUITE_LIST+=("${token}")
  fi
done

if [[ "${#SUITE_LIST[@]}" -eq 0 ]]; then
  die "No test suites specified (set SUITES=all|basic|pinning|cache)"
fi

PASSED_SUITES=()
FAILED_SUITES=()

for suite in "${SUITE_LIST[@]}"; do
  suite_script="${IT_DIR}/suites/${suite}.sh"
  if [[ ! -f "${suite_script}" ]]; then
    collect_logs_on_failure
    die "Unknown test suite '${suite}' (expected ${suite_script})"
  fi

  log "=== Running suite: ${suite} (env: ${ENV_FILE}) ==="
  if bash "${suite_script}" "${ENV_FILE}"; then
    log "=== Suite PASSED: ${suite} ==="
    PASSED_SUITES+=("${suite}")
  else
    log "=== Suite FAILED: ${suite} ==="
    FAILED_SUITES+=("${suite}")
  fi
done

log "Summary: ${#PASSED_SUITES[@]} passed (${PASSED_SUITES[*]:-none}), ${#FAILED_SUITES[@]} failed (${FAILED_SUITES[*]:-none})"

if [[ "${#FAILED_SUITES[@]}" -gt 0 ]]; then
  collect_logs_on_failure
  exit 1
fi
