# 03: Image Builds, Automated MIS/PKI Bootstrap & Manager Stack

**What to build:** Deliver the **Virtual Lane** build and manager-stack lifecycle (`it-build`, `it-up`, `it-down` via a thin `Makefile` and plain bash scripts) that builds all local images, runs non-interactive MIS/PKI/SVID bootstrap, starts the core manager stack on a single Docker network with readiness probes, and tears down cleanly.

**Blocked by:** 02: Stateful Fake `pqos` Binary with Unit Tests

**Status:** resolved

- [x] One pinned versions manifest declares all external image and CLI versions (k3s, k3d, kubectl, NRI balloons chart, Docker-in-Docker, zot, Redis, alpine/busybox).
- [x] `make it-build` builds local images for Symphony WFM (via workspace `go.work` with `BUILDFLAG=azure`), the device agent, MIS, and `compose-node` (Docker-in-Docker with the static fake `pqos` binary on `PATH`), without mutating any tracked files.
- [x] Non-interactive PKI bootstrap generates root CAs, MIS HTTPS cert, zot TLS cert, MIS configuration, X.509 SVIDs for WFM and both device agents (via `mis-cli mint x509` against the running `mis` container), and SPIFFE allowlist JSON files (`authorized-clients.json` and device `authorized.json`), all under an untracked `run/` directory.
- [x] Manager stack (`redis`, `mis` aliased `mis.margo.org:9443`, `symphony-api` aliased `symphony.machine:8082/8084`, and TLS `zot` aliased `harbor.machine:8443` with no auth) starts on one Docker network without modifying `/etc/hosts`, pre-seeds `busybox` into `zot`, and passes all readiness probes (MIS trust bundle endpoint, NBI `/health`, SBI TCP 8084, zot `/v2/`).
- [x] `make it-down` is idempotent and removes all `margo-it` containers, volumes, networks, and temporary run state cleanly even after a failed startup.

## Comments

- Implemented on `sandbox` branch `feature/virtual-lane-integration-tests` (commits `31e0128`, `13aa015`, review polish `6dca1a2`). Verified via `it-build`, `it-up`, `verify-versions.test.sh` (26/26), `verify-manager-stack.test.sh` (36/36), and idempotent `it-down`.
