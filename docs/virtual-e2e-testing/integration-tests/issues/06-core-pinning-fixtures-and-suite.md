# 06: Core-Pinning Fixtures & `pinning` Bash Suite

**What to build:** Add synthetic isolated-core Margo fixtures and the `pinning` bash suite verifying **Applied Intent** for core pinning, over-capacity rejection, and core release/reuse across both Compose and Helm devices.

**Blocked by:** 05: Helm Device (`k3d` + NRI Balloons) & `basic` Suite Parity

**Status:** resolved

- [x] Synthetic Compose and Helm Margo fixtures cover: (a) a two-component deployment requesting 1 isolated performance core each (mirroring `caterpillar` + `cyclictest` in the RT benchmark suite), and (b) an over-capacity negative fixture requesting 3 isolated cores (exceeding `ci-4cpu`'s 2 isolated cores).
- [x] On Compose, `make it-test SUITES=pinning` verifies each component's container has `HostConfig.CpusetCpus`, process `Cpus_allowed_list`, and cgroup `cpuset.cpus.effective` equal to 1 CPU from `{2, 3}`, with no overlap between the two components.
- [x] On Helm, `make it-test SUITES=pinning` verifies each component's pod carries a distinct isolated balloon annotation (`ipc2`/`ipc3`) and — when `enforceCpuset` is true — has real `Cpus_allowed_list` and `cpuset.cpus.effective` equal to 1 disjoint CPU from `{2, 3}` (falling back to annotation-only assertion only when `enforceCpuset` is false).
- [x] Deploying the over-capacity fixture is rejected / transitions to `FAILED` on both devices without leaking any isolated-core reservations.
- [x] Deleting the active 2-core deployment releases both isolated cores so an immediate re-deploy of the same 2-core fixture succeeds on both devices.

## Comments

- Implemented on `sandbox` branch `feature/virtual-lane-integration-tests` (commits `54e83b1`, `dc2532e`, review polish `6dca1a2`). Verified via `make it-test` (`SUITES=all`) across Compose and Helm plus `enforceCpuset=false` fallback verification.
