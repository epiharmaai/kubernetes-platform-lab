# Verification state

The application tests are runnable without Docker using Python and the pinned dependencies. Kubernetes assertions require a standard Linux runner with Docker; writing the workflow is not evidence that these assertions passed.

The project does not claim production HA, real customer performance, or disaster recovery. The **Validate queue platform** workflow and its artifacts are the source of truth for results per revision. The local development container has no Docker daemon; do not infer cluster results from local tests.
