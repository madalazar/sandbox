# 07: Exclusive L3 Cache-Allocation Fixtures & `cache` Bash Suite

**What to build:** Add synthetic exclusive L3 cache Margo fixtures and the `cache` bash suite verifying **Applied Intent** for exclusive L3 cache allocation, exhaustion rejection, and cleanup/reset across both Compose and Helm devices.

**Blocked by:** 05: Helm Device (`k3d` + NRI Balloons) & `basic` Suite Parity

**Status:** resolved

- [x] Synthetic Compose and Helm Margo fixtures (using integer `Ki` sizes so manager and agent parsers agree) cover: (a) an exclusive L3 cache component alongside a no-cache component (valid within 8 ways × 1024Ki), and (b) an over-capacity negative fixture requesting more than 8 ways (e.g., `9216Ki`).
- [x] On Compose, `make it-test SUITES=cache` verifies the host-mounted fake `pqos` state records a valid COS with a contiguous way mask matching `requestedSizeKi / waySizeKi`, associated with the exact isolated core pinned to that component, while the no-cache component has no exclusive COS.
- [x] On Helm, `make it-test SUITES=cache` verifies the `BalloonsPolicy` CR contains the component's RDT partition and class with the expected L3 mask and the workload pod carries the matching `rdtclass` annotation.
- [x] Deploying the over-capacity cache fixture is rejected / transitions to `FAILED` on both devices without leaking cache ways or COS reservations.
- [x] Deleting the active cache deployment resets the fake `pqos` state to default on Compose and removes the RDT partition/class from `BalloonsPolicy` on Helm, allowing a subsequent exclusive cache deployment to succeed.

## Comments

- Implemented on `sandbox` branch `feature/virtual-lane-integration-tests` (commits `a44bcbe`, `f712cc9`, review polish `6dca1a2`). Verified via `make it-test` (`SUITES=all`) across Compose and Helm.
