package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"strconv"
	"syscall"
)

// State represents the persisted fake pqos COS masks and core-to-COS associations.
type State struct {
	Iface     string                       `json:"iface"`
	Classes   map[string]map[string]string `json:"classes"`
	CoreAssoc map[string]int               `json:"core_assoc"`
}

func defaultState(topo *topology, iface string) *State {
	if iface == "" {
		iface = "os"
	}
	st := &State{
		Iface:     iface,
		Classes:   make(map[string]map[string]string, len(topo.L3Caches)),
		CoreAssoc: make(map[string]int, len(topo.KnownCores)),
	}
	for cacheID, cache := range topo.L3Caches {
		mask := formatMaskHex(fullWayMask(cache.Ways))
		cosMasks := make(map[string]string, topo.MaxClos)
		for cos := 0; cos < topo.MaxClos; cos++ {
			cosMasks[strconv.Itoa(cos)] = mask
		}
		st.Classes[cacheID] = cosMasks
	}
	for cpu := range topo.KnownCores {
		st.CoreAssoc[strconv.Itoa(cpu)] = 0
	}
	return st
}

func updateState(statePath string, topo *topology, mutate func(*State) error) error {
	dir := filepath.Dir(statePath)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("create state directory %q: %w", dir, err)
	}

	lockPath := statePath + ".lock"
	lockFile, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		return fmt.Errorf("open lock file %q: %w", lockPath, err)
	}
	defer lockFile.Close()

	fd := lockFile.Fd()
	if fd > math.MaxInt {
		return fmt.Errorf("lock file descriptor %d exceeds int range", fd)
	}
	lockFD := int(fd)

	if err := syscall.Flock(lockFD, syscall.LOCK_EX); err != nil {
		return fmt.Errorf("acquire flock on %q: %w", lockPath, err)
	}
	defer func() {
		_ = syscall.Flock(lockFD, syscall.LOCK_UN)
	}()

	st, err := loadStateLocked(statePath, topo)
	if err != nil {
		return err
	}

	if err := mutate(st); err != nil {
		return err
	}

	return writeStateAtomicLocked(statePath, st)
}

func loadStateLocked(statePath string, topo *topology) (*State, error) {
	data, err := os.ReadFile(statePath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return defaultState(topo, "os"), nil
		}
		return nil, fmt.Errorf("read state file %q: %w", statePath, err)
	}

	var st State
	if err := json.Unmarshal(data, &st); err != nil {
		return nil, fmt.Errorf("parse state file %q: %w", statePath, err)
	}
	if st.Classes == nil {
		st.Classes = make(map[string]map[string]string)
	}
	if st.CoreAssoc == nil {
		st.CoreAssoc = make(map[string]int)
	}
	return &st, nil
}

func writeStateAtomicLocked(statePath string, st *State) error {
	payload, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal state: %w", err)
	}
	payload = append(payload, '\n')

	dir := filepath.Dir(statePath)
	tmp, err := os.CreateTemp(dir, ".fake-pqos-state-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp state file: %w", err)
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()

	if _, err := tmp.Write(payload); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp state file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp state file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp state file: %w", err)
	}
	if err := os.Chmod(tmpPath, 0o644); err != nil {
		return fmt.Errorf("chmod temp state file: %w", err)
	}
	if err := os.Rename(tmpPath, statePath); err != nil {
		return fmt.Errorf("rename state file into place: %w", err)
	}
	cleanup = false
	return nil
}
