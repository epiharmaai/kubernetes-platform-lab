# Verification record

Verified on 9 December 2026 on standard GitHub-hosted Linux runners. Each run created and then deleted its own disposable kind cluster. No external cluster, persistent service, or personal credentials were used.

| Evidence | Observed result |
| --- | --- |
| [Extended run #3, ee0f239](https://github.com/epiharmaai/kubernetes-platform-lab/actions/runs/48371959791) | Four tests and 73 API schemas passed; three nodes came up; Ingress, DNS/Calico allow and deny paths, RBAC and Pod Security denials passed. All six recovery exercises completed. HPA went 1 → 3 → 1; Prometheus alert fired and cleared; the application image SBOM and fixable-critical audit completed. Overall this run is **red**: only the Flux initialization failed, before it could exercise GitOps. |
| [GitOps run #4, dd69f94](https://github.com/epiharmaai/kubernetes-platform-lab/actions/runs/48375033084) | **Green**. With the Git mirror bound to the kind bridge's explicit IPv4 gateway, Flux applied the initial revision, applied a new revision, corrected manual drift, reported the unhealthy rollout, and recovered using Git revert. Core, HPA and the image audit were intentionally skipped in this focused suite. |

## What the evidence means

- The worker was force-stopped mid-transaction, then the job completed once with the expected checksum. Duplicate submission with the same payload returned the existing job; a changed payload returned a conflict. That does not establish exactly-once external side effects.
- Replacing the PostgreSQL Pod preserved its PVC and existing result. After truncation, the fixture's rows matched exactly after restore and the checksum was independently verified through HTTP. The logged restore plus verification took 2 seconds on this tiny fixture; it is not a production recovery target.
- The load runner accepted 960 of 960 synthetic submissions in 8.85 s (about 109 accepted requests/s; client p95 acceptance latency 85 ms). These are submission numbers, not completion latency or a production benchmark. HPA CPU and replica samples, completion stats and alert state are in the run artifact.
- HPA, monitoring and GitOps were demonstrated across two runs, not one uninterrupted green extended run. Multiple kind nodes share one runner and are not physically independent failure domains. No production HA, public GitOps endpoint or disaster-recovery result is claimed.

The Actions artifacts include rendered manifests, a scenario timeline, workload observations, the SBOM/scan or Flux status snapshots as appropriate, and retain for seven days. The source and runbook remain reproducible after artifact expiration.
