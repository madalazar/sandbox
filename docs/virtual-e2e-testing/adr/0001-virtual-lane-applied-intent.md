# Virtual Lane with Applied Intent Verification

Testing Margo real-time core pinning and cache allocation manually requires provisioning three VMs (WFM/MIS, Compose device, K3s device) and inspecting `htop`, `pqos -s`, and `/sys/fs/resctrl` by hand, which is too slow for local iteration and impossible on standard GitHub-hosted runners that lack Intel RDT/CAT hardware and `isolcpus`.

We decided to build a self-contained containerized **Virtual Lane** (`sandbox/test/integration/`) that validates **Applied Intent** against a single checked-in `ci-4cpu` **Device Profile** (2 isolated cores, 8 L3 ways) with zero production agent code changes:

- **Full E2E stack on one Docker network:** `redis`, `mis` (`mis.margo.org:9443`, automated PKI/SVID bootstrap), `symphony-api` (`symphony.machine:8082/8084`, built via `go.work` from Symphony `feature/rt` + current `sandbox` branch), and `zot` OCI registry (`harbor.machine:8443`, TLS, no auth).
- **Compose device (`docker:dind`):** Runs the unchanged compose template (`pid: host` scoped to the dind node) so the agent's hard-wired `nsenter -t 1 -- pqos` hits a stateful fake `pqos` binary on the node's `PATH`, while container cgroup cpusets remain real.
- **Helm device (`k3d`, with `kind` as fallback):** Runs k3s in Docker with CoreDNS host aliases, NRI balloons (RDT disabled), and the agent Helm chart; verifies real `cpuset.cpus.effective` (falling back to balloon annotations if nested cgroup v2 blocks enforcement) and patched `BalloonsPolicy` CR + pod `rdtclass` annotations.
- **Decoupled lifecycle:** Plain bash entrypoints behind a `Makefile` (`it-build`, `it-up`, `it-test`, `it-logs`, `it-down`) write an **Environment Descriptor** (`run/env.json`) consumed by the test suite (bash in v1, Go native clients in v2), allowing the same contract to target a **Hardware Lane** later.

## Considered Options

- **Extending host-installed CI (`sandbox-sanity-test.yml`):** Rejected because it mutates `/etc/hosts` and host K3s/Docker, making local developer iteration messy and non-reproducible.
- **Adding test seams to the device agent in v1 (configurable cache controller / topology path):** Rejected for v1 so tests validate the exact shipping agent binary; seams remain a v2 option.
- **File-backed fake `resctrl` or self-hosted RDT runners:** Deferred to v2 / **Hardware Lane** so v1 can run on any laptop and standard GitHub-hosted runners immediately.

## Consequences

- Virtual Lane tests cannot validate real-time scheduling latency, physical `isolcpus` isolation, or actual Intel RDT/CAT cache-hit effects; those remain the responsibility of the **Hardware Lane**.
- Because `k3d` and `docker:dind` rely on nested cgroup v2 cpusets and CoreDNS-to-Docker-network routing, a Phase 1 runtime feasibility spike is required before building the full harness (with `kind` as fallback for `k3d`, and balloon-annotation fallback for Helm cpusets).
- v1 ships locally first via bash/Makefile; the GitHub Actions workflow (`sandbox-virtual-sanity-check.yaml`) follows in the second iteration of v1.
