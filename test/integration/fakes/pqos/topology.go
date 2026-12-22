package main

import (
	"encoding/json"
	"fmt"
	"math/bits"
	"os"
	"strconv"
	"strings"
)

const maxCacheWays = 64

type topologyFile struct {
	SchemaVersion string          `json:"schemaVersion"`
	GeneratedAt   string          `json:"generatedAt"`
	PQoSInterface string          `json:"pqos_interface"`
	MaxClos       int             `json:"max_clos"`
	Cores         []topologyCore  `json:"cores"`
	Caches        []topologyCache `json:"caches"`
}

type topologyCore struct {
	ID    int    `json:"id"`
	Class string `json:"class"`
	Type  string `json:"type"`
}

type topologyCache struct {
	Level     string `json:"level"`
	ID        string `json:"id"`
	SizeKB    int64  `json:"size_kb"`
	Ways      int64  `json:"ways"`
	WaySizeKB int64  `json:"way_size_kb"`
	Cores     string `json:"cores"`
}

type l3CacheInfo struct {
	ID    string
	Ways  int
	Cores map[int]struct{}
}

type topology struct {
	MaxClos    int
	L3Caches   map[string]l3CacheInfo
	KnownCores map[int]struct{}
}

func loadTopology(path string) (*topology, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read topology %q: %w", path, err)
	}

	var raw topologyFile
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil, fmt.Errorf("parse topology %q: %w", path, err)
	}

	if raw.MaxClos <= 0 {
		return nil, fmt.Errorf("invalid topology %q: max_clos must be > 0 (got %d)", path, raw.MaxClos)
	}

	topo := &topology{
		MaxClos:    raw.MaxClos,
		L3Caches:   make(map[string]l3CacheInfo),
		KnownCores: make(map[int]struct{}),
	}

	for _, core := range raw.Cores {
		if core.ID < 0 {
			return nil, fmt.Errorf("invalid topology %q: negative core id %d", path, core.ID)
		}
		topo.KnownCores[core.ID] = struct{}{}
	}

	for _, cache := range raw.Caches {
		if !strings.EqualFold(strings.TrimSpace(cache.Level), "L3") {
			continue
		}
		id := strings.TrimSpace(cache.ID)
		if id == "" {
			return nil, fmt.Errorf("invalid topology %q: L3 cache has empty id", path)
		}
		if cache.Ways <= 0 || cache.Ways > maxCacheWays {
			return nil, fmt.Errorf("invalid topology %q: L3 cache %q ways must be in [1,%d] (got %d)", path, id, maxCacheWays, cache.Ways)
		}

		cacheCores := make(map[int]struct{})
		if strings.TrimSpace(cache.Cores) != "" {
			cpus, err := parseCPUSet(cache.Cores)
			if err != nil {
				return nil, fmt.Errorf("invalid topology %q: L3 cache %q cores %q: %w", path, id, cache.Cores, err)
			}
			for _, cpu := range cpus {
				cacheCores[cpu] = struct{}{}
				topo.KnownCores[cpu] = struct{}{}
			}
		}

		topo.L3Caches[id] = l3CacheInfo{
			ID:    id,
			Ways:  int(cache.Ways),
			Cores: cacheCores,
		}
	}

	if len(topo.L3Caches) == 0 {
		return nil, fmt.Errorf("invalid topology %q: no L3 caches configured", path)
	}

	return topo, nil
}

func fullWayMask(ways int) uint64 {
	if ways >= maxCacheWays {
		return ^uint64(0)
	}
	return (uint64(1) << uint(ways)) - 1
}

func formatMaskHex(mask uint64) string {
	return fmt.Sprintf("0x%X", mask)
}

func isContiguousMask(mask uint64) bool {
	if mask == 0 {
		return false
	}
	shifted := mask >> uint(bits.TrailingZeros64(mask))
	return shifted&(shifted+1) == 0
}

func parseStrictUint(s string) (int, error) {
	if s == "" {
		return 0, fmt.Errorf("empty integer")
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, fmt.Errorf("invalid unsigned integer %q", s)
		}
	}
	v, err := strconv.Atoi(s)
	if err != nil || v < 0 {
		return 0, fmt.Errorf("invalid unsigned integer %q", s)
	}
	return v, nil
}

func parseHexMask(s string) (uint64, error) {
	if len(s) < 3 || (s[:2] != "0x" && s[:2] != "0X") {
		return 0, fmt.Errorf("mask %q must be 0x-prefixed hex", s)
	}
	hexPart := s[2:]
	for i := 0; i < len(hexPart); i++ {
		c := hexPart[i]
		isDigit := c >= '0' && c <= '9'
		isLower := c >= 'a' && c <= 'f'
		isUpper := c >= 'A' && c <= 'F'
		if !isDigit && !isLower && !isUpper {
			return 0, fmt.Errorf("mask %q contains invalid hex character %q", s, c)
		}
	}
	v, err := strconv.ParseUint(hexPart, 16, 64)
	if err != nil {
		return 0, fmt.Errorf("invalid hex mask %q: %w", s, err)
	}
	return v, nil
}

func parseCPUSet(s string) ([]int, error) {
	if s == "" {
		return nil, fmt.Errorf("empty cpuset")
	}
	seen := make(map[int]struct{})
	var cpus []int

	parts := strings.Split(s, ",")
	for _, part := range parts {
		if part == "" {
			return nil, fmt.Errorf("malformed cpuset %q: empty entry", s)
		}
		if strings.Contains(part, "-") {
			bounds := strings.Split(part, "-")
			if len(bounds) != 2 {
				return nil, fmt.Errorf("malformed cpuset range %q", part)
			}
			start, err := parseStrictUint(bounds[0])
			if err != nil {
				return nil, fmt.Errorf("malformed cpuset range %q: %w", part, err)
			}
			end, err := parseStrictUint(bounds[1])
			if err != nil {
				return nil, fmt.Errorf("malformed cpuset range %q: %w", part, err)
			}
			if end < start {
				return nil, fmt.Errorf("malformed cpuset range %q: end < start", part)
			}
			for cpu := start; cpu <= end; cpu++ {
				if _, ok := seen[cpu]; !ok {
					seen[cpu] = struct{}{}
					cpus = append(cpus, cpu)
				}
			}
		} else {
			cpu, err := parseStrictUint(part)
			if err != nil {
				return nil, fmt.Errorf("malformed cpuset entry %q: %w", part, err)
			}
			if _, ok := seen[cpu]; !ok {
				seen[cpu] = struct{}{}
				cpus = append(cpus, cpu)
			}
		}
	}

	if len(cpus) == 0 {
		return nil, fmt.Errorf("empty cpuset")
	}
	return cpus, nil
}
