# 05: Helm Device (`k3d` + NRI Balloons) & `basic` Suite Parity

**What to build:** Provision the containerized Kubernetes device in `k3d` on the shared Docker network with NRI balloons and the rendered agent Helm chart, add the Helm device to the **Environment Descriptor**, and achieve `basic` bash suite parity across both Compose and Helm devices.

**Blocked by:** 04: Compose Device Tracer Bullet, Environment Descriptor & `basic` Suite

**Status:** resolved

- [x] `it-up` provisions a `k3d` cluster on the shared Docker network with API bound to `127.0.0.1`, forwards host proxy environment variables when set, configures `registries.yaml` for the `zot` TLS CA, injects CoreDNS host aliases for `mis.margo.org`, `symphony.machine`, and `harbor.machine`, and enables containerd NRI.
- [x] `it-up` waits for CoreDNS rollout, installs the pinned NRI balloons chart (using isolated `HELM_CONFIG_HOME`/`HELM_CACHE_HOME` under `run/`) with `ci-4cpu` values and RDT disabled, and waits for `<= Synchronize` in the balloons plugin logs.
- [x] The device agent is installed from a rendered copy of the agent Helm chart with `ci-4cpu` profile files, `zot` CA, `kubeconfigPath: ""` (in-cluster auth), persistent data dir, and mounted `authorized.json`; readiness verifies pod Ready, in-pod DNS resolution to MIS/Symphony/zot, and WFM device onboarding.
- [x] The **Environment Descriptor** (`run/env.json`) includes `devices.helm` (`id`, `kubeconfig`, `policyNamespace`, `policyName`, `enforceCpuset`), `it-logs` collects pod/agent/NRI/`BalloonsPolicy` diagnostics, and `it-down` deletes the `k3d` cluster idempotently.
- [x] A minimal synthetic `busybox`-based Helm Margo package fixture passes `make it-test SUITES=basic` alongside the Compose device twice in a row on a reused environment.

## Comments

- Implemented on `sandbox` branch `feature/virtual-lane-integration-tests` (commits `53f5391`, `502e082`, review polish `6dca1a2`). Verified via two consecutive `SUITES=basic` runs across Compose + Helm, `verify-logs.test.sh` (21/21 including Helm agent DB), and idempotent `it-down`.
