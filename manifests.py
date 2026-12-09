"""Render deterministic native Kubernetes resources, with an optional CI overlay."""
import argparse
import json
import os
from pathlib import Path

NS = "queue-lab"
IMAGE = "queue-lab:" + os.environ.get("LAB_IMAGE_TAG", "dev")
POSTGRES = "postgres:17.10-bookworm@sha256:9b18b78397054fce88a9552e9d5a3ad5bb7fd258c5b3cc1c5028e46373d6ea8f"
DNS = {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}},
       "podSelector": {"matchLabels": {"k8s-app": "kube-dns"}}}
TOPOLOGY = "kubernetes.io/hostname"
HARD = {"allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True,
        "capabilities": {"drop": ["ALL"]}}
RES = {"requests": {"cpu": "100m", "memory": "64Mi"},
       "limits": {"cpu": "750m", "memory": "256Mi"}}


def resource(kind, name, contents=None, *, namespace=NS, api="v1", labels=None):
    meta = {"name": name}
    if namespace:
        meta["namespace"] = namespace
    if labels:
        meta["labels"] = labels
    return {"apiVersion": api, "kind": kind, "metadata": meta, **(contents or {})}


def spec(kind, name, value, **kw):
    return resource(kind, name, {"spec": value}, **kw)


def labels(name):
    return {"app": name, "app.kubernetes.io/part-of": "queue-lab"}


def select(name):
    return {"matchLabels": {"app": name}}


def pod(name, container, **kw):
    return {"metadata": {"labels": labels(name)}, "spec": {
        "automountServiceAccountToken": False, "serviceAccountName": "queue-runtime",
        "terminationGracePeriodSeconds": 25,
        "securityContext": {"runAsNonRoot": True, "runAsUser": 10001, "runAsGroup": 10001,
                            "seccompProfile": {"type": "RuntimeDefault"}},
        "containers": [container], **kw}}


def db_env(key="DB_PASSWORD", name="runtime-password"):
    return [{"name": key, "valueFrom": {"secretKeyRef": {"name": "database", "key": name}}}]


def app(mode):
    return {"name": mode, "image": IMAGE, "imagePullPolicy": "Never", "args": [mode],
            "resources": RES, "env": db_env(), "securityContext": HARD}


def http_probe(path, **kw):
    return {"httpGet": {"path": path, "port": "http"}, "timeoutSeconds": 3, **kw}


def deployment(name, container, replicas):
    template = pod(name, container, topologySpreadConstraints=[
        {"maxSkew": 1, "topologyKey": TOPOLOGY, "whenUnsatisfiable": "ScheduleAnyway",
         "labelSelector": select(name)}],
        affinity={"nodeAffinity": {"requiredDuringSchedulingIgnoredDuringExecution": {
            "nodeSelectorTerms": [{"matchExpressions": [
                {"key": "workload", "operator": "In", "values": ["queue"]}]}]}},
                  "podAntiAffinity": {"preferredDuringSchedulingIgnoredDuringExecution": [
                      {"weight": 50, "podAffinityTerm": {"topologyKey": TOPOLOGY,
                                                        "labelSelector": select(name)}}]}},
        tolerations=[{"key": "pool", "operator": "Equal", "value": "queue", "effect": "NoSchedule"}])
    return spec("Deployment", name, {
        "replicas": replicas, "selector": select(name), "template": template,
        "progressDeadlineSeconds": 120, "revisionHistoryLimit": 3,
        "strategy": {"type": "RollingUpdate", "rollingUpdate": {"maxUnavailable": 0, "maxSurge": 1}},
    }, api="apps/v1")


def net(name, subject, ingress=None, egress=None, namespace=NS):
    p = {}
    if ingress is not None:
        p["ingress"] = ingress
    if egress is not None:
        p["egress"] = egress
    return spec("NetworkPolicy", name, {"podSelector": select(subject) if subject else {},
                "policyTypes": [k.capitalize() for k in p], **p},
                namespace=namespace, api="networking.k8s.io/v1")


def peer(app_label, ns=None):
    p = {"podSelector": select(app_label)}
    if ns:
        p["namespaceSelector"] = {"matchLabels": {"kubernetes.io/metadata.name": ns}}
    return p


def allow(direction, peers, *ports):
    return {direction: peers, "ports": [{"protocol": protocol, "port": port} for protocol, port in ports]}


def objects():
    restricted = {"pod-security.kubernetes.io/enforce": "restricted",
                  "pod-security.kubernetes.io/enforce-version": "v1.33"}
    api = app("api")
    api.update(ports=[{"name": "http", "containerPort": 8080}],
               startupProbe=http_probe("/live", periodSeconds=2, failureThreshold=25),
               readinessProbe=http_probe("/ready", periodSeconds=3, failureThreshold=2),
               livenessProbe=http_probe("/live", periodSeconds=5, failureThreshold=3))
    worker = app("worker")
    worker["env"] += [{"name": "JOB_DELAY", "valueFrom": {"configMapKeyRef": {
        "name": "settings", "key": "worker-delay"}}}]
    pg = {"name": "postgres", "image": POSTGRES, "securityContext": HARD,
          "env": db_env("POSTGRES_PASSWORD", "owner-password") + [{"name": k, "value": v} for k, v in
                  {"POSTGRES_USER": "platform", "POSTGRES_DB": "platform",
                   "PGDATA": "/data/pgdata", "POSTGRES_INITDB_ARGS": "--auth-host=scram-sha-256"}.items()],
          "resources": {"requests": {"cpu": "100m", "memory": "128Mi"},
                        "limits": {"cpu": "750m", "memory": "384Mi"}},
          "ports": [{"name": "postgres", "containerPort": 5432}],
          "volumeMounts": [{"name": "data", "mountPath": "/data"},
                           {"name": "run", "mountPath": "/var/run/postgresql"},
                           {"name": "tmp", "mountPath": "/tmp"}]}
    probe = {"exec": {"command": ["pg_isready", "-h", "127.0.0.1", "-U", "platform"]}}
    pg["startupProbe"] = {**probe, "periodSeconds": 2, "failureThreshold": 45}
    pg["readinessProbe"] = {**probe, "periodSeconds": 3}
    dbpod = pod("db", pg, volumes=[{"name": n, "emptyDir": {}} for n in ("run", "tmp")])
    dbpod["spec"]["securityContext"].update(runAsUser=999, runAsGroup=999, fsGroup=999)
    dbpod["spec"]["nodeSelector"] = {"storage": "local"}
    dbs = spec("StatefulSet", "db",
               {"serviceName": "db-peer", "replicas": 1, "selector": select("db"),
                "template": dbpod, "volumeClaimTemplates": [{
                    "metadata": {"name": "data"}, "spec": {"accessModes": ["ReadWriteOnce"],
                        "storageClassName": "standard", "resources": {"requests": {"storage": "1Gi"}}}}]},
               api="apps/v1")
    monitor = "observability"
    ds = allow("to", [DNS], ("UDP", 53), ("TCP", 53))
    db_out = allow("to", [peer("db")], ("TCP", 5432))
    yield resource("Namespace", NS, namespace=None, labels=restricted)
    yield resource("Namespace", "outsider", namespace=None, labels=restricted)
    yield resource("ServiceAccount", "queue-runtime", {"automountServiceAccountToken": False})
    yield resource("ServiceAccount", "queue-runtime", {"automountServiceAccountToken": False}, namespace="outsider")
    yield resource("ServiceAccount", "settings-reader", {"automountServiceAccountToken": False})
    yield resource("Role", "settings-reader", {"rules": [{"apiGroups": [""],
                    "resources": ["configmaps"], "resourceNames": ["settings"], "verbs": ["get"]}]},
                   api="rbac.authorization.k8s.io/v1")
    yield resource("RoleBinding", "settings-reader", {"subjects": [{"kind": "ServiceAccount",
                      "name": "settings-reader", "namespace": NS}],
                   "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": "settings-reader"}},
                   api="rbac.authorization.k8s.io/v1")
    yield resource("ConfigMap", "settings", {"data": {"worker-delay": "0"}})
    yield spec("ResourceQuota", "lab", {"hard": {"pods": "25", "requests.cpu": "5", "limits.cpu": "10",
                     "requests.memory": "2Gi", "limits.memory": "5Gi", "persistentvolumeclaims": "2"}})
    yield spec("LimitRange", "defaults", {"limits": [{"type": "Container",
                     "default": {"cpu": "250m", "memory": "128Mi"},
                     "defaultRequest": {"cpu": "25m", "memory": "32Mi"}}]})
    yield dbs
    for name in ("db", "db-peer", "api"):
        target = "db" if name.startswith("db") else "api"
        port = 5432 if target == "db" else 8080
        service_spec = {"selector": {"app": target}, "ports": [{"port": port, "targetPort": port}]}
        if name == "db-peer":
            service_spec["clusterIP"] = "None"
        yield spec("Service", name, service_spec)
    yield deployment("api", api, 2)
    yield deployment("worker", worker, 1)
    migrator = app("migrate")
    migrator["env"] = db_env(name="owner-password") + [{"name": "DB_USER", "value": "platform"}]
    yield spec("Job", "migrate", {"backoffLimit": 3, "activeDeadlineSeconds": 100,
          "template": pod("migrate", migrator, restartPolicy="OnFailure")}, api="batch/v1")
    report = app("report")
    report["command"] = ["python", "client.py", "http://api:8080", "get", "/ready", "200"]
    report.pop("args")
    report.pop("env")
    yield spec("CronJob", "availability-sample", {"schedule": "*/5 * * * *", "concurrencyPolicy": "Forbid",
          "successfulJobsHistoryLimit": 1, "failedJobsHistoryLimit": 1,
          "jobTemplate": {"spec": {"backoffLimit": 0, "activeDeadlineSeconds": 50,
          "template": pod("client", report, restartPolicy="Never")}}}, api="batch/v1")
    yield spec("PodDisruptionBudget", "api", {"minAvailable": 1, "selector": select("api")}, api="policy/v1")
    yield spec("Ingress", "queue", {"ingressClassName": "traefik", "rules": [{
        "host": "queue.lab.test", "http": {"paths": [{"path": p, "pathType": "Prefix",
        "backend": {"service": {"name": "api", "port": {"number": 8080}}}}
        for p in ("/live", "/jobs")]}}]}, api="networking.k8s.io/v1")
    yield net("default-deny", None, [], [])
    named_peer = {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "edge"}},
                  "podSelector": {"matchLabels": {"app.kubernetes.io/name": "traefik"}}}
    yield net("api", "api", [allow("from", [peer("client"), peer("prometheus", monitor), named_peer],
                                 ("TCP", 8080))], [ds, db_out])
    yield net("database", "db", [allow("from", [peer(n) for n in ("api", "worker", "migrate", "restore")],
                                      ("TCP", 5432))])
    for name in ("worker", "migrate", "restore"):
        yield net(name, name, egress=[ds, db_out])
    yield net("client", "client", egress=[ds, allow("to", [peer("api")], ("TCP", 8080))])
    for namespace in (NS, "outsider"):
        container = app("client")
        container.pop("env")
        container["command"] = ["python", "-c", "import time; time.sleep(3600)"]
        container.pop("args")
        p = pod("client", container)
        yield spec("Pod", "client", p["spec"], namespace=namespace, labels=labels("client"))


def hpa():
    return spec("HorizontalPodAutoscaler", "worker",
                {"scaleTargetRef": {"apiVersion": "apps/v1", "kind": "Deployment", "name": "worker"},
                 "minReplicas": 1, "maxReplicas": 3, "metrics": [{"type": "Resource",
                 "resource": {"name": "cpu", "target": {"type": "Utilization", "averageUtilization": 65}}}],
                 "behavior": {"scaleDown": {"stabilizationWindowSeconds": 45}}}, api="autoscaling/v2")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("output", type=Path)
    opt = p.parse_args()
    root = opt.output
    for d in ("base", "overlays/ci"):
        (root / d).mkdir(parents=True, exist_ok=True)
    def write(path, value):
        (root / path).write_text(json.dumps(value, indent=2) + "\n")
    k = {"apiVersion": "kustomize.config.k8s.io/v1beta1", "kind": "Kustomization"}
    base = []
    for i, item in enumerate(objects()):
        filename = f'{i:02}-{item["metadata"]["name"]}.json'
        write("base/" + filename, item)
        base.append(filename)
    write("base/kustomization.yaml", {**k, "resources": base})
    write("overlays/ci/kustomization.yaml", {**k, "resources": ["../../base"],
        "patches": [{"target": {"kind": "ConfigMap", "name": "settings"},
                     "patch": '[{"op":"replace","path":"/data/worker-delay","value":"1"}]'}]})
    write("hpa.json", hpa())


if __name__ == "__main__":
    main()
