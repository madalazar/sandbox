# 02: Stateful Fake `pqos` Binary with Unit Tests

**What to build:** Build a standalone static fake `pqos` binary for the Compose device node in the **Virtual Lane** that mirrors the CLI arguments emitted by the agent's `PqosCommandFactory`, validates L3 cache operations against the **Device Profile** topology, persists state under a file lock, and is verified by unit tests.

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] Accepts and parses `--iface`, `--alloc-class=llc@<cache>:<cos>=<mask>`, `--alloc-assoc=core:<cos>=<cpuset>`, and reset arguments emitted by the agent's `PqosCommandFactory`; rejects unknown/malformed arguments with non-zero exit.
- [x] Reads topology constraints from its mounted topology file and rejects non-contiguous bitmasks, masks exceeding configured L3 way count, or `cos >= max_clos`.
- [x] Persists current COS class masks and core-to-COS associations to a JSON state file using file locking (`flock`), and restores default state on reset.
- [x] Compiles cleanly as a static Linux binary (`CGO_ENABLED=0`) ready to bake into `compose-node`.
- [x] Table-driven unit tests cover valid apply/assoc/reset flows, state persistence, and invalid mask/COS/argument rejections, and pass via `go test`.

## Comments

- Implemented on `sandbox` branch `feature/virtual-lane-integration-tests` (commits `7d22945`, `ecd6e1d`, review polish `6dca1a2`). Verified via `go test -count=1 -race -cover ./...` (87.4% coverage) and static `CGO_ENABLED=0` build.
