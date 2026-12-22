# Virtual Lane Integration Tests

Self-contained single-host integration test environment for Margo real-time (RT) resource orchestration across **MIS**, **Symphony WFM**, **zot OCI registry**, a **Docker Compose (DinD)** device with a fake `pqos` binary, and a **Helm / k3d** device with the **NRI Balloons** plugin.

## Prerequisites

- Linux host with Docker (`docker compose`), `jq`, `curl`, `openssl`, `oras`, and `yq` (or `python3` with PyYAML)
- At least 4 online CPUs covering the selected Device Profile (default `ci-4cpu`: CPUs `0-3`)
- Pinned `k3d`, `kubectl`, and `helm` binaries are reused from `PATH` if their versions match `versions.env`, or downloaded automatically into `test/integration/.bin/`

## Workflow

Run all commands from the repository root:

```bash
# 1. Build local images (MIS, device-agent, compose-node with fake pqos, Symphony WFM)
make -C test/integration SYMPHONY_DIR=/path/to/symphony it-build

# 2. Bring up the Virtual Lane stack (PKI, MIS, Symphony, zot, Compose DinD device, k3d Helm device)
make -C test/integration SYMPHONY_DIR=/path/to/symphony it-up

# 3. Run integration test suites (defaults to SUITES=all -> basic, pinning, cache)
make -C test/integration it-test

# 4. Collect scrubbed diagnostics into test/integration/run/artifacts/
make -C test/integration it-logs

# 5. Tear down containers, k3d cluster, volumes, network, and run/ state
make -C test/integration it-down
```

To validate a Device Profile without launching containers:

```bash
make -C test/integration PROFILE=ci-4cpu it-validate-profile
```

## Configuration Variables

| Variable | Default | Description |
| --- | --- | --- |
| `SUITES` | `all` | Comma- or space-separated list of suites to run (`all` expands to `basic pinning cache`). Individual suites: `basic`, `pinning`, `cache`. |
| `ENV_FILE` | `test/integration/run/env.json` | Path to the Environment Descriptor JSON consumed by test suites. Point `ENV_FILE` at a Hardware Lane descriptor to run the exact same suites against real hardware. |
| `PROFILE` | `ci-4cpu` | Device Profile directory under `test/integration/profile/<PROFILE>` (`host-topology.json`, `capabilities.json`, `nri-balloons-values.yaml`). |
| `SYMPHONY_DIR` | `<WORKSPACE_ROOT>/symphony` | Path to the local Symphony repository checkout used by `it-build`. |
| `SYMPHONY_REF` | `feature/rt` (from `versions.env`) | Git ref extracted from `SYMPHONY_DIR` during `it-build`. Set `SYMPHONY_REF=WORKTREE` to build the current working tree. |

## Examples

Run a subset of suites:

```bash
make -C test/integration SUITES="basic,pinning" it-test
```

Run suites against an external/Hardware Lane Environment Descriptor:

```bash
ENV_FILE=/path/to/hw-env.json make -C test/integration SUITES=all it-test
```
