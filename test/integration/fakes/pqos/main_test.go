package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

const ci4CPUTopologyJSON = `{
  "schemaVersion": "v1",
  "generatedAt": "2026-06-08T19:13:10Z",
  "pqos_interface": "os",
  "max_clos": 4,
  "cores": [
    { "id": 0, "class": "performance", "type": "reserved" },
    { "id": 1, "class": "performance", "type": "shared" },
    { "id": 2, "class": "performance", "type": "isolated" },
    { "id": 3, "class": "performance", "type": "isolated" }
  ],
  "caches": [
    {
      "level": "L3",
      "id": "0",
      "size_kb": 8192,
      "ways": 8,
      "way_size_kb": 1024,
      "cores": "0-3"
    }
  ]
}`

func writeTestTopology(t *testing.T, content string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "host-topology.json")
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatalf("write topology: %v", err)
	}
	return path
}

func readTestState(t *testing.T, path string) State {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read state %s: %v", path, err)
	}
	var st State
	if err := json.Unmarshal(data, &st); err != nil {
		t.Fatalf("unmarshal state %s: %v", path, err)
	}
	return st
}

func TestRunApplyPersistsClassMaskAndCoreAssoc(t *testing.T) {
	topoPath := writeTestTopology(t, ci4CPUTopologyJSON)
	statePath := filepath.Join(t.TempDir(), "nested", "state.json")

	err := Run(
		[]string{"--iface=os", "--alloc-class=llc@0:1=0x3", "--alloc-assoc=core:1=2-3"},
		Config{TopologyPath: topoPath, StatePath: statePath},
	)
	if err != nil {
		t.Fatalf("Run failed: %v", err)
	}

	st := readTestState(t, statePath)
	if st.Iface != "os" {
		t.Fatalf("iface = %q, want %q", st.Iface, "os")
	}
	if got := st.Classes["0"]["1"]; got != "0x3" {
		t.Fatalf("classes[0][1] = %q, want %q", got, "0x3")
	}
	if got := st.Classes["0"]["0"]; got != "0xFF" {
		t.Fatalf("classes[0][0] = %q, want %q", got, "0xFF")
	}
	if got := st.CoreAssoc["2"]; got != 1 {
		t.Fatalf("core_assoc[2] = %d, want 1", got)
	}
	if got := st.CoreAssoc["3"]; got != 1 {
		t.Fatalf("core_assoc[3] = %d, want 1", got)
	}
	if got := st.CoreAssoc["0"]; got != 0 {
		t.Fatalf("core_assoc[0] = %d, want 0", got)
	}
	if got := st.CoreAssoc["1"]; got != 0 {
		t.Fatalf("core_assoc[1] = %d, want 0", got)
	}
}

func TestRunResetAndStatePersistenceFlows(t *testing.T) {
	t.Run("agent BuildResetArgs with cpuset restores default state", func(t *testing.T) {
		topoPath := writeTestTopology(t, ci4CPUTopologyJSON)
		statePath := filepath.Join(t.TempDir(), "state.json")
		cfg := Config{TopologyPath: topoPath, StatePath: statePath}

		if err := Run([]string{"--iface=os", "--alloc-class=llc@0:1=0x3", "--alloc-assoc=core:1=2"}, cfg); err != nil {
			t.Fatalf("apply failed: %v", err)
		}
		if err := Run([]string{"--iface=os", "--alloc-class=llc@0:1=0xFF", "--alloc-assoc=core:0=2"}, cfg); err != nil {
			t.Fatalf("reset failed: %v", err)
		}

		st := readTestState(t, statePath)
		for cos := range st.Classes["0"] {
			if st.Classes["0"][cos] != "0xFF" {
				t.Fatalf("classes[0][%s] = %q, want 0xFF", cos, st.Classes["0"][cos])
			}
		}
		for cpu, cos := range st.CoreAssoc {
			if cos != 0 {
				t.Fatalf("core_assoc[%s] = %d, want 0", cpu, cos)
			}
		}
	})

	t.Run("agent BuildResetArgs without cpuset resets mask only", func(t *testing.T) {
		topoPath := writeTestTopology(t, ci4CPUTopologyJSON)
		statePath := filepath.Join(t.TempDir(), "state.json")
		cfg := Config{TopologyPath: topoPath, StatePath: statePath}

		if err := Run([]string{"--iface=msr", "--alloc-class=llc@0:2=0xF0", "--alloc-assoc=core:2=3"}, cfg); err != nil {
			t.Fatalf("apply failed: %v", err)
		}
		if err := Run([]string{"--iface=msr", "--alloc-class=llc@0:2=0xff"}, cfg); err != nil {
			t.Fatalf("reset without cpuset failed: %v", err)
		}

		st := readTestState(t, statePath)
		if st.Iface != "msr" {
			t.Fatalf("iface = %q, want msr", st.Iface)
		}
		if got := st.Classes["0"]["2"]; got != "0xFF" {
			t.Fatalf("classes[0][2] = %q, want 0xFF", got)
		}
		if got := st.CoreAssoc["3"]; got != 2 {
			t.Fatalf("core_assoc[3] = %d, want 2 (unchanged when --alloc-assoc omitted)", got)
		}
	})

	t.Run("multi-invocation persistence preserves unrelated COS allocations", func(t *testing.T) {
		topoPath := writeTestTopology(t, ci4CPUTopologyJSON)
		statePath := filepath.Join(t.TempDir(), "state.json")
		cfg := Config{TopologyPath: topoPath, StatePath: statePath}

		if err := Run([]string{"--iface=os", "--alloc-class=llc@0:1=0x3", "--alloc-assoc=core:1=2"}, cfg); err != nil {
			t.Fatalf("apply cos 1 failed: %v", err)
		}
		if err := Run([]string{"--iface=os", "--alloc-class=llc@0:2=0xC", "--alloc-assoc=core:2=3"}, cfg); err != nil {
			t.Fatalf("apply cos 2 failed: %v", err)
		}
		if err := Run([]string{"--iface=os", "--alloc-class=llc@0:1=0xFF", "--alloc-assoc=core:0=2"}, cfg); err != nil {
			t.Fatalf("release cos 1 failed: %v", err)
		}

		st := readTestState(t, statePath)
		if got := st.Classes["0"]["1"]; got != "0xFF" {
			t.Fatalf("classes[0][1] = %q, want 0xFF", got)
		}
		if got := st.CoreAssoc["2"]; got != 0 {
			t.Fatalf("core_assoc[2] = %d, want 0", got)
		}
		if got := st.Classes["0"]["2"]; got != "0xC" {
			t.Fatalf("classes[0][2] = %q, want 0xC", got)
		}
		if got := st.CoreAssoc["3"]; got != 2 {
			t.Fatalf("core_assoc[3] = %d, want 2", got)
		}
	})

	for _, resetArgs := range [][]string{
		{"--iface=os", "--alloc-reset"},
		{"--alloc-reset"},
		{"--iface=msr", "-R"},
		{"-R"},
	} {
		t.Run("full reset via "+resetArgs[len(resetArgs)-1], func(t *testing.T) {
			topoPath := writeTestTopology(t, ci4CPUTopologyJSON)
			statePath := filepath.Join(t.TempDir(), "state.json")
			cfg := Config{TopologyPath: topoPath, StatePath: statePath}

			if err := Run([]string{"--iface=os", "--alloc-class=llc@0:1=0x3", "--alloc-assoc=core:1=2"}, cfg); err != nil {
				t.Fatalf("apply cos 1 failed: %v", err)
			}
			if err := Run([]string{"--iface=os", "--alloc-class=llc@0:2=0xC", "--alloc-assoc=core:2=3"}, cfg); err != nil {
				t.Fatalf("apply cos 2 failed: %v", err)
			}
			if err := Run(resetArgs, cfg); err != nil {
				t.Fatalf("full reset %v failed: %v", resetArgs, err)
			}

			st := readTestState(t, statePath)
			for cos := range st.Classes["0"] {
				if st.Classes["0"][cos] != "0xFF" {
					t.Fatalf("classes[0][%s] = %q, want 0xFF", cos, st.Classes["0"][cos])
				}
			}
			for cpu, cos := range st.CoreAssoc {
				if cos != 0 {
					t.Fatalf("core_assoc[%s] = %d, want 0", cpu, cos)
				}
			}
		})
	}
}

func TestRunValidMasksAndMultiCacheTopologies(t *testing.T) {
	t.Run("table of valid contiguous masks and cpusets on ci-4cpu", func(t *testing.T) {
		cases := []struct {
			name      string
			args      []string
			wantCos   string
			wantMask  string
			wantCores map[string]int
		}{
			{
				name:      "single lowest way",
				args:      []string{"--iface=os", "--alloc-class=llc@0:1=0x1", "--alloc-assoc=core:1=2"},
				wantCos:   "1",
				wantMask:  "0x1",
				wantCores: map[string]int{"2": 1},
			},
			{
				name:      "single highest way on 8-way cache",
				args:      []string{"--iface=os", "--alloc-class=llc@0:1=0x80", "--alloc-assoc=core:1=3"},
				wantCos:   "1",
				wantMask:  "0x80",
				wantCores: map[string]int{"3": 1},
			},
			{
				name:      "middle contiguous ways normalized to uppercase",
				args:      []string{"--iface=os", "--alloc-class=llc@0:2=0x0e", "--alloc-assoc=core:2=2,3"},
				wantCos:   "2",
				wantMask:  "0xE",
				wantCores: map[string]int{"2": 2, "3": 2},
			},
			{
				name:      "highest usable cos (max_clos - 1) and full mask",
				args:      []string{"--iface=msr", "--alloc-class=llc@0:3=0xFF", "--alloc-assoc=core:3=0,2-3"},
				wantCos:   "3",
				wantMask:  "0xFF",
				wantCores: map[string]int{"0": 3, "2": 3, "3": 3},
			},
			{
				name:      "cos 0 class update",
				args:      []string{"--iface=os", "--alloc-class=llc@0:0=0xF"},
				wantCos:   "0",
				wantMask:  "0xF",
				wantCores: map[string]int{},
			},
		}

		for _, tc := range cases {
			t.Run(tc.name, func(t *testing.T) {
				topoPath := writeTestTopology(t, ci4CPUTopologyJSON)
				statePath := filepath.Join(t.TempDir(), "state.json")

				if err := Run(tc.args, Config{TopologyPath: topoPath, StatePath: statePath}); err != nil {
					t.Fatalf("Run(%v) unexpected error: %v", tc.args, err)
				}
				st := readTestState(t, statePath)
				if got := st.Classes["0"][tc.wantCos]; got != tc.wantMask {
					t.Fatalf("classes[0][%s] = %q, want %q", tc.wantCos, got, tc.wantMask)
				}
				for cpu, want := range tc.wantCores {
					if got := st.CoreAssoc[cpu]; got != want {
						t.Fatalf("core_assoc[%s] = %d, want %d", cpu, got, want)
					}
				}
			})
		}
	})

	t.Run("64-way cache full mask boundary", func(t *testing.T) {
		topo64 := `{
			"schemaVersion": "v1",
			"max_clos": 2,
			"caches": [
				{ "level": "L3", "id": "0", "size_kb": 65536, "ways": 64, "way_size_kb": 1024, "cores": "0-1" }
			]
		}`
		topoPath := writeTestTopology(t, topo64)
		statePath := filepath.Join(t.TempDir(), "state.json")

		err := Run(
			[]string{"--iface=os", "--alloc-class=llc@0:1=0xFFFFFFFFFFFFFFFF", "--alloc-assoc=core:1=1"},
			Config{TopologyPath: topoPath, StatePath: statePath},
		)
		if err != nil {
			t.Fatalf("64-way full mask failed: %v", err)
		}
		st := readTestState(t, statePath)
		if got := st.Classes["0"]["1"]; got != "0xFFFFFFFFFFFFFFFF" {
			t.Fatalf("classes[0][1] = %q, want 0xFFFFFFFFFFFFFFFF", got)
		}
	})

	t.Run("multi-cache topology rejects core from other L3 domain", func(t *testing.T) {
		multiTopo := `{
			"schemaVersion": "v1",
			"max_clos": 4,
			"caches": [
				{ "level": "L2", "id": "0", "size_kb": 512, "ways": 8, "way_size_kb": 64, "cores": "0" },
				{ "level": "L3", "id": "0", "size_kb": 8192, "ways": 8, "way_size_kb": 1024, "cores": "0-3" },
				{ "level": "L3", "id": "1", "size_kb": 8192, "ways": 8, "way_size_kb": 1024, "cores": "4-7" }
			]
		}`
		topoPath := writeTestTopology(t, multiTopo)
		statePath := filepath.Join(t.TempDir(), "state.json")

		// Valid on cache 1 with core 5
		if err := Run(
			[]string{"--iface=os", "--alloc-class=llc@1:1=0xF", "--alloc-assoc=core:1=5"},
			Config{TopologyPath: topoPath, StatePath: statePath},
		); err != nil {
			t.Fatalf("valid cache 1 apply failed: %v", err)
		}

		// Invalid: cache 0 with core 5 (which belongs to cache 1)
		err := Run(
			[]string{"--iface=os", "--alloc-class=llc@0:1=0x3", "--alloc-assoc=core:1=5"},
			Config{TopologyPath: topoPath, StatePath: statePath},
		)
		if err == nil {
			t.Fatal("expected error associating core 5 with cache 0, got nil")
		}
		if wantErr := "not associated with L3 cache"; !strings.Contains(err.Error(), wantErr) {
			t.Fatalf("error = %q, want substring %q", err.Error(), wantErr)
		}
	})
}

func TestRunRejectsInvalidMasksCosAndArguments(t *testing.T) {
	cases := []struct {
		name    string
		args    []string
		wantErr string
	}{
		// Invalid masks
		{name: "zero mask 0x0", args: []string{"--iface=os", "--alloc-class=llc@0:1=0x0"}, wantErr: "must be non-zero"},
		{name: "zero mask 0x00", args: []string{"--iface=os", "--alloc-class=llc@0:1=0x00"}, wantErr: "must be non-zero"},
		{name: "non-contiguous mask 0x5", args: []string{"--iface=os", "--alloc-class=llc@0:1=0x5"}, wantErr: "is not contiguous"},
		{name: "non-contiguous mask 0x9", args: []string{"--iface=os", "--alloc-class=llc@0:1=0x9"}, wantErr: "is not contiguous"},
		{name: "non-contiguous mask 0xA", args: []string{"--iface=os", "--alloc-class=llc@0:1=0xA"}, wantErr: "is not contiguous"},
		{name: "non-contiguous mask 0x81", args: []string{"--iface=os", "--alloc-class=llc@0:1=0x81"}, wantErr: "is not contiguous"},
		{name: "non-contiguous mask 0xDB", args: []string{"--iface=os", "--alloc-class=llc@0:1=0xDB"}, wantErr: "is not contiguous"},
		{name: "mask exceeds 8 ways (0x100)", args: []string{"--iface=os", "--alloc-class=llc@0:1=0x100"}, wantErr: "exceeds 8 configured L3 ways"},
		{name: "mask exceeds 8 ways (0x1FF)", args: []string{"--iface=os", "--alloc-class=llc@0:1=0x1FF"}, wantErr: "exceeds 8 configured L3 ways"},
		{name: "mask exceeds 8 ways (0xFFF)", args: []string{"--iface=os", "--alloc-class=llc@0:1=0xFFF"}, wantErr: "exceeds 8 configured L3 ways"},
		{name: "mask overflows uint64", args: []string{"--iface=os", "--alloc-class=llc@0:1=0x10000000000000000"}, wantErr: "invalid hex mask"},
		{name: "mask missing 0x prefix", args: []string{"--iface=os", "--alloc-class=llc@0:1=FF"}, wantErr: "must be 0x-prefixed hex"},
		{name: "mask empty after 0x", args: []string{"--iface=os", "--alloc-class=llc@0:1=0x"}, wantErr: "must be 0x-prefixed hex"},
		{name: "mask with invalid hex char", args: []string{"--iface=os", "--alloc-class=llc@0:1=0x3G"}, wantErr: "contains invalid hex character"},
		{name: "mask with underscore", args: []string{"--iface=os", "--alloc-class=llc@0:1=0x0_3"}, wantErr: "contains invalid hex character"},

		// Invalid COS & cache ID & CPU bounds
		{name: "unknown cache id", args: []string{"--iface=os", "--alloc-class=llc@99:1=0x3"}, wantErr: "unknown L3 cache id"},
		{name: "cos equals max_clos in alloc-class", args: []string{"--iface=os", "--alloc-class=llc@0:4=0x3"}, wantErr: "out of range [0, 4)"},
		{name: "cos exceeds max_clos in alloc-class", args: []string{"--iface=os", "--alloc-class=llc@0:10=0x3"}, wantErr: "out of range [0, 4)"},
		{name: "cos equals max_clos in alloc-assoc", args: []string{"--iface=os", "--alloc-assoc=core:4=2"}, wantErr: "out of range [0, 4)"},
		{name: "negative cos in alloc-class", args: []string{"--iface=os", "--alloc-class=llc@0:-1=0x3"}, wantErr: "invalid cos id"},
		{name: "negative cos in alloc-assoc", args: []string{"--iface=os", "--alloc-assoc=core:-1=2"}, wantErr: "invalid cos id"},
		{name: "cpu not in host topology", args: []string{"--iface=os", "--alloc-assoc=core:1=9"}, wantErr: "not present in host topology"},

		// Invalid or unknown CLI arguments
		{name: "no args", args: nil, wantErr: "no arguments provided"},
		{name: "only iface without operation", args: []string{"--iface=os"}, wantErr: "missing operation flag"},
		{name: "unknown long flag", args: []string{"--iface=os", "--unknown=1"}, wantErr: "unknown or malformed argument"},
		{name: "unknown short flag", args: []string{"-x"}, wantErr: "unknown or malformed argument"},
		{name: "positional argument", args: []string{"apply"}, wantErr: "unknown or malformed argument"},
		{name: "empty argument", args: []string{""}, wantErr: "unknown or malformed argument"},
		{name: "invalid iface value", args: []string{"--iface=bad", "--alloc-class=llc@0:1=0x3"}, wantErr: "invalid --iface value"},
		{name: "empty iface value", args: []string{"--iface=", "--alloc-class=llc@0:1=0x3"}, wantErr: "invalid --iface value"},
		{name: "iface without equals", args: []string{"--iface", "os", "--alloc-class=llc@0:1=0x3"}, wantErr: "unknown or malformed argument"},
		{name: "duplicate iface", args: []string{"--iface=os", "--iface=msr", "--alloc-class=llc@0:1=0x3"}, wantErr: "duplicate --iface flag"},
		{name: "duplicate alloc-class", args: []string{"--alloc-class=llc@0:1=0x3", "--alloc-class=llc@0:2=0xC"}, wantErr: "duplicate --alloc-class flag"},
		{name: "duplicate alloc-assoc", args: []string{"--alloc-assoc=core:1=2", "--alloc-assoc=core:2=3"}, wantErr: "duplicate --alloc-assoc flag"},
		{name: "duplicate reset flag", args: []string{"--alloc-reset", "-R"}, wantErr: "duplicate reset flag"},
		{name: "reset combined with alloc-class", args: []string{"--alloc-reset", "--alloc-class=llc@0:1=0x3"}, wantErr: "cannot be combined"},
		{name: "reset combined with alloc-assoc", args: []string{"-R", "--alloc-assoc=core:1=2"}, wantErr: "cannot be combined"},

		// Malformed --alloc-class syntax
		{name: "alloc-class missing llc@ prefix", args: []string{"--alloc-class=0:1=0x3"}, wantErr: "expected llc@<cache>:<cos>=<mask>"},
		{name: "alloc-class empty cache id", args: []string{"--alloc-class=llc@:1=0x3"}, wantErr: "expected llc@<cache>:<cos>=<mask>"},
		{name: "alloc-class missing colon", args: []string{"--alloc-class=llc@01=0x3"}, wantErr: "expected llc@<cache>:<cos>=<mask>"},
		{name: "alloc-class extra colon", args: []string{"--alloc-class=llc@0:1:2=0x3"}, wantErr: "expected llc@<cache>:<cos>=<mask>"},
		{name: "alloc-class missing equals", args: []string{"--alloc-class=llc@0:1"}, wantErr: "expected llc@<cache>:<cos>=<mask>"},
		{name: "alloc-class extra equals", args: []string{"--alloc-class=llc@0:1=0x3=0x4"}, wantErr: "expected llc@<cache>:<cos>=<mask>"},
		{name: "alloc-class non-numeric cos", args: []string{"--alloc-class=llc@0:abc=0x3"}, wantErr: "invalid cos id"},

		// Malformed --alloc-assoc syntax
		{name: "alloc-assoc missing core: prefix", args: []string{"--alloc-assoc=1=2"}, wantErr: "expected core:<cos>=<cpuset>"},
		{name: "alloc-assoc missing equals", args: []string{"--alloc-assoc=core:1"}, wantErr: "expected core:<cos>=<cpuset>"},
		{name: "alloc-assoc extra equals", args: []string{"--alloc-assoc=core:1=2=3"}, wantErr: "expected core:<cos>=<cpuset>"},
		{name: "alloc-assoc empty cpuset", args: []string{"--alloc-assoc=core:1="}, wantErr: "expected core:<cos>=<cpuset>"},
		{name: "alloc-assoc trailing comma", args: []string{"--alloc-assoc=core:1=2,"}, wantErr: "empty entry"},
		{name: "alloc-assoc leading comma", args: []string{"--alloc-assoc=core:1=,2"}, wantErr: "empty entry"},
		{name: "alloc-assoc reversed range", args: []string{"--alloc-assoc=core:1=3-2"}, wantErr: "end < start"},
		{name: "alloc-assoc triple range", args: []string{"--alloc-assoc=core:1=1-2-3"}, wantErr: "malformed cpuset range"},
		{name: "alloc-assoc non-numeric cpu", args: []string{"--alloc-assoc=core:1=a"}, wantErr: "malformed cpuset entry"},
	}

	topoPath := writeTestTopology(t, ci4CPUTopologyJSON)

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			statePath := filepath.Join(t.TempDir(), "state.json")

			err := Run(tc.args, Config{TopologyPath: topoPath, StatePath: statePath})
			if err == nil {
				t.Fatalf("Run(%v) expected error containing %q, got nil", tc.args, tc.wantErr)
			}
			if !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("Run(%v) error = %q, want substring %q", tc.args, err.Error(), tc.wantErr)
			}
			if _, statErr := os.Stat(statePath); !os.IsNotExist(statErr) {
				t.Fatalf("state file %s should not be created on rejected command", statePath)
			}
		})
	}
}

func TestRunRejectsInvalidTopology(t *testing.T) {
	cases := []struct {
		name     string
		topology string
		missing  bool
		wantErr  string
	}{
		{name: "missing topology file", missing: true, wantErr: "read topology"},
		{name: "corrupt json", topology: `{not json`, wantErr: "parse topology"},
		{name: "zero max_clos", topology: `{"max_clos": 0, "caches": [{"level": "L3", "id": "0", "ways": 8}]}`, wantErr: "max_clos must be > 0"},
		{name: "no L3 caches", topology: `{"max_clos": 4, "caches": [{"level": "L2", "id": "0", "ways": 8}]}`, wantErr: "no L3 caches configured"},
		{name: "zero ways", topology: `{"max_clos": 4, "caches": [{"level": "L3", "id": "0", "ways": 0}]}`, wantErr: "ways must be in [1,64]"},
		{name: "ways > 64", topology: `{"max_clos": 4, "caches": [{"level": "L3", "id": "0", "ways": 65}]}`, wantErr: "ways must be in [1,64]"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			topoPath := filepath.Join(t.TempDir(), "missing-topology.json")
			if !tc.missing {
				topoPath = writeTestTopology(t, tc.topology)
			}
			statePath := filepath.Join(t.TempDir(), "state.json")

			err := Run(
				[]string{"--iface=os", "--alloc-class=llc@0:1=0x3", "--alloc-assoc=core:1=2"},
				Config{TopologyPath: topoPath, StatePath: statePath},
			)
			if err == nil {
				t.Fatalf("expected error containing %q for invalid topology %q, got nil", tc.wantErr, tc.name)
			}
			if !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("invalid topology %q error = %q, want substring %q", tc.name, err.Error(), tc.wantErr)
			}
		})
	}
}

func TestRunRejectedCommandPreservesExistingState(t *testing.T) {
	topoPath := writeTestTopology(t, ci4CPUTopologyJSON)
	statePath := filepath.Join(t.TempDir(), "state.json")
	cfg := Config{TopologyPath: topoPath, StatePath: statePath}

	if err := Run([]string{"--iface=os", "--alloc-class=llc@0:1=0x3", "--alloc-assoc=core:1=2"}, cfg); err != nil {
		t.Fatalf("initial apply failed: %v", err)
	}
	before, err := os.ReadFile(statePath)
	if err != nil {
		t.Fatalf("read initial state: %v", err)
	}

	err = Run([]string{"--iface=os", "--alloc-class=llc@0:1=0x5", "--alloc-assoc=core:1=2"}, cfg)
	if err == nil {
		t.Fatal("expected error for non-contiguous mask 0x5, got nil")
	}
	if wantErr := "is not contiguous"; !strings.Contains(err.Error(), wantErr) {
		t.Fatalf("error = %q, want substring %q", err.Error(), wantErr)
	}

	after, err := os.ReadFile(statePath)
	if err != nil {
		t.Fatalf("read state after failure: %v", err)
	}
	if !bytes.Equal(before, after) {
		t.Fatalf("state file changed after rejected command:\nbefore:\n%s\nafter:\n%s", before, after)
	}
}

func TestRunConcurrentFlockSerialization(t *testing.T) {
	topoJSON := `{
		"schemaVersion": "v1",
		"max_clos": 16,
		"caches": [
			{ "level": "L3", "id": "0", "size_kb": 16384, "ways": 16, "way_size_kb": 1024, "cores": "0-15" }
		]
	}`
	topoPath := writeTestTopology(t, topoJSON)
	statePath := filepath.Join(t.TempDir(), "state.json")
	cfg := Config{TopologyPath: topoPath, StatePath: statePath}

	const workers = 12
	var wg sync.WaitGroup
	errCh := make(chan error, workers)

	for i := 1; i <= workers; i++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			mask := fmt.Sprintf("0x%X", uint64(1)<<uint(id-1))
			args := []string{
				"--iface=os",
				fmt.Sprintf("--alloc-class=llc@0:%d=%s", id, mask),
				fmt.Sprintf("--alloc-assoc=core:%d=%d", id, id),
			}
			if err := Run(args, cfg); err != nil {
				errCh <- fmt.Errorf("worker %d failed: %w", id, err)
			}
		}(i)
	}

	wg.Wait()
	close(errCh)
	for err := range errCh {
		t.Fatal(err)
	}

	st := readTestState(t, statePath)
	for i := 1; i <= workers; i++ {
		wantMask := fmt.Sprintf("0x%X", uint64(1)<<uint(i-1))
		cosKey := strconv.Itoa(i)
		if got := st.Classes["0"][cosKey]; got != wantMask {
			t.Fatalf("lost update for classes[0][%s]: got %q, want %q", cosKey, got, wantMask)
		}
		if got := st.CoreAssoc[cosKey]; got != i {
			t.Fatalf("lost update for core_assoc[%s]: got %d, want %d", cosKey, got, i)
		}
	}
}

func TestRunBlocksOnExternalFlock(t *testing.T) {
	topoPath := writeTestTopology(t, ci4CPUTopologyJSON)
	statePath := filepath.Join(t.TempDir(), "state.json")
	lockPath := statePath + ".lock"

	lockFile, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		t.Fatalf("open lock file: %v", err)
	}
	defer lockFile.Close()

	if err := syscall.Flock(int(lockFile.Fd()), syscall.LOCK_EX); err != nil {
		t.Fatalf("acquire external flock: %v", err)
	}

	done := make(chan error, 1)
	go func() {
		done <- Run(
			[]string{"--iface=os", "--alloc-class=llc@0:1=0x3", "--alloc-assoc=core:1=2"},
			Config{TopologyPath: topoPath, StatePath: statePath},
		)
	}()

	select {
	case err := <-done:
		t.Fatalf("Run completed while external flock was held (err=%v)", err)
	case <-time.After(100 * time.Millisecond):
		// Expected: Run is blocked waiting for flock release.
	}

	if err := syscall.Flock(int(lockFile.Fd()), syscall.LOCK_UN); err != nil {
		t.Fatalf("release external flock: %v", err)
	}

	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run failed after flock release: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Run did not complete after external flock was released")
	}
}

func TestConfigFromEnv(t *testing.T) {
	t.Run("defaults when env unset", func(t *testing.T) {
		t.Setenv(EnvTopologyPath, "")
		t.Setenv(EnvStatePath, "")
		cfg := configFromEnv()
		if cfg.TopologyPath != DefaultTopologyPath {
			t.Fatalf("TopologyPath = %q, want %q", cfg.TopologyPath, DefaultTopologyPath)
		}
		if cfg.StatePath != DefaultStatePath {
			t.Fatalf("StatePath = %q, want %q", cfg.StatePath, DefaultStatePath)
		}
	})

	t.Run("overrides from env", func(t *testing.T) {
		t.Setenv(EnvTopologyPath, "/custom/topo.json")
		t.Setenv(EnvStatePath, "/custom/state.json")
		cfg := configFromEnv()
		if cfg.TopologyPath != "/custom/topo.json" {
			t.Fatalf("TopologyPath = %q, want /custom/topo.json", cfg.TopologyPath)
		}
		if cfg.StatePath != "/custom/state.json" {
			t.Fatalf("StatePath = %q, want /custom/state.json", cfg.StatePath)
		}
	})
}
