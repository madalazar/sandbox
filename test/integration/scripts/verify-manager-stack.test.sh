#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=../versions.env
source "${IT_DIR}/versions.env"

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

check_file() {
  local desc="$1"
  local path="$2"
  if [[ -s "$path" ]]; then
    pass "$desc"
  else
    fail "$desc (missing or empty: $path)"
  fi
}

RUN_DIR="${IT_DIR}/run"
HTTPS_CA="${RUN_DIR}/pki/mis/certs/https-ca.crt"
MINTER_CA="${RUN_DIR}/pki/mis/certs/ca.crt"
ZOT_CA="${RUN_DIR}/pki/zot/ca.crt"

# 1. PKI & SVID artifacts under untracked run/
check_file "MIS HTTPS Root CA exists" "$HTTPS_CA"
check_file "MIS SVID Minter CA exists" "$MINTER_CA"
check_file "MIS HTTPS server cert exists" "${RUN_DIR}/pki/mis/certs/https-server.crt"
check_file "MIS configuration.json exists" "${RUN_DIR}/pki/mis/configuration.json"
check_file "zot TLS cert exists" "${RUN_DIR}/pki/zot/zot.crt"
check_file "zot TLS key exists" "${RUN_DIR}/pki/zot/zot.key"
check_file "Symphony NBI server cert exists" "${RUN_DIR}/pki/symphony/certificates/server-cert.pem"
check_file "WFM X.509 SVID cert exists" "${RUN_DIR}/pki/symphony/certificates/payload-cert.pem"
check_file "WFM X.509 SVID key exists" "${RUN_DIR}/pki/symphony/certificates/payload-key.pem"
check_file "Compose agent X.509 SVID exists" "${RUN_DIR}/pki/agents/compose/payload-cert.pem"
check_file "Helm agent X.509 SVID exists" "${RUN_DIR}/pki/agents/helm/payload-cert.pem"
check_file "WFM authorized-clients.json exists" "${RUN_DIR}/pki/symphony/mis/authorized-clients.json"
check_file "Compose agent authorized.json exists" "${RUN_DIR}/pki/agents/compose/authorized.json"
check_file "Helm agent authorized.json exists" "${RUN_DIR}/pki/agents/helm/authorized.json"

# 2. Verify certificate chains, SANs, and SPIFFE URI SANs
if openssl verify -CAfile "$HTTPS_CA" "${RUN_DIR}/pki/zot/zot.crt" >/dev/null 2>&1; then
  pass "zot TLS cert verifies against HTTPS CA"
else
  fail "zot TLS cert failed chain verification"
fi

zot_san="$(openssl x509 -in "${RUN_DIR}/pki/zot/zot.crt" -noout -ext subjectAltName 2>/dev/null || true)"
if grep -q 'DNS:harbor.machine' <<<"$zot_san" && grep -q 'DNS:localhost' <<<"$zot_san" && grep -q 'IP Address:127.0.0.1' <<<"$zot_san"; then
  pass "zot TLS cert has SANs DNS:harbor.machine, DNS:localhost, IP:127.0.0.1"
else
  fail "zot TLS cert missing required SANs (got: $zot_san)"
fi

if openssl verify -CAfile "$MINTER_CA" "${RUN_DIR}/pki/symphony/certificates/payload-cert.pem" >/dev/null 2>&1; then
  pass "WFM SVID verifies against SVID Minter CA"
else
  fail "WFM SVID failed chain verification"
fi

wfm_san="$(openssl x509 -in "${RUN_DIR}/pki/symphony/certificates/payload-cert.pem" -noout -ext subjectAltName 2>/dev/null || true)"
if grep -q "URI:spiffe://${IT_TRUST_DOMAIN}/margo/wfm/wfm" <<<"$wfm_san" && grep -q 'DNS:symphony.machine' <<<"$wfm_san"; then
  pass "WFM SVID carries SPIFFE ID and DNS:symphony.machine SAN"
else
  fail "WFM SVID missing expected SPIFFE ID or DNS SAN (got: $wfm_san)"
fi

compose_san="$(openssl x509 -in "${RUN_DIR}/pki/agents/compose/payload-cert.pem" -noout -ext subjectAltName 2>/dev/null || true)"
if grep -q "URI:spiffe://${IT_TRUST_DOMAIN}/margo/wfm/wfm/client/wfm-docker-client" <<<"$compose_san"; then
  pass "Compose agent SVID carries expected SPIFFE ID"
else
  fail "Compose agent SVID missing expected SPIFFE ID (got: $compose_san)"
fi

helm_san="$(openssl x509 -in "${RUN_DIR}/pki/agents/helm/payload-cert.pem" -noout -ext subjectAltName 2>/dev/null || true)"
if grep -q "URI:spiffe://${IT_TRUST_DOMAIN}/margo/wfm/wfm/client/wfm-helm-client" <<<"$helm_san"; then
  pass "Helm agent SVID carries expected SPIFFE ID"
else
  fail "Helm agent SVID missing expected SPIFFE ID (got: $helm_san)"
fi

# 3. Verify SPIFFE allowlists
if jq -e --arg c "spiffe://${IT_TRUST_DOMAIN}/margo/wfm/wfm/client/wfm-docker-client" \
         --arg h "spiffe://${IT_TRUST_DOMAIN}/margo/wfm/wfm/client/wfm-helm-client" \
         'type == "array" and index($c) != null and index($h) != null' \
         "${RUN_DIR}/pki/symphony/mis/authorized-clients.json" >/dev/null 2>&1; then
  pass "WFM authorized-clients.json lists both compose and helm agent SPIFFE IDs"
else
  fail "WFM authorized-clients.json missing expected SPIFFE IDs"
fi

if jq -e --arg w "spiffe://${IT_TRUST_DOMAIN}/margo/wfm/wfm" \
         'type == "array" and index($w) != null' \
         "${RUN_DIR}/pki/agents/compose/authorized.json" >/dev/null 2>&1; then
  pass "Device authorized.json lists WFM SPIFFE ID"
else
  fail "Device authorized.json missing WFM SPIFFE ID"
fi

# 4. Verify Docker network & running services with aliases
for svc in redis mis zot symphony-api; do
  cname="${IT_PROJECT_NAME}-${svc}"
  state="$(docker inspect -f '{{.State.Running}}' "$cname" 2>/dev/null || echo false)"
  if [[ "$state" == "true" ]]; then
    pass "container ${cname} is running"
  else
    fail "container ${cname} is not running (state=${state})"
  fi
done

for pair in "mis:mis.margo.org" "symphony-api:symphony.machine" "zot:harbor.machine"; do
  svc="${pair%%:*}"
  alias_name="${pair#*:}"
  aliases="$(docker inspect -f "{{json (index .NetworkSettings.Networks \"${IT_NETWORK_NAME}\").Aliases}}" "${IT_PROJECT_NAME}-${svc}" 2>/dev/null || echo '[]')"
  if jq -e --arg a "$alias_name" 'index($a) != null' <<<"$aliases" >/dev/null 2>&1; then
    pass "${IT_PROJECT_NAME}-${svc} has network alias ${alias_name} on ${IT_NETWORK_NAME}"
  else
    fail "${IT_PROJECT_NAME}-${svc} missing network alias ${alias_name} (got: ${aliases})"
  fi
done

# 5. Live readiness probes
mis_bundle="$(curl --noproxy '*' --cacert "$HTTPS_CA" \
  --resolve "mis.margo.org:${IT_MIS_PORT}:127.0.0.1" \
  -fsS -H "Accept: application/json" \
  "https://mis.margo.org:${IT_MIS_PORT}/.well-known/spiffe/bundle.json" 2>/dev/null || true)"
if [[ -n "$mis_bundle" ]] && jq -e '(.keys | type == "array") and (.keys | length > 0)' <<<"$mis_bundle" >/dev/null 2>&1; then
  pass "MIS trust bundle endpoint returns valid SPIFFE JWKS"
else
  fail "MIS trust bundle endpoint check failed"
fi

nbi_health_code="$(curl --noproxy '*' --cacert "$HTTPS_CA" -s -o /dev/null -w '%{http_code}' \
  "https://127.0.0.1:${IT_NBI_PORT}/health" 2>/dev/null || true)"
if [[ "$nbi_health_code" =~ ^[1-5][0-9]{2}$ ]]; then
  pass "Symphony NBI /health responded over TLS (HTTP ${nbi_health_code})"
else
  fail "Symphony NBI /health failed TLS probe (code=${nbi_health_code})"
fi

if curl --noproxy '*' --cacert "$HTTPS_CA" -fsS \
  "https://127.0.0.1:${IT_NBI_PORT}/v1alpha2/margo/nbi/v1/devices" 2>/dev/null | jq -e 'has("items")' >/dev/null 2>&1; then
  pass "Symphony NBI GET /v1alpha2/margo/nbi/v1/devices returned valid JSON"
else
  fail "Symphony NBI GET /v1alpha2/margo/nbi/v1/devices failed"
fi

if timeout 2 bash -c "cat < /dev/null > /dev/tcp/127.0.0.1/${IT_SBI_PORT}" 2>/dev/null; then
  pass "Symphony SBI TCP port ${IT_SBI_PORT} is listening"
else
  fail "Symphony SBI TCP port ${IT_SBI_PORT} is not reachable"
fi

if curl --noproxy '*' --cacert "$ZOT_CA" -fsS "https://127.0.0.1:${IT_ZOT_PORT}/v2/" >/dev/null 2>&1; then
  pass "zot /v2/ TLS endpoint is healthy without auth"
else
  fail "zot /v2/ TLS probe failed"
fi

# 6. Pre-seeded busybox in zot
catalog="$(curl --noproxy '*' --cacert "$ZOT_CA" -fsS "https://127.0.0.1:${IT_ZOT_PORT}/v2/_catalog" 2>/dev/null || true)"
if [[ -n "$catalog" ]] && jq -e '.repositories | index("library/busybox") != null' <<<"$catalog" >/dev/null 2>&1; then
  pass "zot /v2/_catalog contains library/busybox"
else
  fail "zot /v2/_catalog missing library/busybox (got: ${catalog})"
fi

if NO_PROXY="127.0.0.1,localhost,harbor.machine" no_proxy="127.0.0.1,localhost,harbor.machine" \
  oras manifest fetch --ca-file "$ZOT_CA" "127.0.0.1:${IT_ZOT_PORT}/library/busybox:${BUSYBOX_TAG}" >/dev/null 2>&1; then
  pass "oras manifest fetch succeeded for library/busybox:${BUSYBOX_TAG}"
else
  fail "oras manifest fetch failed for library/busybox:${BUSYBOX_TAG}"
fi

printf '\nSummary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
(( FAIL_COUNT == 0 ))
