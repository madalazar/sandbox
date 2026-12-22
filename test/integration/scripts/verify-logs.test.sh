#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ARTIFACTS_DIR="${IT_DIR}/run/artifacts"

PASS_COUNT=0
FAIL_COUNT=0

pass() { PASS_COUNT=$((PASS_COUNT + 1)); printf 'PASS: %s\n' "$1"; }
fail() { FAIL_COUNT=$((FAIL_COUNT + 1)); printf 'FAIL: %s\n' "$1" >&2; }

check_nonempty() {
  local desc="$1" path="$2"
  if [[ -s "$path" ]]; then
    pass "$desc"
  else
    fail "$desc (missing or empty: $path)"
  fi
}

check_exists() {
  local desc="$1" path="$2"
  if [[ -e "$path" ]]; then
    pass "$desc"
  else
    fail "$desc (missing: $path)"
  fi
}

# Clean prior artifacts and invoke make it-logs
rm -rf "${ARTIFACTS_DIR}"
if make -C "${IT_DIR}" it-logs; then
  pass "make it-logs succeeded"
else
  fail "make it-logs failed"
fi

# Required diagnostics
check_nonempty "Outer Docker container status collected" "${ARTIFACTS_DIR}/outer-ps.txt"
if grep -q 'k3d-' "${ARTIFACTS_DIR}/outer-ps.txt" 2>/dev/null; then
  pass "Outer Docker status includes k3d cluster containers"
else
  fail "Outer Docker status missing k3d-* containers (${ARTIFACTS_DIR}/outer-ps.txt)"
fi
check_nonempty "MIS logs collected" "${ARTIFACTS_DIR}/mis.log"
check_nonempty "Symphony WFM logs collected" "${ARTIFACTS_DIR}/symphony-api.log"
check_nonempty "Compose agent logs collected" "${ARTIFACTS_DIR}/compose-agent.log"
check_nonempty "Inner container status collected" "${ARTIFACTS_DIR}/compose-inner-ps.txt"
check_nonempty "Fake pqos state collected" "${ARTIFACTS_DIR}/fake-pqos-state.json"
check_exists "Compose agent DB diagnostics directory collected" "${ARTIFACTS_DIR}/compose-agent-db"
check_nonempty "Compose agent DB file listing collected" "${ARTIFACTS_DIR}/compose-agent-db-files.txt"
check_exists "Helm agent DB diagnostics directory collected" "${ARTIFACTS_DIR}/helm-agent-db"
check_nonempty "Helm agent DB file listing collected" "${ARTIFACTS_DIR}/helm-agent-db-files.txt"
check_nonempty "Environment Descriptor collected" "${ARTIFACTS_DIR}/env.json"
check_nonempty "Kubernetes pods status collected" "${ARTIFACTS_DIR}/helm-pods.txt"
check_nonempty "Helm agent logs collected" "${ARTIFACTS_DIR}/helm-agent.log"
check_nonempty "NRI balloons plugin logs collected" "${ARTIFACTS_DIR}/nri-balloons.log"
check_nonempty "BalloonsPolicy CR YAML collected" "${ARTIFACTS_DIR}/balloons-policy.yaml"
check_nonempty "BalloonsPolicy CR JSON collected" "${ARTIFACTS_DIR}/balloons-policy.json"
check_nonempty "Kubernetes events collected" "${ARTIFACTS_DIR}/helm-events.txt"

# Security check: ZERO private key files or PEM private key headers under run/artifacts
key_files="$(find "${ARTIFACTS_DIR}" -type f \( -name '*.key' -o -name '*-key.pem' -o -name '*_key.pem' -o -name 'ca.key' -o -name '*private*.pem' \) 2>/dev/null || true)"
if [[ -z "${key_files}" ]]; then
  pass "Zero private key filenames under run/artifacts/"
else
  fail "Private key files leaked into run/artifacts/: ${key_files}"
fi

if grep -rnE 'BEGIN ([A-Z0-9 ]+ )?PRIVATE KEY' "${ARTIFACTS_DIR}" >/dev/null 2>&1; then
  fail "PEM PRIVATE KEY material leaked into run/artifacts/"
else
  pass "Zero PEM PRIVATE KEY blocks under run/artifacts/"
fi

printf '\nSummary: %d passed, %d failed\n' "${PASS_COUNT}" "${FAIL_COUNT}"
(( FAIL_COUNT == 0 ))
