package capacity

import (
	"fmt"
	"maps"
	"math"
	"slices"
	"strings"

	"github.com/margo/sandbox/shared-lib/constraints/common"
	"github.com/margo/sandbox/shared-lib/quantity"
	clModels "github.com/margo/sandbox/standard/generatedCode/wfm/sbi"
)

var (
	_ common.CapacityEligibilityCheckerIface = (*deviceCapabilities)(nil)
	_ capacityHandler                        = cpuHandler{}
	_ capacityHandler                        = cacheHandler{}
	_ capacityHandler                        = memoryHandler{}
	_ capacityHandler                        = storageHandler{}
)

// isolatedCPUEpsilon prevents false rejections caused by IEEE-754 float32 rounding imprecision.
const (
	isolatedCPUEpsilon  float32 = 0.0001
	cacheAllocExclusive         = string(clModels.DeploymentCacheRequirementAllocationExclusive)
	cacheAllocShared            = string(clModels.DeploymentCacheRequirementAllocationShared)
)

type capacityHandler interface {
	checkEligibility(
		dc *deviceCapabilities,
		req, allocated *clModels.CapacityRequirements,
	) (bool, string, error)
}

type handlerEntry struct {
	handler       capacityHandler
	failureReason string
}

// New creates a new CapacityEligibilityCheckerIface backed by
// the provided DeviceCapabilitiesManifest.
func New(i clModels.DeviceCapabilitiesManifest) (common.CapacityEligibilityCheckerIface, error) {
	deviceCPUs, err := mapDeviceCpus(i)
	if err != nil {
		return nil, err
	}

	deviceCaches, err := mapDeviceL3Cache(i)
	if err != nil {
		return nil, err
	}

	return &deviceCapabilities{
		manifest:     i,
		deviceCPUs:   deviceCPUs,
		deviceCaches: deviceCaches,
		handlers: []handlerEntry{
			{handler: cpuHandler{}, failureReason: "cpu requirement not fulfilled"},
			{handler: cacheHandler{}, failureReason: "cache requirement not fulfilled"},
			{handler: memoryHandler{}, failureReason: "mem requirement not fulfilled"},
			{handler: storageHandler{}, failureReason: "storage requirement not fulfilled"},
		},
	}, nil
}

// deviceCapabilities coordinates hardware capacity eligibility checks
// across its registered resource handlers.
type deviceCapabilities struct {
	manifest     clModels.DeviceCapabilitiesManifest
	deviceCPUs   map[string]float32
	deviceCaches l3CacheCapacity
	handlers     []handlerEntry
}

// CheckEligibility validates that a device meets all capacity requirements
// defined in checks (CPU, cache, memory, storage). Returns true if all checks pass,
// along with a human-readable reason string if any check fails.
func (dc *deviceCapabilities) CheckEligibility(
	checks *clModels.CapacityRequirements,
) (bool, string, error) {
	return dc.checkEligibility(checks, nil, false)
}

// CheckEligibilityWithUsage validates that a device meets all capacity requirements
// defined in checks, accounting for resources already claimed by active deployments.
// Returns detailed failure reasons for CPU and cache mismatches.
func (dc *deviceCapabilities) CheckEligibilityWithUsage(
	checks, allocated *clModels.CapacityRequirements,
) (bool, string, error) {
	return dc.checkEligibility(checks, allocated, true)
}

func (dc *deviceCapabilities) checkEligibility(
	checks, allocated *clModels.CapacityRequirements,
	detailed bool,
) (bool, string, error) {
	// No requirements to check — device always qualifies.
	if checks == nil {
		return true, "", nil
	}

	for _, entry := range dc.handlers {
		ok, reason, err := entry.handler.checkEligibility(dc, checks, allocated)
		if err != nil {
			return false, "", err
		}
		if !ok {
			if detailed && reason != "" {
				return false, reason, nil
			}
			return false, entry.failureReason, nil
		}
	}

	return true, "", nil
}

// HasEnoughCpu maps both the device's CPU capabilities and the
// deployment's CPU requirements into map[cpuType]cores, then
// cross-references the required cores against the device's available cores.
func (dc *deviceCapabilities) HasEnoughCpu(reqs []clModels.DeploymentCpuRequirement) bool {
	ok, _, err := dc.CheckEligibility(&clModels.CapacityRequirements{Cpu: &reqs})
	return err == nil && ok
}

// HasEnoughCache maps both the device's cache capabilities and the
// deployment's cache requirements per level and allocation type, then
// cross-references the required bytes against the device's available bytes.
func (dc *deviceCapabilities) HasEnoughCache(cacheReqs *[]clModels.DeploymentCacheRequirement) (bool, error) {
	ok, _, err := dc.CheckEligibility(&clModels.CapacityRequirements{Cache: cacheReqs})
	return ok, err
}

// HasEnoughMemory checks whether the device has at least the required amount of memory
// and supports any requested memory bandwidth allocation strategy.
// A nil requirement is treated as no constraint and always passes.
func (dc *deviceCapabilities) HasEnoughMemory(mem *clModels.DeploymentMemoryRequirement) (bool, error) {
	ok, _, err := dc.CheckEligibility(&clModels.CapacityRequirements{Memory: mem})
	return ok, err
}

// HasEnoughStorage checks whether the device has at least the required amount of storage.
// A nil requirement is treated as no constraint and always passes.
func (dc *deviceCapabilities) HasEnoughStorage(storage *string) (bool, error) {
	ok, _, err := dc.CheckEligibility(&clModels.CapacityRequirements{Storage: storage})
	return ok, err
}

// ValidateCoreCount ensures a core count is finite and positive (> 0).
func ValidateCoreCount(cores float32) error {
	val := float64(cores)
	if math.IsNaN(val) || math.IsInf(val, 0) {
		return fmt.Errorf("core count must be a finite number, got %v", cores)
	}
	if cores <= 0 {
		return fmt.Errorf("core count must be > 0, got %v", cores)
	}
	return nil
}

type cpuHandler struct{}

func (cpuHandler) checkEligibility(
	dc *deviceCapabilities,
	req, allocated *clModels.CapacityRequirements,
) (bool, string, error) {
	if req == nil || req.Cpu == nil || len(*req.Cpu) == 0 {
		return true, "", nil
	}

	allocatedCPUs, err := mapDeploymentCpuRequirements(allocated)
	if err != nil {
		return false, "", fmt.Errorf("invalid allocated isolated cpu cores: %w", err)
	}

	requiredCPUs, err := mapDeploymentCpuRequirements(req)
	if err != nil {
		return false, "", fmt.Errorf("invalid requested cpu cores: %w", err)
	}

	if len(dc.deviceCPUs) == 0 {
		return false, "insufficient cpu cores: device has no cpu capabilities", nil
	}

	isoType := string(clModels.DeviceCapabilitiesManifestPropertiesCpusTypeIsolated)
	for _, reqType := range slices.Sorted(maps.Keys(requiredCPUs)) {
		reqCores := requiredCPUs[reqType]
		if reqCores == 0 {
			continue
		}
		total := dc.deviceCPUs[reqType]
		var allocatedCores float32
		if reqType == isoType {
			allocatedCores = allocatedCPUs[isoType]
		}
		remaining := total - allocatedCores
		if remaining+isolatedCPUEpsilon < reqCores {
			if reqType == isoType {
				return false, fmt.Sprintf(
					"insufficient isolated cpu cores: needs %.1f, device has %.1f total, %.1f already allocated, %.1f remaining",
					reqCores, total, allocatedCores, remaining,
				), nil
			}
			return false, fmt.Sprintf(
				"insufficient cpu cores (type=%q): needs %.1f, device has %.1f total",
				reqType, reqCores, total,
			), nil
		}
	}

	return true, "", nil
}

func mapDeviceCpus(device clModels.DeviceCapabilitiesManifest) (map[string]float32, error) {
	deviceCpus := make(map[string]float32)
	if device.Properties.Cpus == nil {
		return deviceCpus, nil
	}

	for _, cpu := range *device.Properties.Cpus {
		if err := ValidateCoreCount(cpu.Cores); err != nil {
			return nil, fmt.Errorf("invalid device cpu cores %v: %w", cpu.Cores, err)
		}
		// Device CPU entries with omitted Type default to shared cores.
		cpuType := string(clModels.DeviceCapabilitiesManifestPropertiesCpusTypeShared)
		if cpu.Type != nil && *cpu.Type != "" {
			cpuType = string(*cpu.Type)
		}

		deviceCpus[cpuType] += cpu.Cores
	}

	return deviceCpus, nil
}

func mapDeploymentCpuRequirements(capReq *clModels.CapacityRequirements) (map[string]float32, error) {
	requiredCpus := make(map[string]float32)
	if capReq == nil || capReq.Cpu == nil {
		return requiredCpus, nil
	}

	for _, req := range *capReq.Cpu {
		if err := ValidateCoreCount(req.Cores); err != nil {
			return nil, err
		}

		// CPU requirements with omitted Type default to shared cores.
		cpuType := string(clModels.DeviceCapabilitiesManifestPropertiesCpusTypeShared)
		if req.Type != nil && *req.Type != "" {
			cpuType = string(*req.Type)
		}

		requiredCpus[cpuType] += req.Cores
	}

	return requiredCpus, nil
}

type cacheHandler struct{}

func (cacheHandler) checkEligibility(
	dc *deviceCapabilities,
	req *clModels.CapacityRequirements,
	allocated *clModels.CapacityRequirements,
) (bool, string, error) {
	if req == nil || req.Cache == nil || len(*req.Cache) == 0 {
		return true, "", nil
	}

	allocatedCaches, err := mapDeploymentL3CacheRequirements(allocated)
	if err != nil {
		return false, "", fmt.Errorf("invalid allocated l3 cache: %w", err)
	}

	requiredCaches, err := mapDeploymentL3CacheRequirements(req)
	if err != nil {
		return false, "", err
	}

	dev := dc.deviceCaches
	totalExclusive := dev.exclusiveOnlyBytes + dev.flexibleBytes
	totalShared := dev.sharedOnlyBytes + dev.flexibleBytes

	if totalExclusive+dev.sharedOnlyBytes == 0 {
		return false, "deployment requests cache but device has no l3 cache capability", nil
	}

	reqShared, hasShared := requiredCaches[cacheAllocShared]
	reqExclusive, hasExclusive := requiredCaches[cacheAllocExclusive]

	if hasShared && totalShared == 0 {
		return false, fmt.Sprintf("device does not support %q cache allocation on l3", cacheAllocShared), nil
	}
	if hasExclusive && totalExclusive == 0 {
		return false, fmt.Sprintf("device does not support %q cache allocation on l3", cacheAllocExclusive), nil
	}

	allocatedExclusive := allocatedCaches[cacheAllocExclusive]
	availExclusive := totalExclusive - allocatedExclusive
	if reqExclusive > availExclusive {
		return false, fmt.Sprintf(
			"exclusive cache requested %d bytes exceeds available exclusive l3 cache %d bytes (total %d, already allocated %d)",
			reqExclusive, availExclusive, totalExclusive, allocatedExclusive,
		), nil
	}

	spillFromFlexible := max(int64(0), (allocatedExclusive+reqExclusive)-dev.exclusiveOnlyBytes)
	availShared := totalShared - spillFromFlexible
	if reqShared > availShared {
		return false, fmt.Sprintf(
			"shared cache requested %d bytes exceeds total available l3 cache %d bytes",
			reqShared, availShared,
		), nil
	}

	return true, "", nil
}

type l3CacheCapacity struct {
	exclusiveOnlyBytes int64
	sharedOnlyBytes    int64
	flexibleBytes      int64
}

func mapDeviceL3Cache(device clModels.DeviceCapabilitiesManifest) (l3CacheCapacity, error) {
	var cap l3CacheCapacity
	if device.Properties.Cache == nil {
		return cap, nil
	}

	for _, cache := range *device.Properties.Cache {
		if cache.Level != clModels.DeviceCapabilitiesManifestPropertiesCacheLevelL3 {
			continue
		}
		q, err := quantity.Parse(cache.Size)
		if err != nil {
			return l3CacheCapacity{}, fmt.Errorf("invalid device l3 cache size %q: %w", cache.Size, err)
		}

		// Device cache entries with omitted AllocationTypes default to shared.
		hasShared := len(cache.AllocationTypes) == 0
		var hasExclusive bool
		for _, a := range cache.AllocationTypes {
			if strings.EqualFold(string(a), cacheAllocShared) {
				hasShared = true
			}
			if strings.EqualFold(string(a), cacheAllocExclusive) {
				hasExclusive = true
			}
		}

		switch {
		case hasExclusive && hasShared:
			cap.flexibleBytes += q.Bytes()
		case hasExclusive:
			cap.exclusiveOnlyBytes += q.Bytes()
		case hasShared:
			cap.sharedOnlyBytes += q.Bytes()
		}
	}

	return cap, nil
}

func mapDeploymentL3CacheRequirements(capReq *clModels.CapacityRequirements) (map[string]int64, error) {
	requiredCaches := make(map[string]int64)
	if capReq == nil || capReq.Cache == nil {
		return requiredCaches, nil
	}

	for _, cacheReq := range *capReq.Cache {
		if cacheReq.Level != clModels.DeploymentCacheRequirementLevelL3 {
			return nil, fmt.Errorf("unsupported cache level %q (only L3 is supported)", cacheReq.Level)
		}

		if cacheReq.Size == nil || strings.TrimSpace(*cacheReq.Size) == "" {
			return nil, fmt.Errorf("missing l3 cache size")
		}
		q, err := quantity.Parse(*cacheReq.Size)
		if err != nil {
			return nil, fmt.Errorf("failed to check cache requirements: %w", err)
		}
		needed := q.Bytes()

		// Omitted cache allocation type defaults to shared.
		alloc := cacheAllocShared
		if trimmed := strings.ToLower(strings.TrimSpace(string(cacheReq.Allocation))); trimmed != "" {
			alloc = trimmed
		}
		switch alloc {
		case cacheAllocExclusive:
			requiredCaches[cacheAllocExclusive] += needed
		case cacheAllocShared:
			requiredCaches[cacheAllocShared] = max(requiredCaches[cacheAllocShared], needed)
		default:
			return nil, fmt.Errorf("unsupported cache allocation %q (expected shared or exclusive)", cacheReq.Allocation)
		}
	}

	return requiredCaches, nil
}

type memoryHandler struct{}

func (memoryHandler) checkEligibility(
	dc *deviceCapabilities,
	req, _ *clModels.CapacityRequirements,
) (bool, string, error) {
	if req == nil || req.Memory == nil {
		return true, "", nil
	}
	device := dc.manifest

	mem := req.Memory
	if mem.Size != "" {
		if device.Properties.Memory == nil || device.Properties.Memory.Size == "" {
			return false, "", nil
		}

		ok, err := satisfies(mem.Size, device.Properties.Memory.Size)
		if err != nil {
			return false, "", fmt.Errorf("failed to check memory requirements, err : %s", err.Error())
		}
		if !ok {
			return false, "", nil
		}
	}

	if mem.BandwidthAllocation != nil {
		if device.Properties.Memory == nil || device.Properties.Memory.BandwidthAllocationTypes == nil {
			return false, "", nil
		}
		var requiredType clModels.DeviceCapabilitiesManifestPropertiesMemoryBandwidthAllocationTypes
		switch mem.BandwidthAllocation.Unit {
		case clModels.Percent:
			if mem.BandwidthAllocation.Value <= 0 || mem.BandwidthAllocation.Value > 100 {
				return false, "", nil
			}
			requiredType = clModels.PercentThrottling
		case clModels.MBps:
			if mem.BandwidthAllocation.Value <= 0 {
				return false, "", nil
			}
			requiredType = clModels.RateLimiting
		default:
			return false, "", nil
		}
		if !slices.Contains(*device.Properties.Memory.BandwidthAllocationTypes, requiredType) {
			return false, "", nil
		}
	}

	return true, "", nil
}

type storageHandler struct{}

func (storageHandler) checkEligibility(
	dc *deviceCapabilities,
	req, _ *clModels.CapacityRequirements,
) (bool, string, error) {
	if req == nil || req.Storage == nil || *req.Storage == "" {
		return true, "", nil
	}
	device := dc.manifest

	if device.Properties.Storage == nil || *device.Properties.Storage == "" {
		return false, "", nil
	}

	ok, err := satisfies(*req.Storage, *device.Properties.Storage)
	if err != nil {
		return false, "", fmt.Errorf("failed to check storage requirements, err : %s", err.Error())
	}
	return ok, "", nil
}

// Satisfies parses required and actual quantity strings and returns true when
// actual >= required.
//
// Returns an error if either string fails to parse.
func satisfies(required, actual string) (bool, error) {
	req, err := quantity.Parse(required)
	if err != nil {
		return false, fmt.Errorf("failed to parse required quantity: %w", err)
	}

	act, err := quantity.Parse(actual)
	if err != nil {
		return false, fmt.Errorf("failed to parse actual quantity: %w", err)
	}

	return act.AtLeast(req), nil
}
