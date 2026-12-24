# 04: Compose Device Tracer Bullet, Environment Descriptor & `basic` Suite

**What to build:** Complete the first end-to-end **Virtual Lane** vertical slice by starting the unchanged Compose device agent inside `compose-node` with the `ci-4cpu` **Device Profile**, emitting the **Environment Descriptor**, adding `it-logs` diagnostics, and passing the `basic` bash lifecycle suite against the Compose device.

**Blocked by:** 01: `ci-4cpu` Device Profile & Consistency Validator, 03: Image Builds, Automated MIS/PKI Bootstrap & Manager Stack

**Status:** resolved

- [x] `compose-node` starts on the shared Docker network with its inner `dockerd` exposed on `127.0.0.1`, trusts the `zot` TLS CA, mounts the `ci-4cpu` **Device Profile** and fake `pqos` state directory, and launches the unchanged production Compose agent template.
- [x] `it-up` fails fast until the Compose agent onboards with Symphony WFM and reports capabilities matching `ci-4cpu`, then writes the **Environment Descriptor** (`run/env.json`):
  ```json
  {
    "nbiUrl": "https://127.0.0.1:<port>",
    "caCert": "<path>",
    "registry": { "url": "127.0.0.1:<port>", "alias": "harbor.machine:8443", "caCert": "<path>" },
    "profile": { "name": "ci-4cpu", "isolatedCpus": [2, 3], "sharedCpus": [1], "l3Ways": 8, "waySizeKi": 1024, "maxClos": 4 },
    "devices": {
      "compose": { "id": "<device-id>", "dockerHost": "tcp://127.0.0.1:<port>", "fakePqosState": "<path>" }
    }
  }
  ```
- [x] `make it-logs` collects MIS, WFM, Compose agent, inner container status, fake `pqos` state, and agent DB diagnostics into `run/artifacts/` without copying private PKI keys, and runs automatically when a test fails.
- [x] A minimal synthetic `busybox`-based Compose Margo package fixture is pushed to `zot` via `oras`, onboarded via NBI, deployed to `INSTALLED`, verified running on the inner Docker daemon, deleted, verified removed, and its package deleted via `make it-test SUITES=basic`.
- [x] Re-running `make it-test SUITES=basic` twice in a row against the same running environment passes both times.

## Comments

- Implemented on `sandbox` branch `feature/virtual-lane-integration-tests` (commits `5978c86`, `a58a080`, review polish `6dca1a2`). Verified via two consecutive `SUITES=basic` runs, `it-logs` + `verify-logs.test.sh` (zero private key leaks), and `it-down`.
