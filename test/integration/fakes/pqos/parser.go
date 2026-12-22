package main

import (
	"fmt"
	"strings"
)

type allocClassOp struct {
	CacheID string
	CosID   int
	Mask    uint64
}

type allocAssocOp struct {
	CosID int
	CPUs  []int
}

type parsedCommand struct {
	Iface      string
	AllocClass *allocClassOp
	AllocAssoc *allocAssocOp
	ResetAll   bool
}

func parseArgs(args []string) (*parsedCommand, error) {
	if len(args) == 0 {
		return nil, fmt.Errorf("no arguments provided")
	}

	cmd := &parsedCommand{}
	var seenIface bool

	for _, arg := range args {
		switch {
		case arg == "--alloc-reset" || arg == "-R":
			if cmd.ResetAll {
				return nil, fmt.Errorf("duplicate reset flag %q", arg)
			}
			cmd.ResetAll = true

		case strings.HasPrefix(arg, "--iface="):
			if seenIface {
				return nil, fmt.Errorf("duplicate --iface flag")
			}
			iface := strings.TrimPrefix(arg, "--iface=")
			if iface != "os" && iface != "msr" {
				return nil, fmt.Errorf("invalid --iface value %q (expected os or msr)", iface)
			}
			cmd.Iface = iface
			seenIface = true

		case strings.HasPrefix(arg, "--alloc-class="):
			if cmd.AllocClass != nil {
				return nil, fmt.Errorf("duplicate --alloc-class flag")
			}
			op, err := parseAllocClass(strings.TrimPrefix(arg, "--alloc-class="))
			if err != nil {
				return nil, fmt.Errorf("invalid --alloc-class argument: %w", err)
			}
			cmd.AllocClass = op

		case strings.HasPrefix(arg, "--alloc-assoc="):
			if cmd.AllocAssoc != nil {
				return nil, fmt.Errorf("duplicate --alloc-assoc flag")
			}
			op, err := parseAllocAssoc(strings.TrimPrefix(arg, "--alloc-assoc="))
			if err != nil {
				return nil, fmt.Errorf("invalid --alloc-assoc argument: %w", err)
			}
			cmd.AllocAssoc = op

		default:
			return nil, fmt.Errorf("unknown or malformed argument %q", arg)
		}
	}

	if cmd.Iface == "" {
		cmd.Iface = "os"
	}

	if cmd.ResetAll {
		if cmd.AllocClass != nil || cmd.AllocAssoc != nil {
			return nil, fmt.Errorf("--alloc-reset/-R cannot be combined with --alloc-class or --alloc-assoc")
		}
		return cmd, nil
	}

	if cmd.AllocClass == nil && cmd.AllocAssoc == nil {
		return nil, fmt.Errorf("missing operation flag (--alloc-class, --alloc-assoc, or --alloc-reset)")
	}

	return cmd, nil
}

func parseAllocClass(val string) (*allocClassOp, error) {
	if !strings.HasPrefix(val, "llc@") {
		return nil, fmt.Errorf("expected llc@<cache>:<cos>=<mask>, got %q", val)
	}
	rest := strings.TrimPrefix(val, "llc@")
	cachePart, cosMaskPart, ok := strings.Cut(rest, ":")
	if !ok || cachePart == "" || strings.Contains(cosMaskPart, ":") {
		return nil, fmt.Errorf("expected llc@<cache>:<cos>=<mask>, got %q", val)
	}
	cosStr, maskStr, ok := strings.Cut(cosMaskPart, "=")
	if !ok || cosStr == "" || maskStr == "" || strings.Contains(maskStr, "=") {
		return nil, fmt.Errorf("expected llc@<cache>:<cos>=<mask>, got %q", val)
	}
	cosID, err := parseStrictUint(cosStr)
	if err != nil {
		return nil, fmt.Errorf("invalid cos id %q: %w", cosStr, err)
	}
	mask, err := parseHexMask(maskStr)
	if err != nil {
		return nil, err
	}
	return &allocClassOp{
		CacheID: cachePart,
		CosID:   cosID,
		Mask:    mask,
	}, nil
}

func parseAllocAssoc(val string) (*allocAssocOp, error) {
	if !strings.HasPrefix(val, "core:") {
		return nil, fmt.Errorf("expected core:<cos>=<cpuset>, got %q", val)
	}
	rest := strings.TrimPrefix(val, "core:")
	cosStr, cpusetStr, ok := strings.Cut(rest, "=")
	if !ok || cosStr == "" || cpusetStr == "" || strings.Contains(cpusetStr, "=") {
		return nil, fmt.Errorf("expected core:<cos>=<cpuset>, got %q", val)
	}
	cosID, err := parseStrictUint(cosStr)
	if err != nil {
		return nil, fmt.Errorf("invalid cos id %q: %w", cosStr, err)
	}
	cpus, err := parseCPUSet(cpusetStr)
	if err != nil {
		return nil, err
	}
	return &allocAssocOp{
		CosID: cosID,
		CPUs:  cpus,
	}, nil
}

func validateCommand(cmd *parsedCommand, topo *topology) error {
	if cmd.AllocClass != nil {
		cache, ok := topo.L3Caches[cmd.AllocClass.CacheID]
		if !ok {
			return fmt.Errorf("unknown L3 cache id %q", cmd.AllocClass.CacheID)
		}
		if cmd.AllocClass.CosID < 0 || cmd.AllocClass.CosID >= topo.MaxClos {
			return fmt.Errorf("cos id %d out of range [0, %d)", cmd.AllocClass.CosID, topo.MaxClos)
		}
		if cmd.AllocClass.Mask == 0 {
			return fmt.Errorf("cache way mask must be non-zero")
		}
		maxMask := fullWayMask(cache.Ways)
		if cmd.AllocClass.Mask&^maxMask != 0 {
			return fmt.Errorf("cache way mask %s exceeds %d configured L3 ways (max %s)", formatMaskHex(cmd.AllocClass.Mask), cache.Ways, formatMaskHex(maxMask))
		}
		if !isContiguousMask(cmd.AllocClass.Mask) {
			return fmt.Errorf("cache way mask %s is not contiguous", formatMaskHex(cmd.AllocClass.Mask))
		}
	}

	if cmd.AllocAssoc != nil {
		if cmd.AllocAssoc.CosID < 0 || cmd.AllocAssoc.CosID >= topo.MaxClos {
			return fmt.Errorf("cos id %d out of range [0, %d)", cmd.AllocAssoc.CosID, topo.MaxClos)
		}
		if len(topo.KnownCores) > 0 {
			for _, cpu := range cmd.AllocAssoc.CPUs {
				if _, ok := topo.KnownCores[cpu]; !ok {
					return fmt.Errorf("cpu %d not present in host topology", cpu)
				}
			}
		}
		if cmd.AllocClass != nil {
			cache := topo.L3Caches[cmd.AllocClass.CacheID]
			if len(cache.Cores) > 0 {
				for _, cpu := range cmd.AllocAssoc.CPUs {
					if _, ok := cache.Cores[cpu]; !ok {
						return fmt.Errorf("cpu %d not associated with L3 cache %q", cpu, cache.ID)
					}
				}
			}
		}
	}

	return nil
}
