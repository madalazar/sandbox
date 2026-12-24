# 01: `ci-4cpu` Device Profile & Consistency Validator

**What to build:** Define the checked-in `ci-4cpu` **Device Profile** (host CPU/cache topology, device capabilities, and NRI balloon policy values) for the **Virtual Lane**, along with a runnable consistency validator that confirms all three artifacts agree and that the current host's online CPUs cover the profile.

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] Checked-in `ci-4cpu` **Device Profile** defines CPU 0 (`reserved`), CPU 1 (`shared`), CPUs 2–3 (`isolated`, `performance`), and one L3 cache with 8 ways × 1024Ki and `max_clos: 4`.
- [x] NRI balloon values follow the per-core `i<class>c<id>` convention (`ipc2`, `ipc3`) with `availableResources: cpuset:0-3`, `reservedResources: cpuset:0`, and RDT hardware control disabled (`control.rdt.enable: false`, `partitions.fullCache: null`).
- [x] Running the consistency validator passes on the checked-in `ci-4cpu` profile and exits non-zero when isolated CPU IDs, counts, L3 caches, or way counts drift between any two profile files.
- [x] Running the host check fails fast when the profile's CPU IDs are not a subset of the host's online CPUs.

## Comments

- Implemented on `sandbox` branch `feature/virtual-lane-integration-tests` (commits `98181aa`, `2e55120`, review polish `6dca1a2`). Verified via `validate-profile.test.sh` (35/35 passed).
