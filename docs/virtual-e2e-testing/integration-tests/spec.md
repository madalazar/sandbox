Status: resolved

# Virtual Lane Real-Time Integration Test Environment (v1)

## Problem Statement

Validating Margo real-time core pinning and L3 cache allocation currently requires manually provisioning three Ubuntu virtual machines (WFM/MIS, Compose device, Helm/K3s device), configuring `/etc/hosts` and PKI by hand, deploying benchmark packages, and manually inspecting `htop`, `ps`, `pqos -s`, and `/sys/fs/resctrl` on each device. This workflow is slow to set up, error-prone to repeat during feature development, and impossible to run on standard GitHub-hosted CI runners that lack Intel RDT/CAT hardware and kernel `isolcpus`.

## Solution

Provide a self-contained, containerized **Virtual Lane** that boots the full Margo stack (Redis, MIS, Symphony WFM, an OCI registry, a Compose device node, and a Kubernetes device cluster) on a single Docker network with one command, writes an **Environment Descriptor**, and runs an automated bash integration test suite verifying **Applied Intent** for lifecycle, core pinning, and exclusive L3 cache allocation against a checked-in **Device Profile** — with zero changes to production device agent code.

## User Stories

1. As a Margo developer, I want to build all Virtual Lane images (Symphony WFM, device agent, MIS, and the Compose device node) from my local workspace with a single Make target, so that I can test unpushed changes across `sandbox` and `symphony` without external registries.
2. As a Margo developer, I want Symphony WFM to be compiled using the workspace `go.work` setup with `BUILDFLAG=azure`, so that local `sandbox` shared-library changes are picked up immediately without spending time compiling the unused Rust toolchain.
3. As a Margo developer, I want Symphony WFM to track the `feature/rt` branch while using my current `sandbox` branch, so that my real-time feature work is tested against the agreed Symphony baseline.
4. As a Margo developer, I want all external container images and CLI tool versions (k3s, k3d, NRI balloons chart, Docker-in-Docker, zot, Redis, busybox/alpine) pinned in one central versions file, so that test runs are reproducible across developer machines and CI runners.
5. As a Margo developer, I want PKI root CAs, MIS HTTPS certificates, registry TLS certificates, WFM and device-agent X.509 SVIDs, and SPIFFE allowlists generated completely non-interactively at bootstrap, so that I never have to click through interactive setup menus or manage secrets.
6. As a Margo developer, I want MIS, Symphony WFM, and the OCI registry to be reachable via Docker network aliases (`mis.margo.org`, `symphony.machine`, `harbor.machine`), so that running the Virtual Lane never modifies `/etc/hosts` or pollutes my host system.
7. As a Margo developer, I want a lightweight TLS-enabled `zot` OCI registry aliased as `harbor.machine:8443` with no authentication required, so that I avoid Harbor's multi-container footprint and credential management while keeping WFM and agent configs unchanged.
8. As a Margo developer, I want the `zot` registry pre-seeded with minimal workload base images during environment startup, so that test runs never fail due to Docker Hub pull rate limits.
9. As a Margo developer, I want the Compose device to run inside a privileged Docker-in-Docker node container using the unchanged production Compose agent template, so that tests validate the exact shipping agent without modifying agent source code.
10. As a Margo developer, I want the Compose device node to include a stateful fake `pqos` binary on its `PATH` that intercepts the agent's `nsenter -t 1 -- pqos` invocations, so that Compose L3 cache allocation and release commands are validated and persisted without Intel RDT hardware.
11. As a Margo developer, I want the fake `pqos` binary to validate argument structure, contiguous bitmasks, way-count bounds, and COS limits against the **Device Profile** topology, so that malformed or out-of-bounds cache commands from the agent fail loudly.
12. As a Margo developer, I want the fake `pqos` state persisted to a host-mounted directory with file locking, so that the test suite can inspect COS assignments, masks, and core associations directly from the host.
13. As a Margo developer, I want the Helm device to run in a `k3d` cluster (k3s in Docker) attached to the same Docker network with CoreDNS host aliases for `mis.margo.org`, `symphony.machine`, and `harbor.machine`, so that the containerized Kubernetes device closely matches production k3s.
14. As a Margo developer, I want `k3d` configured with containerd NRI enabled and the NRI balloons plugin installed with RDT hardware control disabled, so that annotated pods receive real cgroup v2 CPU pinning while accepting `BalloonsPolicy` RDT patches without physical `resctrl`.
15. As a Margo developer, I want environment startup to wait for CoreDNS rollout and NRI plugin `Synchronize` completion before declaring the Helm device ready, so that early workload pods never race against NRI initialization.
16. As a Margo developer, I want the `k3d` API server bound to loopback (`127.0.0.1`) with proxy environment variables forwarded into the node when present, so that the Virtual Lane works reliably behind corporate HTTP/HTTPS proxies.
17. As a Margo developer, I want Helm operations during startup to use an isolated Helm config and cache directory inside the run folder, so that root-owned or dirty user Helm directories never break startup.
18. As a Margo developer, I want a single checked-in `ci-4cpu` **Device Profile** (CPU 0 reserved, CPU 1 shared, CPUs 2–3 isolated; 1 L3 cache with 8 ways × 1024Ki, `max_clos: 4`), so that the virtual devices mirror my 2-isolated-core manual setup and fit on 4-vCPU hosted CI runners.
19. As a Margo developer, I want an automated consistency check verifying that the **Device Profile**'s host topology, device capabilities, and NRI balloon values agree on CPU IDs, types, L3 caches, and way counts, so that profile files cannot silently drift out of sync.
20. As a Margo developer, I want startup to fail fast if the host's online CPUs do not cover the **Device Profile**'s CPU IDs or if any dependency (MIS, zot, WFM, NRI, or either device agent) fails its readiness probe, so that broken environments abort immediately with actionable diagnostics.
21. As a Margo developer, I want environment startup to write a single **Environment Descriptor** JSON file containing all endpoints, CA paths, device IDs, inner Docker endpoint, fake-pqos state path, and kubeconfig path, so that test execution is decoupled from environment provisioning.
22. As a Margo developer, I want to bring the environment up once and re-run the test suite repeatedly without rebuilding or reprovisioning, so that local edit-test cycles stay fast.
23. As a Margo developer, I want an idempotent teardown command that deletes all Virtual Lane containers, networks, volumes, and the `k3d` cluster even after a partial or crashed run, so that my machine is always left clean.
24. As a Margo developer, I want a log-collection command (also triggered automatically on test failure) that gathers MIS, WFM, agent, NRI, container, pod, `BalloonsPolicy`, and agent database diagnostics into an artifacts directory without leaking private PKI keys, so that failures are easy to debug.
25. As a Margo developer, I want lightweight synthetic `busybox`-based Margo application fixtures (Compose and Helm) that mirror the `capacityRequirements` of the RT benchmark suite, so that tests run quickly and deterministically without heavy benchmark images.
26. As a Margo developer, I want a **basic lifecycle** test suite that verifies both devices onboard with expected capabilities, pushes and onboards a package, deploys to `INSTALLED`, confirms the workload is running on the device, deletes the deployment, confirms workload removal, and deletes the package.
27. As a Margo developer, I want a **core pinning** test suite that deploys two isolated-core components and verifies on both devices that each workload receives a single disjoint CPU from the profile's isolated set (`{2, 3}`), confirmed via real `Cpus_allowed_list` and `cpuset.cpus.effective` (with an explicit fallback to balloon-annotation verification on Helm only if nested cgroup v2 enforcement is unavailable).
28. As a Margo developer, I want the **core pinning** suite to verify that requesting more isolated cores than the **Device Profile** provides is rejected without leaking reservations, and that deleting an active deployment releases its isolated cores for reuse by a subsequent deployment.
29. As a Margo developer, I want a **cache allocation** test suite that deploys a component requesting exclusive L3 cache and verifies on Compose that the fake `pqos` state records the expected COS, contiguous way mask matching the requested size, and matching pinned core association.
30. As a Margo developer, I want the **cache allocation** suite to verify on Helm that the `BalloonsPolicy` CR contains the expected RDT partition and class L3 mask and that the workload pod carries the matching `rdtclass` annotation.
31. As a Margo developer, I want the **cache allocation** suite to verify that exhausting L3 cache ways or COS slots is rejected without leaking reservations, and that deleting the deployment resets the fake `pqos` state on Compose and removes the RDT partition/class from `BalloonsPolicy` on Helm.
32. As a Margo developer, I want to run individual test suites (`basic`, `pinning`, `cache`) or all suites via one command, so that I can focus on the feature I am actively developing.
33. As a Margo developer, I want the **Environment Descriptor** contract to stay free of Docker-Compose or `k3d`-specific assumptions in the test runner, so that the same verification logic can later target a physical **Hardware Lane** or migrate to a Go harness in v2.

## Implementation Decisions

- **Authoritative ADR:** All architectural choices follow ADR-0001 (Virtual Lane with Applied Intent Verification) and the domain vocabulary in `GLOSSARY.md`.
- **Single-directory integration module:** All Virtual Lane assets live inside the `sandbox` repository under a dedicated integration test directory, organized into five logical areas:
  - **Lifecycle & build orchestration:** A thin `Makefile` exposing `it-build`, `it-up`, `it-test`, `it-logs`, and `it-down` backed by plain bash scripts (no external task-runner dependency such as `just`).
  - **Environment infrastructure:** Docker Compose definitions for the manager stack (`redis`, `mis`, `symphony-api`, `zot`, `compose-node`), a test-owned Symphony Dockerfile built from the workspace root with `go.work` and `BUILDFLAG=azure`, a custom `compose-node` Dockerfile based on Docker-in-Docker, a pinned versions manifest, and `k3d` containerd NRI + registry CA templates.
  - **Device Profile:** One checked-in `ci-4cpu` profile containing host topology, capabilities, and NRI balloons Helm values, validated by a consistency check script before startup.
  - **Fake `pqos`:** A small standalone binary (compiled statically and baked into `compose-node`) mirroring only the CLI arguments emitted by the agent's `PqosCommandFactory`, reading the profile topology, validating mask contiguity / way width / COS bounds, and persisting state under a file lock to a host bind-mounted directory.
  - **Fixtures & v1 bash test suites:** Synthetic `busybox`-based Compose and Helm Margo packages (basic, isolated-core pinning, exclusive L3 cache, and over-capacity negative cases) packaged and pushed via `oras`, exercised by modular bash test scripts (`basic`, `pinning`, `cache`) consuming only the **Environment Descriptor**.
- **Environment Descriptor contract:** Produced by `it-up` as a single JSON document consumed by all test scripts:
  ```json
  {
    "nbiUrl": "https://127.0.0.1:<port>",
    "caCert": "<path>",
    "registry": { "url": "127.0.0.1:<port>", "alias": "harbor.machine:8443", "caCert": "<path>" },
    "profile": { "name": "ci-4cpu", "isolatedCpus": [2, 3], "sharedCpus": [1], "l3Ways": 8, "waySizeKi": 1024, "maxClos": 4 },
    "devices": {
      "compose": { "id": "<device-id>", "dockerHost": "tcp://127.0.0.1:<port>", "fakePqosState": "<path>" },
      "helm": { "id": "<device-id>", "kubeconfig": "<path>", "policyNamespace": "kube-system", "policyName": "default", "enforceCpuset": true }
    }
  }
  ```
- **MIS containerization sequence:** Bootstrap runs `pki_gen.sh --automated` and `confbuilder.sh --automated` to produce root CAs, server certs, registry TLS cert, and MIS configuration; starts the `mis` container on the shared Docker network; then mints WFM and agent X.509 SVIDs via `mis-cli mint x509` against MIS's Unix socket and writes the SPIFFE allowlist JSON files (`authorized-clients.json` and `authorized.json`).
- **Kubernetes runtime (`k3d` primary, `kind` fallback):** `k3d` passed the Phase 1 feasibility spike (CoreDNS host-alias resolution, NRI balloons with RDT disabled, `BalloonsPolicy` RDT merge-patch acceptance, and real `cpuset.cpus.effective: 2` enforcement). `k3d` is the v1 implementation; `kind` remains a documented fallback if future runner environments expose a `k3d` regression.
- **Symphony capacity rejection behavior:** Exhaustion tests assert that over-capacity deployments are rejected / reach `FAILED` without leaking reservations, independent of whether WFM's resource matcher or the device agent performs the rejection.
- **Cache scenarios reflect actual planner behavior:** Because the L3 cache planner rejects non-exclusive cache requests, cache tests compare *no cache request* against *exclusive L3 allocation* rather than *shared vs exclusive*.
- **Proxy and host hygiene:** Startup binds `k3d` API and inner `dockerd` ports on `127.0.0.1`, forwards `HTTP_PROXY`/`HTTPS_PROXY`/`NO_PROXY` when present, isolates Helm config/cache paths under the run directory, and runs one fixed-name environment (`margo-it`) per host serially.

## Testing Decisions

- **What makes a good test:** Tests assert only external, observable behavior through public boundaries — NBI API responses and deployment states, container/pod process CPU affinity (`Cpus_allowed_list`) and cgroup cpusets (`cpuset.cpus.effective`), fake `pqos` persisted state, and Kubernetes `BalloonsPolicy` CRs and pod annotations. Tests never inspect internal agent Go structs or assert exact core IDs (only requested count, membership in the profile's isolated set, and disjointness across components).
- **Testing seams:**
  1. **Primary E2E seam (highest seam — zero production code changes):** The public WFM NBI HTTP/TLS API (`onboard` → `deploy` → `status` → `delete`) paired with external device observations (inner Docker daemon inspect/exec, Kubernetes API pod/CR inspect/exec, and host-mounted fake `pqos` state).
  2. **Process-boundary seam on Compose:** The existing `nsenter -t 1 -- pqos` invocation inside `compose-node`, intercepted by the fake `pqos` binary on the node's `PATH`.
  3. **Unit-level seams (fast pre-flight checks):** Fake `pqos` argument parser / validator unit tests and the **Device Profile** consistency check.
- **Modules tested:**
  - Fake `pqos` binary (unit tests for arg parsing, mask contiguity, COS/way bounds, state persistence and reset).
  - **Device Profile** consistency validator (verifies topology, capabilities, and balloon policy agreement).
  - Full E2E Virtual Lane across three bash suites: `basic` (onboarding, deploy, delete, cleanup), `pinning` (disjoint isolated cores, exhaustion rejection, release/reuse), and `cache` (exclusive L3 allocation, exhaustion rejection, release/reset).
- **Prior art:**
  - `sandbox-sanity-test.yml` for MIS/SVID bootstrap sequence, NBI/SBI readiness probes, DNS verification, and package deploy/poll/cleanup flow.
  - Device agent controller and planner unit tests (`rdt_policy_controller`, `pqos_cache_controller`, `balloon_cpu_planner`, `l3_cache_planner`) for exact patch schemas and CLI flag formats.
  - Symphony Margo capacity validation tests and `rt-benchmark-experiment-margo.yaml` for realistic RT `capacityRequirements` shapes.

## Out of Scope

- **GitHub Actions workflow (`sandbox-virtual-sanity-check.yaml`):** Planned for the second iteration of v1 once the local bash/Makefile Virtual Lane is proven end-to-end.
- **Go native test harness:** Deferred to v2 (replacing the v1 bash suite while reusing the same **Environment Descriptor** contract).
- **Concurrency, graceful agent restart, and fault-injection rollback tests:** Deferred to v2 (Go suite), alongside fixes for the agent's asynchronous 30-second persistence ticker.
- **Production device agent test seams:** No changes to agent source code in v1.
- **Hardware Enforcement testing:** Real-time scheduling latency/jitter (`cyclictest`), physical `isolcpus` / `nohz_full` isolation, physical Intel RDT/CAT cache-hit effects, MSR access, and file-backed fake `resctrl` are out of scope for v1.
- **Multiple Device Profiles or parallel environments on one host:** v1 supports one `ci-4cpu` profile and one `margo-it` environment per host.

## Further Notes

- The Phase 1 feasibility spike on this host already validated every runtime risk: nested cgroup v2 cpusets in `docker:27-dind`, unchanged Compose template flags with `nsenter -t 1 -- pqos`, `k3d v5.8.3` CoreDNS host-alias routing, NRI balloons (`v0.15.2`) with RDT disabled, exact agent `BalloonsPolicy` merge-patch acceptance, and real pod `cpuset.cpus.effective` enforcement after waiting for NRI `<= Synchronize`.
- Known upstream gaps discovered during design (for separate tracking, not blocking v1):
  - Agent status updates (`SetCurrentState`, `SetPhase`, `SetComponentStatus`) only persist on the 30-second background ticker rather than triggering immediate saves.
  - Shared-lib quantity parser accepts integers only, whereas the agent's cache requirement parser accepts fractional values (e.g., `1.5Mi`); v1 fixtures use integer `Ki` sizes so both agree.
