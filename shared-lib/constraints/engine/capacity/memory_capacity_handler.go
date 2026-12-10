package capacity

import (
	"fmt"
	"slices"

	"github.com/margo/sandbox/shared-lib/quantity"
	clModels "github.com/margo/sandbox/standard/generatedCode/wfm/sbi"
)

const memoryFailureReason = "mem requirement not fulfilled"

// deviceMemoryCapacity holds the normalized memory capabilities parsed once from a
// device manifest (available capacity and supported bandwidth allocation modes).
type deviceMemoryCapacity struct {
	size                     *quantity.Quantity
	bandwidthAllocationTypes []clModels.DeviceCapabilitiesManifestPropertiesMemoryBandwidthAllocationTypes
}

// memoryDemand holds a single workload's parsed memory requirement (requested
// size and optional bandwidth allocation target) evaluated against deviceMemory.
type memoryDemand struct {
	size      *quantity.Quantity
	bandwidth *clModels.MemoryBandwidthAllocation
}

type memoryHandler struct {
	deviceMemorycapacity deviceMemoryCapacity
}

func newMemoryHandler(manifest clModels.DeviceCapabilitiesManifest) (memoryHandler, error) {
	dev, err := parseDeviceMemory(manifest)
	if err != nil {
		return memoryHandler{}, err
	}
	return memoryHandler{deviceMemorycapacity: dev}, nil
}

func parseDeviceMemory(manifest clModels.DeviceCapabilitiesManifest) (deviceMemoryCapacity, error) {
	if manifest.Properties.Memory == nil {
		return deviceMemoryCapacity{}, nil
	}

	var dev deviceMemoryCapacity
	if manifest.Properties.Memory.Size != "" {
		q, err := quantity.Parse(manifest.Properties.Memory.Size)
		if err != nil {
			return deviceMemoryCapacity{}, fmt.Errorf("invalid device memory size %q: %w", manifest.Properties.Memory.Size, err)
		}
		dev.size = &q
	}

	if manifest.Properties.Memory.BandwidthAllocationTypes != nil {
		dev.bandwidthAllocationTypes = slices.Clone(*manifest.Properties.Memory.BandwidthAllocationTypes)
	}

	return dev, nil
}

func parseMemoryDemand(req *clModels.CapacityRequirements) (memoryDemand, error) {
	if req == nil || req.Memory == nil {
		return memoryDemand{}, nil
	}

	var demand memoryDemand
	if req.Memory.Size != "" {
		q, err := quantity.Parse(req.Memory.Size)
		if err != nil {
			return memoryDemand{}, fmt.Errorf("failed to check memory requirements: %w", err)
		}
		demand.size = &q
	}
	demand.bandwidth = req.Memory.BandwidthAllocation
	return demand, nil
}

func (memoryHandler) failureReason() string {
	return memoryFailureReason
}

func (h memoryHandler) checkEligibility(
	req, _ *clModels.CapacityRequirements,
) (bool, string, error) {
	if req == nil || req.Memory == nil {
		return true, "", nil
	}

	demand, err := parseMemoryDemand(req)
	if err != nil {
		return false, "", err
	}

	ok, reason := h.fits(demand)
	return ok, reason, nil
}

func (h memoryHandler) fits(demand memoryDemand) (bool, string) {
	if demand.size != nil {
		if h.deviceMemorycapacity.size == nil || !h.deviceMemorycapacity.size.AtLeast(*demand.size) {
			return false, ""
		}
	}

	if demand.bandwidth != nil {
		if h.deviceMemorycapacity.bandwidthAllocationTypes == nil {
			return false, ""
		}
		var requiredType clModels.DeviceCapabilitiesManifestPropertiesMemoryBandwidthAllocationTypes
		switch demand.bandwidth.Unit {
		case clModels.Percent:
			if demand.bandwidth.Value <= 0 || demand.bandwidth.Value > 100 {
				return false, ""
			}
			requiredType = clModels.PercentThrottling
		case clModels.MBps:
			if demand.bandwidth.Value <= 0 {
				return false, ""
			}
			requiredType = clModels.RateLimiting
		default:
			return false, ""
		}
		if !slices.Contains(h.deviceMemorycapacity.bandwidthAllocationTypes, requiredType) {
			return false, ""
		}
	}

	return true, ""
}
