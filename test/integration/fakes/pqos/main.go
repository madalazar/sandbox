package main

import (
	"fmt"
	"os"
	"strconv"
)

const (
	// EnvTopologyPath is the environment variable overriding the host topology JSON file path.
	EnvTopologyPath = "FAKE_PQOS_TOPOLOGY"
	// EnvStatePath is the environment variable overriding the persisted fake pqos state file path.
	EnvStatePath = "FAKE_PQOS_STATE"
	// DefaultTopologyPath is the default path to the host topology JSON file inside compose-node.
	DefaultTopologyPath = "/etc/margo-it/host-topology.json"
	// DefaultStatePath is the default path to the persisted fake pqos state JSON file.
	DefaultStatePath = "/var/lib/fake-pqos/state.json"
)

// Config configures the fake pqos execution paths.
type Config struct {
	TopologyPath string
	StatePath    string
}

func configFromEnv() Config {
	topo := os.Getenv(EnvTopologyPath)
	if topo == "" {
		topo = DefaultTopologyPath
	}
	state := os.Getenv(EnvStatePath)
	if state == "" {
		state = DefaultStatePath
	}
	return Config{
		TopologyPath: topo,
		StatePath:    state,
	}
}

// Run executes the fake pqos CLI with the provided arguments and configuration.
func Run(args []string, cfg Config) error {
	if cfg.TopologyPath == "" {
		cfg.TopologyPath = DefaultTopologyPath
	}
	if cfg.StatePath == "" {
		cfg.StatePath = DefaultStatePath
	}

	cmd, err := parseArgs(args)
	if err != nil {
		return err
	}

	topo, err := loadTopology(cfg.TopologyPath)
	if err != nil {
		return err
	}

	if err := validateCommand(cmd, topo); err != nil {
		return err
	}

	return updateState(cfg.StatePath, topo, func(st *State) error {
		if cmd.ResetAll {
			*st = *defaultState(topo, cmd.Iface)
			return nil
		}
		st.Iface = cmd.Iface
		if cmd.AllocClass != nil {
			cacheClasses := st.Classes[cmd.AllocClass.CacheID]
			if cacheClasses == nil {
				cacheClasses = make(map[string]string)
				st.Classes[cmd.AllocClass.CacheID] = cacheClasses
			}
			cacheClasses[strconv.Itoa(cmd.AllocClass.CosID)] = formatMaskHex(cmd.AllocClass.Mask)
		}
		if cmd.AllocAssoc != nil {
			for _, cpu := range cmd.AllocAssoc.CPUs {
				st.CoreAssoc[strconv.Itoa(cpu)] = cmd.AllocAssoc.CosID
			}
		}
		return nil
	})
}

func main() {
	if err := Run(os.Args[1:], configFromEnv()); err != nil {
		fmt.Fprintf(os.Stderr, "fake-pqos: %v\n", err)
		os.Exit(1)
	}
}
