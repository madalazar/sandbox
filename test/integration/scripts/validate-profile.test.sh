#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VALIDATOR="${SCRIPT_DIR}/validate-profile.sh"
PROFILE_DIR="${SCRIPT_DIR}/../profile/ci-4cpu"

PASS_COUNT=0
FAIL_COUNT=0
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

assert_pass() {
  local name="$1"
  shift
  local output
  if output="$("$@" 2>&1)"; then
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS: %s\n' "$name"
  else
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf 'FAIL: %s (expected exit 0, got non-zero)\n%s\n' "$name" "$output" >&2
  fi
}

assert_fail() {
  local name="$1"
  local expected_pattern="$2"
  shift 2
  local output
  if output="$("$@" 2>&1)"; then
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf 'FAIL: %s (expected non-zero exit, got 0)\n%s\n' "$name" "$output" >&2
  elif [[ -n "$expected_pattern" ]] && ! grep -Eqi -- "$expected_pattern" <<<"$output"; then
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf 'FAIL: %s (error output did not match /%s/)\n%s\n' "$name" "$expected_pattern" "$output" >&2
  else
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS: %s\n' "$name"
  fi
}

make_profile_copy() {
  local name="$1"
  local dir="${TMP_ROOT}/${name}"
  mkdir -p "$dir"
  cp "${PROFILE_DIR}/host-topology.json" "${PROFILE_DIR}/capabilities.json" "${PROFILE_DIR}/nri-balloons-values.yaml" "$dir/"
  printf '%s\n' "$dir"
}

# Slice 1: Valid checked-in ci-4cpu profile passes validation
assert_pass "valid ci-4cpu profile passes" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$PROFILE_DIR"

assert_pass "default profile path passes when no positional arg given" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR"

# Slice 2: CPU ID, count, class, and balloon consistency drift checks
d="$(make_profile_copy "drift-balloon-name-id")"
yq eval -i '.config.balloonTypes[1].name = "ipc4"' "$d/nri-balloons-values.yaml"
assert_fail "rejects balloon name CPU ID drift" "balloon|isolated" \
  env HOST_ONLINE_CPUS="0-7" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-balloon-device-id")"
yq eval -i '.config.balloonTypes[1].preferCloseToDevices[0] = "/sys/devices/system/cpu/cpu1/cache/index2"' "$d/nri-balloons-values.yaml"
assert_fail "rejects preferCloseToDevices CPU ID drift" "preferCloseToDevices|cpu" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-balloon-class")"
yq eval -i '.config.balloonTypes[0].name = "iec2"' "$d/nri-balloons-values.yaml"
assert_fail "rejects balloon class mismatch against host-topology" "isolated|class|balloon" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-missing-balloon")"
yq eval -i 'del(.config.balloonTypes[1])' "$d/nri-balloons-values.yaml"
assert_fail "rejects missing isolated balloon in NRI values" "isolated|balloon" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-isolated-count-caps")"
jq '.properties.cpus |= map(if .type == "isolated" then .cores = 3 else . end)' "$d/capabilities.json" > "$d/capabilities.json.tmp"
mv "$d/capabilities.json.tmp" "$d/capabilities.json"
assert_fail "rejects isolated CPU count drift in capabilities.json" "isolated|cpu" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-shared-count-caps")"
jq '.properties.cpus |= map(if .type == "shared" then .cores = 2 else . end)' "$d/capabilities.json" > "$d/capabilities.json.tmp"
mv "$d/capabilities.json.tmp" "$d/capabilities.json"
assert_fail "rejects shared CPU count drift in capabilities.json" "shared|cpu" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-available-resources")"
yq eval -i '.config.availableResources.cpu = "cpuset:0-2"' "$d/nri-balloons-values.yaml"
assert_fail "rejects availableResources drift in NRI values" "availableResources" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-reserved-resources")"
yq eval -i '.config.reservedResources.cpu = "cpuset:0-1"' "$d/nri-balloons-values.yaml"
assert_fail "rejects reservedResources drift in NRI values" "reservedResources" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-empty-core-type")"
jq '.cores[1].type = ""' "$d/host-topology.json" > "$d/host-topology.json.tmp"
mv "$d/host-topology.json.tmp" "$d/host-topology.json"
assert_fail "rejects empty CPU type in host-topology.json" "type" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-prefer-isol-false")"
yq eval -i '.config.balloonTypes[0].preferIsolCpus = false' "$d/nri-balloons-values.yaml"
assert_fail "rejects preferIsolCpus=false in NRI balloon" "preferIsolCpus" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

# Slice 3: L3 cache count, size, way math, max_clos, and NRI RDT control checks
d="$(make_profile_copy "drift-way-count-internal")"
jq '.caches[0].ways = 6' "$d/host-topology.json" > "$d/host-topology.json.tmp"
mv "$d/host-topology.json.tmp" "$d/host-topology.json"
assert_fail "rejects way count drift (ways * way_size_kb != size_kb)" "ways|size_kb" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-way-count-cross-file")"
jq '.caches[0].ways = 6 | .caches[0].size_kb = 6144' "$d/host-topology.json" > "$d/host-topology.json.tmp"
mv "$d/host-topology.json.tmp" "$d/host-topology.json"
assert_fail "rejects way count + size_kb drift against capabilities.json" "L3|cache|size" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-caps-cache-size")"
jq '.properties.cache[0].size = "4096Ki"' "$d/capabilities.json" > "$d/capabilities.json.tmp"
mv "$d/capabilities.json.tmp" "$d/capabilities.json"
assert_fail "rejects L3 cache size drift in capabilities.json" "L3|cache|size" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-extra-l3-topo")"
jq '.caches += [{"level":"L3","id":"1","size_kb":8192,"ways":8,"way_size_kb":1024,"cores":"0-3"}]' "$d/host-topology.json" > "$d/host-topology.json.tmp"
mv "$d/host-topology.json.tmp" "$d/host-topology.json"
assert_fail "rejects L3 cache count drift in host-topology.json" "L3|cache|count" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-extra-l3-caps")"
jq '.properties.cache += [{"level":"L3","size":"8192Ki","allocationTypes":["exclusive","shared"]}]' "$d/capabilities.json" > "$d/capabilities.json.tmp"
mv "$d/capabilities.json.tmp" "$d/capabilities.json"
assert_fail "rejects L3 cache count drift in capabilities.json" "L3|cache|count" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "valid-mi-unit-conversion")"
jq '.properties.cache[0].size = "8Mi"' "$d/capabilities.json" > "$d/capabilities.json.tmp"
mv "$d/capabilities.json.tmp" "$d/capabilities.json"
assert_pass "accepts equivalent binary unit (8Mi == 8192Ki)" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-l3-cores-uncovered")"
jq '.caches[0].cores = "0-2"' "$d/host-topology.json" > "$d/host-topology.json.tmp"
mv "$d/host-topology.json.tmp" "$d/host-topology.json"
assert_fail "rejects L3 cache cores not covering all isolated CPUs" "isolated|L3|cores" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-max-clos-too-small")"
jq '.max_clos = 1' "$d/host-topology.json" > "$d/host-topology.json.tmp"
mv "$d/host-topology.json.tmp" "$d/host-topology.json"
assert_fail "rejects max_clos < 2 in host-topology.json" "max_clos" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-rdt-enable-true")"
yq eval -i '.config.control.rdt.enable = true' "$d/nri-balloons-values.yaml"
assert_fail "rejects control.rdt.enable=true in Virtual Lane profile" "rdt|enable" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

d="$(make_profile_copy "drift-rdt-fullcache-missing")"
yq eval -i 'del(.config.control.rdt.partitions.fullCache)' "$d/nri-balloons-values.yaml"
assert_fail "rejects missing fullCache: null in NRI RDT control" "fullCache" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

# Slice 4: Host online-CPU subset check
assert_pass "passes with non-contiguous host online CPUs covering 0-3" \
  env HOST_ONLINE_CPUS="0,1,2-3,8-11" "$VALIDATOR" "$PROFILE_DIR"

assert_pass "passes with --online-cpus CLI flag covering 0-3" \
  "$VALIDATOR" --online-cpus "0-7" "$PROFILE_DIR"

assert_pass "passes against actual host /sys/devices/system/cpu/online" \
  env -u HOST_ONLINE_CPUS -u HOST_ONLINE_CPUS_FILE "$VALIDATOR" "$PROFILE_DIR"

assert_fail "fails fast when host online CPUs miss isolated CPU 3" "online|missing|3" \
  env HOST_ONLINE_CPUS="0-2" "$VALIDATOR" "$PROFILE_DIR"

assert_fail "fails fast via --online-cpus when host misses CPU 0" "online|missing|0" \
  "$VALIDATOR" --online-cpus "1-3" "$PROFILE_DIR"

assert_fail "fails fast when host online CPUs have gap at CPU 2" "online|missing|2" \
  env HOST_ONLINE_CPUS="0-1,3-7" "$VALIDATOR" "$PROFILE_DIR"

assert_fail "fails fast on malformed HOST_ONLINE_CPUS" "online|invalid" \
  env HOST_ONLINE_CPUS="3-1" "$VALIDATOR" "$PROFILE_DIR"

assert_fail "fails fast on trailing comma in HOST_ONLINE_CPUS" "online|invalid" \
  env HOST_ONLINE_CPUS="0-3," "$VALIDATOR" "$PROFILE_DIR"

assert_fail "fails fast on leading comma in HOST_ONLINE_CPUS" "online|invalid" \
  env HOST_ONLINE_CPUS=",0-3" "$VALIDATOR" "$PROFILE_DIR"

assert_fail "fails fast on empty token in HOST_ONLINE_CPUS" "online|invalid" \
  env HOST_ONLINE_CPUS="0,,1-3" "$VALIDATOR" "$PROFILE_DIR"

assert_pass "parses leading-zero CPU IDs in base 10 without octal error" \
  env HOST_ONLINE_CPUS="00-09" "$VALIDATOR" "$PROFILE_DIR"

d="$(make_profile_copy "valid-leading-zero-cache-size")"
jq '.properties.cache[0].size = "08Mi"' "$d/capabilities.json" > "$d/capabilities.json.tmp"
mv "$d/capabilities.json.tmp" "$d/capabilities.json"
assert_pass "parses leading-zero binary size (08Mi == 8192Ki) in base 10" \
  env HOST_ONLINE_CPUS="0-3" "$VALIDATOR" "$d"

assert_fail "fails fast when HOST_ONLINE_CPUS_FILE does not exist" "online|read" \
  env -u HOST_ONLINE_CPUS HOST_ONLINE_CPUS_FILE="${TMP_ROOT}/does-not-exist" "$VALIDATOR" "$PROFILE_DIR"

printf '\nSummary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
[[ "$FAIL_COUNT" -eq 0 ]]
