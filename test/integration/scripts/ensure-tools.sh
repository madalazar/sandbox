#!/usr/bin/env bash
# Ensures pinned k3d and kubectl binaries exist in test/integration/.bin/
# (and helm if not already installed on PATH). Can be executed directly or sourced.
set -euo pipefail

_ENSURE_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_ENSURE_IT_DIR="$(cd "${_ENSURE_SCRIPT_DIR}/.." && pwd)"
_ENSURE_BIN_DIR="${_ENSURE_IT_DIR}/.bin"

# shellcheck source=../versions.env
source "${_ENSURE_IT_DIR}/versions.env"

_ensure_log() { printf '[ensure-tools] %s\n' "$*"; }
_ensure_die() { printf '[ensure-tools] ERROR: %s\n' "$*" >&2; exit 1; }

_detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64) printf 'amd64\n' ;;
    aarch64|arm64) printf 'arm64\n' ;;
    *) _ensure_die "Unsupported host architecture: $(uname -m)" ;;
  esac
}

ensure_k3d() {
  local arch target existing url tmp
  arch="$(_detect_arch)"
  target="${_ENSURE_BIN_DIR}/k3d"

  if [[ -x "${target}" ]] && "${target}" version 2>/dev/null | grep -q "${K3D_VERSION}"; then
    return 0
  fi

  existing="$(command -v k3d 2>/dev/null || true)"
  if [[ -n "${existing}" && "${existing}" != "${target}" ]] \
    && "${existing}" version 2>/dev/null | grep -q "${K3D_VERSION}"; then
    rm -f "${target}"
    return 0
  fi

  mkdir -p "${_ENSURE_BIN_DIR}"
  url="https://github.com/k3d-io/k3d/releases/download/${K3D_VERSION}/k3d-linux-${arch}"
  _ensure_log "Downloading k3d ${K3D_VERSION} (${arch}) to ${target}..."
  tmp="$(mktemp "${_ENSURE_BIN_DIR}/.k3d.XXXXXX")"
  if ! curl -fsSL "${url}" -o "${tmp}"; then
    rm -f "${tmp}"
    _ensure_die "Failed to download k3d from ${url}"
  fi
  chmod +x "${tmp}"
  mv "${tmp}" "${target}"
  "${target}" version | grep -q "${K3D_VERSION}" \
    || _ensure_die "Downloaded k3d version mismatch (expected ${K3D_VERSION})"
}

ensure_kubectl() {
  local arch target existing url tmp
  arch="$(_detect_arch)"
  target="${_ENSURE_BIN_DIR}/kubectl"

  if [[ -x "${target}" ]] && "${target}" version --client 2>/dev/null | grep -q "${KUBECTL_VERSION}"; then
    return 0
  fi

  existing="$(command -v kubectl 2>/dev/null || true)"
  if [[ -n "${existing}" && "${existing}" != "${target}" ]] \
    && "${existing}" version --client 2>/dev/null | grep -q "${KUBECTL_VERSION}"; then
    rm -f "${target}"
    return 0
  fi

  mkdir -p "${_ENSURE_BIN_DIR}"
  url="https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${arch}/kubectl"
  _ensure_log "Downloading kubectl ${KUBECTL_VERSION} (${arch}) to ${target}..."
  tmp="$(mktemp "${_ENSURE_BIN_DIR}/.kubectl.XXXXXX")"
  if ! curl -fsSL "${url}" -o "${tmp}"; then
    rm -f "${tmp}"
    _ensure_die "Failed to download kubectl from ${url}"
  fi
  chmod +x "${tmp}"
  mv "${tmp}" "${target}"
  "${target}" version --client | grep -q "${KUBECTL_VERSION}" \
    || _ensure_die "Downloaded kubectl version mismatch (expected ${KUBECTL_VERSION})"
}

ensure_helm() {
  if command -v helm >/dev/null 2>&1; then
    return 0
  fi

  local arch target url tmp_dir
  arch="$(_detect_arch)"
  target="${_ENSURE_BIN_DIR}/helm"

  if [[ -x "${target}" ]]; then
    return 0
  fi

  mkdir -p "${_ENSURE_BIN_DIR}"
  url="https://get.helm.sh/helm-${HELM_VERSION}-linux-${arch}.tar.gz"
  _ensure_log "Downloading helm ${HELM_VERSION} (${arch}) to ${target}..."
  tmp_dir="$(mktemp -d)"
  if ! curl -fsSL "${url}" -o "${tmp_dir}/helm.tar.gz"; then
    rm -rf "${tmp_dir}"
    _ensure_die "Failed to download helm from ${url}"
  fi
  tar -xzf "${tmp_dir}/helm.tar.gz" -C "${tmp_dir}" "linux-${arch}/helm"
  chmod +x "${tmp_dir}/linux-${arch}/helm"
  mv "${tmp_dir}/linux-${arch}/helm" "${target}"
  rm -rf "${tmp_dir}"
}

ensure_it_tools() {
  ensure_k3d
  ensure_kubectl
  ensure_helm
  export PATH="${_ENSURE_BIN_DIR}:${PATH}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  ensure_it_tools
fi
