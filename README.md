# Kubernetes Queue Platform Lab

What happens to an accepted job when its worker, service path or database fails? This lab uses a small asynchronous checksum queue so the Kubernetes decisions can be tested without relying on third-party workloads or services.

    runner → Traefik → Ingress → Service → ready API Pods ─┐
                                               worker Pods ├→ PostgreSQL StatefulSet + PVC
       Prometheus → per-Pod DNS discovery /metrics         │
       metrics-server → resource API → worker HPA         │
       disposable Git mirror → Flux → isolated rollout fixture

## Run and inspect

In **Actions → Validate queue platform → Run workflow**, select a suite. Runs are manual so edits do not automatically spend private runner quota. Only use standard Linux runners inside the account's included allowance. Each job is serialized, capped at 32 minutes, and retains evidence for seven days. No repository secrets or cloud accounts are required.

| Suite | Gates |
|---|---|
| static | Python tests, shell syntax, Kustomize base and CI overlay, versioned Kubernetes API schema |
| core | Static plus a three-node kind cluster, Calico policy enforcement, ingress, actual RBAC and Pod Security denials, DB and six recovery experiments |
| extended | Core plus Prometheus alert, 1→3→1 HPA, Flux reconciliation and Git revert, application-image SBOM and fixable critical vulnerability gate |
| gitops | Static plus a fresh kind cluster for Flux only; useful when iterating on reconciliation without rerunning the load test |

Look at the named steps. A skipped step is not a pass. Open the **queue-platform** artifact for assertion outputs and diagnostics. Job cancellation or timeout can prevent artifact upload; GitHub disposes of hosted runners. See [VERIFICATION.md](VERIFICATION.md) for what has actually been run and [OPERATIONS.md](OPERATIONS.md) for reproduction and failure reasoning.

### Optional reproduction on a disposable Linux host

Requirements: Docker, Git, curl, Python 3.12 with venv, and enough memory/disk for three shared-host nodes. This is not a guide for running the fault scenarios on another cluster.

    bin="$(mktemp -d)"
    work="$(mktemp -d)"
    bash install-tools.sh "$bin" core
    export PATH="$bin:$PATH"
    export KUBECONFIG="$work/kubeconfig" LAB_CLUSTER="queue-lab-$(date +%s)" LAB_IMAGE_TAG=local
    export EVIDENCE="$work/evidence"
    trap 'bash platform.sh down' EXIT
    bash checks.sh
    bash platform.sh up
    bash platform.sh verify
    bash platform.sh diagnostics

For extended verification, install tools with the extended suite, set FLUX_BIN to the installed Flux binary, then run **bash platform.sh extended** after core. The script checks the explicit kind context and saved kube-system Namespace UID before fault injection. Kubernetes/kind tooling is versioned and the node image and Actions references are pinned by digest/SHA. Python, PostgreSQL, Traefik and Prometheus image references are also digest-pinned. Upstream CNI, Metrics Server and Flux bundles are version-pinned; not all transitive images are digest-pinned.

## Design choices

| Decision | Why, alternatives and cost | How to tell |
|---|---|---|
| SQL queue and result in one DB | Fewer moving parts than broker plus state store. Claim locks release on connection loss; result is deterministic. A longer workload needs leases, retries/dead letters and external-side-effect idempotency. | Force-stop an observed active worker; verify one committed checksum; try duplicate and conflicting requests. |
| Separate API / worker and single StatefulSet | Stateless API replicas roll independently; workers scale on independent pressure. StatefulSet provides stable identity and PVC attachment, not DB replication. | Check two API node names; replace db-0 and compare PV; then truncate and restore. |
| Soft spread plus required affinity | Prefer two hosts without hard host separation that could leave replicas Pending. Use a labeled pool and explicit taint toleration. No PriorityClass: protects no workload not already protected by capacity/quotas. | Inspect scheduler events; recover without removing taint. |
| Calico and native policies | NetworkPolicy is an allow-list enforced by an actual CNI. Traefik exposes only two route prefixes. A service mesh would add cost without a tested need. | Real TCP connect/timeout after DNS, one precise policy cut, unexposed metrics route. |
| Restricted PSA and namespaced access | Native admission suffices here. Runtime SAs have no token mount; migration uses separate owner credential. The Traefik controller needs namespaced discovery and TLS Secret watch, and read-only IngressClass/Node informers. Node lookup can be disabled only by switching this Traefik version away from typed IngressClass handling. | Admission rejects privileged Pod; RBAC allows one named ConfigMap but denies access to Secrets and other namespaces. |
| Flux isolated Git mirror | Demonstrates Git-backed reconciliation without a long-lived token or second repo. Separating fixture rollout from worker HPA avoids ownership conflict over replica count. | Compare exact Flux revisions/Ready state, correct drift, observe broken rollout and revert. |
| Minimal telemetry | Prometheus + resource metrics rather than a full dashboard stack. Backlog gauges share the same DB; use max, not sum. Query/JSON evidence is used instead of a Grafana server. | Fired and cleared rule, CPU and replicas plus measured load. |

**Boundaries.** Two kind workers on one runner are not independent hosts or zones. Pod availability is a health/endpoint property; service availability is measured at the client. A PDB constrains voluntary eviction, not node loss or a rollout controller's own update plan. Requests steer scheduling and set the CPU HPA denominator; limits throttle CPU or lead to OOM handling. A StatefulSet and local PVC provide identity and same-node persistence, not replicated storage. The backup exercise restores a logical snapshot after table loss; it is not disaster recovery. Production would need signed digest-pinned builds, DB HA and independent storage, backup retention/PITR, workload identity, encrypted secret storage and rotation, TLS and authentication, namespace/edge policies, and external SLO measurement.

No license has been selected.
