#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
VERSIONS_FILE="${IT_DIR}/versions.env"
GITIGNORE_FILE="${IT_DIR}/.gitignore"

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf 'FAIL: %s\n' "$1" >&2
}

if [[ -f "$VERSIONS_FILE" ]]; then
  pass "versions.env exists"
else
  fail "versions.env missing at ${VERSIONS_FILE}"
  exit 1
fi

# shellcheck source=../versions.env
source "$VERSIONS_FILE"

REQUIRED_VARS=(
  K3S_IMAGE
  K3D_VERSION
  KUBECTL_VERSION
  NRI_BALLOONS_CHART
  NRI_BALLOONS_CHART_VERSION
  DIND_IMAGE
  ZOT_IMAGE
  REDIS_IMAGE
  ALPINE_IMAGE
  BUSYBOX_IMAGE
  GOLANG_IMAGE
  SYMPHONY_IMAGE
  AGENT_IMAGE
  MIS_IMAGE
  COMPOSE_NODE_IMAGE
  IT_K3D_API_PORT
)

for var in "${REQUIRED_VARS[@]}"; do
  val="${!var:-}"
  if [[ -n "$val" ]]; then
    pass "${var} is set (${val})"
  else
    fail "${var} is empty or unset in versions.env"
  fi
done

EXTERNAL_IMAGES=(
  K3S_IMAGE
  DIND_IMAGE
  ZOT_IMAGE
  REDIS_IMAGE
  ALPINE_IMAGE
  BUSYBOX_IMAGE
  GOLANG_IMAGE
)

for var in "${EXTERNAL_IMAGES[@]}"; do
  val="${!var:-}"
  if [[ "$val" == *:* && "$val" != *:latest ]]; then
    pass "${var} uses an explicit non-latest tag"
  else
    fail "${var} must be pinned to a non-latest tag (got '${val}')"
  fi
done

if [[ -f "$GITIGNORE_FILE" ]] && grep -Eq '^/?run/?$' "$GITIGNORE_FILE"; then
  pass "test/integration/.gitignore ignores run/"
else
  fail "test/integration/.gitignore must ignore run/"
fi

if [[ -f "$GITIGNORE_FILE" ]] && grep -Eq '^/?\.bin/?$' "$GITIGNORE_FILE"; then
  pass "test/integration/.gitignore ignores .bin/"
else
  fail "test/integration/.gitignore must ignore .bin/"
fi

printf '\nSummary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
(( FAIL_COUNT == 0 ))
