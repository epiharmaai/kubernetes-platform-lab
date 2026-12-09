"""Generate the small Flux test workload; initial desired state is committed by the experiment."""
import json
import sys
import manifests as m

version = sys.argv[1]
assert version in {"v1", "v2", "broken"}
container = {
    "name": "sample", "image": m.IMAGE, "imagePullPolicy": "Never",
    "command": ["python", "-m", "http.server", "8080", "--directory", "/app"],
    "readinessProbe": {"httpGet": {"path": "/not-here" if version == "broken" else "/",
                                   "port": 8080}, "periodSeconds": 2},
    "securityContext": m.HARD, "resources": m.RES,
}
template = m.pod("gitops-example", container)
template["metadata"]["annotations"] = {"queue-lab/revision": version}
template["spec"].pop("serviceAccountName")
obj = m.spec("Deployment", "gitops-example", {
    "replicas": 1, "selector": m.select("gitops-example"), "template": template,
    "progressDeadlineSeconds": 30, "strategy": {"type": "RollingUpdate",
             "rollingUpdate": {"maxUnavailable": 0, "maxSurge": 1}}},
    namespace="gitops-demo", api="apps/v1")
print(json.dumps(obj, indent=2))
