#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SANDBOX_DIR="$(cd "${IT_DIR}/../.." && pwd)"

# shellcheck source=../versions.env
source "${IT_DIR}/versions.env"

RUN_DIR="${IT_DIR}/run"
PKI_DIR="${RUN_DIR}/pki"
MIS_DIR="${PKI_DIR}/mis"
MIS_CERTS_DIR="${MIS_DIR}/certs"
ZOT_PKI_DIR="${PKI_DIR}/zot"
SYMPHONY_CERT_DIR="${PKI_DIR}/symphony/certificates"
SYMPHONY_MIS_DIR="${PKI_DIR}/symphony/mis"
COMPOSE_AGENT_DIR="${PKI_DIR}/agents/compose"
HELM_AGENT_DIR="${PKI_DIR}/agents/helm"

MIS_CONTAINER="${IT_PROJECT_NAME}-mis"
WFM_SPIFFE_ID="spiffe://${IT_TRUST_DOMAIN}/margo/wfm/wfm"
COMPOSE_CLIENT_SPIFFE_ID="${WFM_SPIFFE_ID}/client/wfm-docker-client"
HELM_CLIENT_SPIFFE_ID="${WFM_SPIFFE_ID}/client/wfm-helm-client"

log() { printf '[bootstrap-pki] %s\n' "$*"; }
die() { printf '[bootstrap-pki] ERROR: %s\n' "$*" >&2; exit 1; }

require_tools() {
  local tool
  for tool in openssl jq docker curl; do
    command -v "$tool" >/dev/null 2>&1 || die "Required tool not found on PATH: ${tool}"
  done
}

sign_tls_cert() {
  local cert_path="$1"
  local key_path="$2"
  local cn="$3"
  local san="$4"

  local tmp_dir
  tmp_dir="$(mktemp -d)"
  local csr="${tmp_dir}/server.csr"
  local ext="${tmp_dir}/ext.cnf"

  cat > "$ext" <<EOF
[v3_req]
basicConstraints = CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = ${san}
EOF

  openssl genrsa -out "$key_path" 2048 >/dev/null 2>&1
  openssl req -new -key "$key_path" -out "$csr" -subj "/CN=${cn}/O=Margo Virtual Lane" >/dev/null 2>&1
  openssl x509 -req \
    -in "$csr" \
    -CA "${MIS_CERTS_DIR}/https-ca.crt" \
    -CAkey "${MIS_CERTS_DIR}/https-ca.key" \
    -CAcreateserial \
    -CAserial "${tmp_dir}/ca.srl" \
    -out "$cert_path" \
    -days 365 \
    -extfile "$ext" \
    -extensions v3_req >/dev/null 2>&1

  openssl verify -CAfile "${MIS_CERTS_DIR}/https-ca.crt" "$cert_path" >/dev/null \
    || die "Certificate verification failed for ${cert_path}"

  # Ephemeral throwaway test PKI mounted into containers
  chmod 644 "$cert_path" "$key_path"
  rm -rf "$tmp_dir"
}

prepare_pki() {
  require_tools

  local pki_gen="${SANDBOX_DIR}/scripts/lib/mis/pki_gen.sh"
  local confbuilder="${SANDBOX_DIR}/scripts/lib/mis/confbuilder.sh"
  [[ -f "$pki_gen" ]] || die "pki_gen.sh not found at ${pki_gen}"
  [[ -f "$confbuilder" ]] || die "confbuilder.sh not found at ${confbuilder}"

  log "Preparing fresh PKI directory under ${PKI_DIR}..."
  rm -rf "$PKI_DIR"
  mkdir -p "$MIS_DIR" "$ZOT_PKI_DIR" "$SYMPHONY_CERT_DIR" "$SYMPHONY_MIS_DIR" "$COMPOSE_AGENT_DIR" "$HELM_AGENT_DIR"

  log "Generating MIS Root CAs and HTTPS server certificate via pki_gen.sh --automated..."
  (
    cd "$MIS_DIR"
    bash "$pki_gen" --automated --dns "mis.margo.org" --minter-cn "${IT_TRUST_DOMAIN}" >/dev/null
  )

  log "Generating MIS configuration.json via confbuilder.sh --automated..."
  (
    cd "$MIS_DIR"
    bash "$confbuilder" --automated >/dev/null
  )

  # Patch confbuilder.sh defaults for container paths (/certs/...) and port :9443
  jq \
    --arg td "${IT_TRUST_DOMAIN}" \
    '.trustDomain = $td
     | .https.addr = ":9443"
     | .ca.cert = "/certs/ca.crt"
     | .ca.key = "/certs/ca.key"
     | .https.ca = "/certs/https-ca.crt"
     | .https.cert = "/certs/https-server.crt"
     | .https.key = "/certs/https-server.key"' \
    "${MIS_DIR}/configuration.json" > "${MIS_DIR}/configuration.json.tmp"
  mv "${MIS_DIR}/configuration.json.tmp" "${MIS_DIR}/configuration.json"
  chmod 644 "${MIS_DIR}/configuration.json"

  log "Generating zot TLS certificate (SAN: DNS:harbor.machine,DNS:localhost,IP:127.0.0.1)..."
  sign_tls_cert \
    "${ZOT_PKI_DIR}/zot.crt" \
    "${ZOT_PKI_DIR}/zot.key" \
    "harbor.machine" \
    "DNS:harbor.machine,DNS:localhost,IP:127.0.0.1"
  cp "${MIS_CERTS_DIR}/https-ca.crt" "${ZOT_PKI_DIR}/ca.crt"
  chmod 644 "${ZOT_PKI_DIR}/ca.crt"

  log "Generating Symphony NBI TLS certificate (SAN: DNS:symphony.machine,DNS:localhost,IP:127.0.0.1)..."
  sign_tls_cert \
    "${SYMPHONY_CERT_DIR}/server-cert.pem" \
    "${SYMPHONY_CERT_DIR}/server-key.pem" \
    "symphony.machine" \
    "DNS:symphony.machine,DNS:localhost,IP:127.0.0.1"

  log "Writing SPIFFE allowlists and distributing MIS HTTPS CA..."
  cp "${MIS_CERTS_DIR}/https-ca.crt" "${SYMPHONY_MIS_DIR}/https-ca.crt"
  cp "${MIS_CERTS_DIR}/https-ca.crt" "${COMPOSE_AGENT_DIR}/https-ca.crt"
  cp "${MIS_CERTS_DIR}/https-ca.crt" "${HELM_AGENT_DIR}/https-ca.crt"
  chmod 644 "${SYMPHONY_MIS_DIR}/https-ca.crt" "${COMPOSE_AGENT_DIR}/https-ca.crt" "${HELM_AGENT_DIR}/https-ca.crt"

  jq -n \
    --arg c "${COMPOSE_CLIENT_SPIFFE_ID}" \
    --arg h "${HELM_CLIENT_SPIFFE_ID}" \
    '[$c, $h]' > "${SYMPHONY_MIS_DIR}/authorized-clients.json"

  jq -n --arg w "${WFM_SPIFFE_ID}" '[$w]' > "${COMPOSE_AGENT_DIR}/authorized.json"
  jq -n --arg w "${WFM_SPIFFE_ID}" '[$w]' > "${HELM_AGENT_DIR}/authorized.json"

  chmod 644 \
    "${SYMPHONY_MIS_DIR}/authorized-clients.json" \
    "${COMPOSE_AGENT_DIR}/authorized.json" \
    "${HELM_AGENT_DIR}/authorized.json"

  log "Phase 1 PKI preparation complete."
}

wait_for_mis() {
  log "Waiting for MIS HTTPS trust bundle endpoint and /tmp/mint.sock..."
  local i bundle
  for i in $(seq 1 40); do
    bundle="$(curl --noproxy '*' \
      --cacert "${MIS_CERTS_DIR}/https-ca.crt" \
      --resolve "mis.margo.org:${IT_MIS_PORT}:127.0.0.1" \
      -fsS -H "Accept: application/json" \
      "https://mis.margo.org:${IT_MIS_PORT}/.well-known/spiffe/bundle.json" 2>/dev/null || true)"
    if [[ -n "$bundle" ]] \
      && jq -e '(.keys | type == "array") and (.keys | length > 0)' <<<"$bundle" >/dev/null 2>&1 \
      && docker exec "${MIS_CONTAINER}" test -S /tmp/mint.sock 2>/dev/null; then
      log "MIS is ready (trust bundle serving and /tmp/mint.sock active)."
      return 0
    fi
    sleep 1
  done

  docker logs "${MIS_CONTAINER}" >&2 || true
  die "MIS failed readiness probe after 40s"
}

mint_one_svid() {
  local label="$1"
  local spiffe_id="$2"
  local dest_dir="$3"
  local dns_san="${4:-}"

  local remote_dir="/tmp/svid-${label}"
  mkdir -p "$dest_dir"

  local -a cmd=(./mis-cli mint x509 --spiffeID "$spiffe_id" --ttl 86400 --outputDir "$remote_dir")
  if [[ -n "$dns_san" ]]; then
    cmd+=(--dns "$dns_san")
  fi

  docker exec "${MIS_CONTAINER}" sh -c "rm -rf '${remote_dir}' && mkdir -p '${remote_dir}'"
  docker exec "${MIS_CONTAINER}" "${cmd[@]}" >/dev/null
  docker cp "${MIS_CONTAINER}:${remote_dir}/payload-cert.pem" "${dest_dir}/payload-cert.pem"
  docker cp "${MIS_CONTAINER}:${remote_dir}/payload-key.pem" "${dest_dir}/payload-key.pem"
  docker exec "${MIS_CONTAINER}" rm -rf "${remote_dir}"

  chmod 644 "${dest_dir}/payload-cert.pem" "${dest_dir}/payload-key.pem"

  openssl verify -CAfile "${MIS_CERTS_DIR}/ca.crt" "${dest_dir}/payload-cert.pem" >/dev/null \
    || die "Minted SVID verification failed for ${label} (${spiffe_id})"
  log "Minted SVID [${label}]: ${spiffe_id}"
}

mint_svids() {
  require_tools
  wait_for_mis

  mint_one_svid "wfm" "${WFM_SPIFFE_ID}" "${SYMPHONY_CERT_DIR}" "symphony.machine"
  mint_one_svid "compose" "${COMPOSE_CLIENT_SPIFFE_ID}" "${COMPOSE_AGENT_DIR}"
  mint_one_svid "helm" "${HELM_CLIENT_SPIFFE_ID}" "${HELM_AGENT_DIR}"

  log "All X.509 SVIDs minted successfully."
}

case "${1:-all}" in
  prepare)
    prepare_pki
    ;;
  mint)
    mint_svids
    ;;
  all)
    prepare_pki
    log "Starting MIS container (${MIS_CONTAINER})..."
    docker compose \
      --env-file "${IT_DIR}/versions.env" \
      -p "${IT_PROJECT_NAME}" \
      -f "${IT_DIR}/docker-compose.manager.yaml" \
      up -d mis
    mint_svids
    ;;
  *)
    die "Usage: $0 [prepare|mint|all]"
    ;;
esac
