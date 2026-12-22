#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_PROFILE_DIR="${SCRIPT_DIR}/../profile/ci-4cpu"

usage() {
  cat <<'EOF'
Usage: validate-profile.sh [--online-cpus <cpuset-list>] [profile-dir]

Validates cross-file consistency across a Virtual Lane Device Profile
(host-topology.json, capabilities.json, nri-balloons-values.yaml) and checks
that the host's online CPUs cover every CPU ID declared by the profile.

Options:
  --online-cpus <list>  Override host online CPUs (also: HOST_ONLINE_CPUS env var).
  -h, --help            Show this help message.
EOF
}

error() {
  printf '[ERROR] %s\n' "$*" >&2
}

yaml_to_json() {
  local yaml_file="$1"
  if command -v yq >/dev/null 2>&1; then
    yq eval -o=json '.' "$yaml_file"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import json, sys, yaml; json.dump(yaml.safe_load(open(sys.argv[1])), sys.stdout)' "$yaml_file"
  else
    error "Either yq or python3 (with PyYAML) is required to parse YAML"
    return 1
  fi
}

# Parse a Linux cpuset list (e.g. "0-3", "0,2-3") into a sorted unique JSON array of ints.
expand_cpuset() {
  local raw="${1:-}"
  raw="${raw//[[:space:]]/}"
  if [[ -z "$raw" || "$raw" == ,* || "$raw" == *, || "$raw" == *,,* ]]; then
    return 1
  fi

  local -a tokens=()
  local -a cpus=()
  IFS=',' read -r -a tokens <<< "$raw"

  local token start end i
  for token in "${tokens[@]}"; do
    if [[ -z "$token" ]]; then
      return 1
    elif [[ "$token" =~ ^[0-9]+$ ]]; then
      cpus+=("$(( 10#$token ))")
    elif [[ "$token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      start="$(( 10#${BASH_REMATCH[1]} ))"
      end="$(( 10#${BASH_REMATCH[2]} ))"
      if (( start > end )); then
        return 1
      fi
      for (( i = start; i <= end; i++ )); do
        cpus+=("$i")
      done
    else
      return 1
    fi
  done

  if [[ "${#cpus[@]}" -eq 0 ]]; then
    return 1
  fi

  printf '%s\n' "${cpus[@]}" | jq -sc 'unique | sort'
}

validate_cpus() {
  local topology_file="$1"
  local capabilities_file="$2"
  local nri_json="$3"

  # 1. Validate host-topology.json cores structure
  local topo_err
  if ! topo_err="$(jq -r '
    if (.cores | type) != "array" or (.cores | length) == 0 then
      "host-topology.json: cores must be a non-empty array"
    else
      [ .cores[] |
        if (.id | type) != "number" or (.id != (.id | floor)) or (.id < 0) then
          "invalid core id: \(.id)"
        elif (.type | type) != "string" or ((.type == "reserved" or .type == "shared" or .type == "isolated") | not) then
          "core \(.id) has invalid or empty type \(.type | tojson) (expected reserved, shared, or isolated)"
        elif (.class | type) != "string" or ((.class == "performance" or .class == "efficiency" or .class == "low-power") | not) then
          "core \(.id) has invalid class \(.class | tojson)"
        else empty end
      ] as $errs |
      if ($errs | length) > 0 then
        "host-topology.json: " + ($errs | join("; "))
      elif (([.cores[].id] | length) != ([.cores[].id] | unique | length)) then
        "host-topology.json: duplicate core IDs detected"
      else
        ""
      end
    end
  ' "$topology_file")"; then
    error "Failed to inspect cores in $topology_file"
    return 1
  fi
  if [[ -n "$topo_err" ]]; then
    error "$topo_err"
    return 1
  fi

  # 2. Extract CPU sets and grouped counts from host-topology.json
  local topo_all_cpus topo_reserved_cpus topo_isolated_pairs topo_type_class_counts
  topo_all_cpus="$(jq -c '[.cores[].id] | sort' "$topology_file")"
  topo_reserved_cpus="$(jq -c '[.cores[] | select(.type == "reserved") | .id] | sort' "$topology_file")"
  topo_isolated_pairs="$(jq -c '[.cores[] | select(.type == "isolated") | {id: .id, class: .class}] | sort_by(.id)' "$topology_file")"
  topo_type_class_counts="$(jq -c '
    [.cores[] | select(.type == "isolated" or .type == "shared")]
    | group_by(.type + "|" + .class)
    | map({type: .[0].type, class: .[0].class, cores: length})
    | sort_by(.type, .class)
  ' "$topology_file")"

  # 3. Validate capabilities.json properties.cpus structure and compare counts against host-topology.json
  local caps_err
  if ! caps_err="$(jq -r '
    if (.properties.cpus | type) != "array" or (.properties.cpus | length) == 0 then
      "capabilities.json: properties.cpus must be a non-empty array"
    else
      [ .properties.cpus[] |
        if (.cores | type) != "number" or .cores <= 0 or (.cores != (.cores | floor)) then
          "invalid cores count \(.cores)"
        elif (.type | type) != "string" or ((.type == "isolated" or .type == "shared") | not) then
          "invalid cpu type \(.type | tojson)"
        elif (.class | type) != "string" or ((.class == "performance" or .class == "efficiency" or .class == "low-power") | not) then
          "invalid cpu class \(.class | tojson)"
        else empty end
      ] as $errs |
      if ($errs | length) > 0 then
        "capabilities.json: " + ($errs | join("; "))
      else
        ""
      end
    end
  ' "$capabilities_file")"; then
    error "Failed to inspect properties.cpus in $capabilities_file"
    return 1
  fi
  if [[ -n "$caps_err" ]]; then
    error "$caps_err"
    return 1
  fi

  local caps_type_class_counts
  caps_type_class_counts="$(jq -c '
    .properties.cpus
    | group_by(.type + "|" + .class)
    | map({type: .[0].type, class: .[0].class, cores: ([.[].cores] | add)})
    | sort_by(.type, .class)
  ' "$capabilities_file")"

  if [[ "$topo_type_class_counts" != "$caps_type_class_counts" ]]; then
    error "CPU count/class mismatch between host-topology.json ($topo_type_class_counts) and capabilities.json ($caps_type_class_counts)"
    return 1
  fi

  # 4. Validate NRI availableResources and reservedResources cpusets against host-topology.json
  local nri_avail_raw nri_reserved_raw nri_avail_cpus nri_reserved_cpus
  nri_avail_raw="$(jq -r '.config.availableResources.cpu // ""' <<<"$nri_json")"
  if [[ "$nri_avail_raw" != cpuset:* ]]; then
    error "nri-balloons-values.yaml: config.availableResources.cpu must start with 'cpuset:' (got: '$nri_avail_raw')"
    return 1
  fi
  if ! nri_avail_cpus="$(expand_cpuset "${nri_avail_raw#cpuset:}")"; then
    error "nri-balloons-values.yaml: invalid config.availableResources.cpu cpuset '$nri_avail_raw'"
    return 1
  fi
  if [[ "$nri_avail_cpus" != "$topo_all_cpus" ]]; then
    error "CPU set mismatch: host-topology.json cores=$topo_all_cpus vs nri-balloons-values.yaml availableResources=$nri_avail_cpus"
    return 1
  fi

  nri_reserved_raw="$(jq -r '.config.reservedResources.cpu // ""' <<<"$nri_json")"
  if [[ "$nri_reserved_raw" != cpuset:* ]]; then
    error "nri-balloons-values.yaml: config.reservedResources.cpu must start with 'cpuset:' (got: '$nri_reserved_raw')"
    return 1
  fi
  if ! nri_reserved_cpus="$(expand_cpuset "${nri_reserved_raw#cpuset:}")"; then
    error "nri-balloons-values.yaml: invalid config.reservedResources.cpu cpuset '$nri_reserved_raw'"
    return 1
  fi
  if [[ "$nri_reserved_cpus" != "$topo_reserved_cpus" ]]; then
    error "Reserved CPU mismatch: host-topology.json reserved=$topo_reserved_cpus vs nri-balloons-values.yaml reservedResources=$nri_reserved_cpus"
    return 1
  fi

  # 5. Validate NRI balloonTypes entries and compare isolated CPU IDs & classes against host-topology.json
  local nri_balloon_err
  if ! nri_balloon_err="$(jq -r '
    if (.config.balloonTypes | type) != "array" then
      "nri-balloons-values.yaml: config.balloonTypes must be an array"
    else
      [ .config.balloonTypes[] |
        if (.name | type) != "string" or ((.name | test("^i[pel]c[0-9]+$")) | not) then
          "balloon \(.name | tojson) does not match i<class>c<id> naming convention"
        elif .preferIsolCpus != true then
          "balloon \(.name): preferIsolCpus must be true (got \(.preferIsolCpus | tojson))"
        elif .minCPUs != 1 or .maxCPUs != 1 or .minBalloons != 1 or .maxBalloons != 1 then
          "balloon \(.name): minCPUs, maxCPUs, minBalloons, and maxBalloons must all be 1"
        elif (.preferCloseToDevices | type) != "array" or (.preferCloseToDevices | length) == 0 then
          "balloon \(.name): preferCloseToDevices must be a non-empty array"
        else
          (.name | capture("^i(?<abbr>[pel])c(?<id>[0-9]+)$")) as $m |
          ([ .preferCloseToDevices[] | select(type == "string") | [scan("cpu([0-9]+)") | .[0] | tonumber] ] | add // [] | unique) as $dev_ids |
          if ($dev_ids | length) != 1 or ($dev_ids[0] != ($m.id | tonumber)) then
            "balloon \(.name): preferCloseToDevices CPU refs \($dev_ids | tojson) do not match balloon CPU ID \($m.id)"
          else empty end
        end
      ] as $errs |
      if ($errs | length) > 0 then
        "nri-balloons-values.yaml: " + ($errs | join("; "))
      else
        ""
      end
    end
  ' <<<"$nri_json")"; then
    error "Failed to inspect config.balloonTypes in nri-balloons-values.yaml"
    return 1
  fi
  if [[ -n "$nri_balloon_err" ]]; then
    error "$nri_balloon_err"
    return 1
  fi

  local nri_isolated_pairs
  nri_isolated_pairs="$(jq -c '
    [ .config.balloonTypes[] |
      (.name | capture("^i(?<abbr>[pel])c(?<id>[0-9]+)$")) as $m |
      {
        id: ($m.id | tonumber),
        class: (if $m.abbr == "p" then "performance" elif $m.abbr == "e" then "efficiency" else "low-power" end)
      }
    ] | sort_by(.id)
  ' <<<"$nri_json")"

  local nri_unique_count nri_total_count
  nri_total_count="$(jq 'length' <<<"$nri_isolated_pairs")"
  nri_unique_count="$(jq '[.[].id] | unique | length' <<<"$nri_isolated_pairs")"
  if [[ "$nri_total_count" -ne "$nri_unique_count" ]]; then
    error "nri-balloons-values.yaml: duplicate isolated CPU IDs across balloonTypes"
    return 1
  fi

  if [[ "$topo_isolated_pairs" != "$nri_isolated_pairs" ]]; then
    error "Isolated CPU mismatch between host-topology.json ($topo_isolated_pairs) and nri-balloons-values.yaml balloons ($nri_isolated_pairs)"
    return 1
  fi
}

# Parse an integer binary cache quantity (e.g. "8192Ki", "8Mi", "1Gi") into KiB.
parse_size_to_kib() {
  local raw="${1:-}"
  if [[ "$raw" =~ ^([0-9]+)Ki$ ]]; then
    printf '%s\n' "$(( 10#${BASH_REMATCH[1]} ))"
  elif [[ "$raw" =~ ^([0-9]+)Mi$ ]]; then
    printf '%s\n' "$(( 10#${BASH_REMATCH[1]} * 1024 ))"
  elif [[ "$raw" =~ ^([0-9]+)Gi$ ]]; then
    printf '%s\n' "$(( 10#${BASH_REMATCH[1]} * 1024 * 1024 ))"
  elif [[ "$raw" =~ ^([0-9]+)Ti$ ]]; then
    printf '%s\n' "$(( 10#${BASH_REMATCH[1]} * 1024 * 1024 * 1024 ))"
  else
    return 1
  fi
}

validate_caches_and_rdt() {
  local topology_file="$1"
  local capabilities_file="$2"
  local nri_json="$3"

  # 1. Validate max_clos and L3 caches in host-topology.json
  local topo_cache_err
  if ! topo_cache_err="$(jq -r '
    if (.max_clos | type) != "number" or (.max_clos != (.max_clos | floor)) or .max_clos < 2 then
      "host-topology.json: max_clos must be an integer >= 2 (got \(.max_clos | tojson))"
    elif (.caches | type) != "array" then
      "host-topology.json: caches must be an array"
    else
      ([.caches[] | select((.level // "" | ascii_upcase) == "L3")]) as $l3 |
      if ($l3 | length) == 0 then
        "host-topology.json: must declare at least one L3 cache"
      elif (([$l3[].id] | length) != ([$l3[].id] | unique | length)) then
        "host-topology.json: duplicate L3 cache IDs detected"
      else
        [ $l3[] |
          if (.id | type) != "string" or (.id == "") then
            "L3 cache missing non-empty string id"
          elif (.ways | type) != "number" or (.ways != (.ways | floor)) or .ways < 1 or .ways > 64 then
            "L3 cache \(.id): ways must be an integer in [1, 64] (got \(.ways | tojson))"
          elif (.way_size_kb | type) != "number" or (.way_size_kb != (.way_size_kb | floor)) or .way_size_kb <= 0 then
            "L3 cache \(.id): way_size_kb must be a positive integer (got \(.way_size_kb | tojson))"
          elif (.size_kb | type) != "number" or (.size_kb != (.size_kb | floor)) or .size_kb <= 0 then
            "L3 cache \(.id): size_kb must be a positive integer (got \(.size_kb | tojson))"
          elif (.ways * .way_size_kb) != .size_kb then
            "L3 cache \(.id): ways (\(.ways)) * way_size_kb (\(.way_size_kb)) != size_kb (\(.size_kb))"
          elif (.cores | type) != "string" or (.cores == "") then
            "L3 cache \(.id): cores cpuset string is required"
          else empty end
        ] as $errs |
        if ($errs | length) > 0 then
          "host-topology.json: " + ($errs | join("; "))
        else
          ""
        end
      end
    end
  ' "$topology_file")"; then
    error "Failed to inspect caches in $topology_file"
    return 1
  fi
  if [[ -n "$topo_cache_err" ]]; then
    error "$topo_cache_err"
    return 1
  fi

  # 2. Validate each L3 cache cores cpuset and verify all isolated CPUs are covered by L3 caches
  local -a covered_l3_cpus=()
  local cache_id cache_cores expanded_cores cpu_id
  while IFS=$'\t' read -r cache_id cache_cores; do
    if ! expanded_cores="$(expand_cpuset "$cache_cores")"; then
      error "host-topology.json: L3 cache $cache_id has invalid cores cpuset '$cache_cores'"
      return 1
    fi
    while IFS= read -r cpu_id; do
      [[ -n "$cpu_id" ]] && covered_l3_cpus+=("$cpu_id")
    done < <(jq -r '.[]' <<<"$expanded_cores")
  done < <(jq -r '.caches[] | select((.level // "" | ascii_upcase) == "L3") | [.id, .cores] | @tsv' "$topology_file")

  local covered_l3_json uncovered_isolated
  covered_l3_json="$(printf '%s\n' "${covered_l3_cpus[@]}" | jq -sc 'unique | sort')"
  uncovered_isolated="$(jq -c --argjson covered "$covered_l3_json" '
    [.cores[] | select(.type == "isolated") | .id] - $covered
  ' "$topology_file")"
  if [[ "$uncovered_isolated" != "[]" ]]; then
    error "host-topology.json: isolated CPUs $uncovered_isolated are not covered by any L3 cache cores set ($covered_l3_json)"
    return 1
  fi

  # 3. Validate capabilities.json device ID and L3 cache entries
  local caps_id
  caps_id="$(jq -r '.properties.id // ""' "$capabilities_file")"
  if [[ ! "$caps_id" =~ ^[A-Za-z0-9._~-]+(/[A-Za-z0-9._~-]+)*$ ]]; then
    error "capabilities.json: invalid properties.id '$caps_id'"
    return 1
  fi

  local caps_l3_count topo_l3_count
  topo_l3_count="$(jq '[.caches[] | select((.level // "" | ascii_upcase) == "L3")] | length' "$topology_file")"
  caps_l3_count="$(jq '[(.properties.cache // [])[] | select(.level == "L3")] | length' "$capabilities_file")"

  if [[ "$caps_l3_count" -eq 0 ]]; then
    error "capabilities.json: must declare at least one L3 cache"
    return 1
  fi
  if [[ "$topo_l3_count" -ne "$caps_l3_count" ]]; then
    error "L3 cache count mismatch: host-topology.json has $topo_l3_count vs capabilities.json has $caps_l3_count"
    return 1
  fi

  local -a caps_sizes_kib=()
  local size_str size_kib has_exclusive
  while IFS=$'\t' read -r size_str has_exclusive; do
    if [[ "$has_exclusive" != "true" ]]; then
      error "capabilities.json: L3 cache entry ($size_str) must include 'exclusive' in allocationTypes"
      return 1
    fi
    if ! size_kib="$(parse_size_to_kib "$size_str")" || (( size_kib <= 0 )); then
      error "capabilities.json: invalid L3 cache binary size '$size_str'"
      return 1
    fi
    caps_sizes_kib+=("$size_kib")
  done < <(jq -r '
    .properties.cache[] | select(.level == "L3") |
    [.size, (((.allocationTypes // []) | index("exclusive")) != null | tostring)] | @tsv
  ' "$capabilities_file")

  local topo_l3_sizes caps_l3_sizes
  topo_l3_sizes="$(jq -c '[.caches[] | select((.level // "" | ascii_upcase) == "L3") | .size_kb] | sort' "$topology_file")"
  caps_l3_sizes="$(printf '%s\n' "${caps_sizes_kib[@]}" | jq -sc 'sort')"
  if [[ "$topo_l3_sizes" != "$caps_l3_sizes" ]]; then
    error "L3 cache size mismatch (KiB): host-topology.json=$topo_l3_sizes vs capabilities.json=$caps_l3_sizes"
    return 1
  fi

  # 4. Validate NRI RDT hardware control disabled & fullCache cleared
  local nri_rdt_err
  nri_rdt_err="$(jq -r '
    if (.config.control.rdt.enable | type) != "boolean" or .config.control.rdt.enable != false then
      "nri-balloons-values.yaml: config.control.rdt.enable must be false (got \(.config.control.rdt.enable | tojson))"
    elif (.config.control.rdt.partitions | type) != "object" or ((.config.control.rdt.partitions | has("fullCache")) | not) or .config.control.rdt.partitions.fullCache != null then
      "nri-balloons-values.yaml: config.control.rdt.partitions.fullCache must be explicitly null"
    else
      ""
    end
  ' <<<"$nri_json")"
  if [[ -n "$nri_rdt_err" ]]; then
    error "$nri_rdt_err"
    return 1
  fi
}

validate_host_online_cpus() {
  local topology_file="$1"
  local online_cpus_override="$2"
  local online_cpus_file="${HOST_ONLINE_CPUS_FILE:-/sys/devices/system/cpu/online}"

  local online_raw="$online_cpus_override"
  if [[ -z "$online_raw" ]]; then
    if [[ ! -r "$online_cpus_file" ]]; then
      error "Unable to read host online CPUs from '$online_cpus_file'"
      return 1
    fi
    online_raw="$(<"$online_cpus_file")"
  fi

  local online_json
  if ! online_json="$(expand_cpuset "$online_raw")"; then
    error "Invalid host online CPUs specification: '$online_raw'"
    return 1
  fi

  local profile_cpus missing_cpus
  profile_cpus="$(jq -c '[.cores[].id] | unique | sort' "$topology_file")"
  missing_cpus="$(jq -cn --argjson req "$profile_cpus" --argjson online "$online_json" '$req - $online')"

  if [[ "$missing_cpus" != "[]" ]]; then
    error "Host online CPUs ('$online_raw') do not cover profile CPUs $profile_cpus; missing CPU IDs: $missing_cpus"
    return 1
  fi
}

main() {
  local profile_dir=""
  local online_cpus_override="${HOST_ONLINE_CPUS:-}"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help)
        usage
        return 0
        ;;
      --online-cpus)
        if [[ $# -lt 2 ]]; then
          error "--online-cpus requires a value"
          return 1
        fi
        online_cpus_override="$2"
        shift 2
        ;;
      --*)
        error "Unknown option: $1"
        return 1
        ;;
      *)
        if [[ -n "$profile_dir" ]]; then
          error "Unexpected argument: $1"
          return 1
        fi
        profile_dir="$1"
        shift
        ;;
    esac
  done

  profile_dir="${profile_dir:-$DEFAULT_PROFILE_DIR}"

  if ! command -v jq >/dev/null 2>&1; then
    error "jq is required"
    return 1
  fi

  local topology_file="${profile_dir}/host-topology.json"
  local capabilities_file="${profile_dir}/capabilities.json"
  local nri_file="${profile_dir}/nri-balloons-values.yaml"

  for f in "$topology_file" "$capabilities_file" "$nri_file"; do
    if [[ ! -f "$f" ]]; then
      error "Missing profile artifact: $f"
      return 1
    fi
  done

  jq empty "$topology_file" >/dev/null 2>&1 || { error "Invalid JSON: $topology_file"; return 1; }
  jq empty "$capabilities_file" >/dev/null 2>&1 || { error "Invalid JSON: $capabilities_file"; return 1; }
  local nri_json
  nri_json="$(yaml_to_json "$nri_file")" || { error "Invalid YAML: $nri_file"; return 1; }
  jq empty <<<"$nri_json" >/dev/null 2>&1 || { error "Failed to parse YAML as JSON: $nri_file"; return 1; }

  validate_cpus "$topology_file" "$capabilities_file" "$nri_json" || return 1
  validate_caches_and_rdt "$topology_file" "$capabilities_file" "$nri_json" || return 1
  validate_host_online_cpus "$topology_file" "$online_cpus_override" || return 1

  printf '[OK] Profile validated: %s\n' "$profile_dir"
}

main "$@"
