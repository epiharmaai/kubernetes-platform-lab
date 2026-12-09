# Sourced by platform.sh after its cluster ownership checks.
observability() {
  k apply -f monitoring.yaml
  k -n observability rollout status deployment/prometheus --timeout=100s
  k -n observability port-forward svc/prometheus 19090:9090 > "$EVIDENCE/prom-forward.txt" 2>&1 &
  PROM_PID=$!
  export PROMETHEUS=http://127.0.0.1:19090
  prom_healthy() { curl -fsS --max-time 5 "$PROMETHEUS/-/ready" >/dev/null; }
  wait_for prometheus 45 prom_healthy
  prom_evidence() { curl -fsSG --max-time 5 --data-urlencode "query=$1" "$PROMETHEUS/api/v1/query"; }
  scrape_available() {
    prom_evidence 'sum(up{job="queue-api"})' |
      python -c 'import json,sys; v=json.load(sys.stdin)["data"]["result"]; sys.exit(not (v and float(v[0]["value"][1]) > 0))'
  }
  wait_for api-scrape 45 scrape_available
  ns scale deployment/worker --replicas=0
  ns rollout status deployment/worker --timeout=80s
  client post alert-example exercise 202
  alert_active() {
    prom_evidence 'ALERTS{alertname="QueueJobStalled",alertstate="firing"}' |
      python -c 'import json,sys; sys.exit(not json.load(sys.stdin)["data"]["result"])'
  }
  wait_for alert-firing 65 alert_active
  prom_evidence 'ALERTS{alertname="QueueJobStalled"}' > "$EVIDENCE/alert-firing.json"
  ns scale deployment/worker --replicas=1
  ns rollout status deployment/worker --timeout=80s
  alert_clear() {
    prom_evidence 'ALERTS{alertname="QueueJobStalled",alertstate="firing"}' |
      python -c 'import json,sys; sys.exit(bool(json.load(sys.stdin)["data"]["result"]))'
  }
  wait_for alert-cleared 70 alert_clear
  prom_evidence 'max(lab_queue_oldest_seconds)' > "$EVIDENCE/alert-cleared.json"
  note "Observed a firing and clearing Prometheus alert"
}

scale_experiment() {
  k apply -f https://github.com/kubernetes-sigs/metrics-server/releases/download/v0.8.0/components.yaml
  k -n kube-system patch deployment metrics-server --type=json -p \
    '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
  k -n kube-system rollout status deploy/metrics-server --timeout=125s
  k wait apiservice/v1beta1.metrics.k8s.io --for=condition=Available --timeout=125s
  ns set env deployment/worker JOB_DELAY=0 JOB_CPU_MS=250
  ns rollout status deployment/worker --timeout=85s
  k apply -f "$EVIDENCE/hpa-spec.json"
  client load 960 hpa | tee "$EVIDENCE/load.json"
  sample_scale() {
    local event
    event="$(ns get hpa worker -o json)" || return 1
    printf '%s' "$event" | python -c '
import datetime,json,sys
obj=json.load(sys.stdin)["status"]
obj["observedAt"]=datetime.datetime.now(datetime.timezone.utc).isoformat()
print(json.dumps(obj,separators=(",",":")))' >> "$EVIDENCE/scale.jsonl"
    ns top pod -l app=worker --no-headers >> "$EVIDENCE/worker-cpu.txt" 2>/dev/null || true
    local ready
    ready="$(ns get deployment worker -o jsonpath='{.status.readyReplicas}')" || return 1
    [[ -n "$ready" && "$ready" -le 3 && "$ready" -eq "$1" ]]
  }
  wait_for scale-up-to-three 180 sample_scale 3
  wait_for scale-down-to-one 300 sample_scale 1
  test "$(query "select count(*) from jobs where id like 'hpa-%' and done_at is null")" = 0
  query "select count(*), round(extract(epoch from (max(done_at)-min(created_at)))::numeric,2), round(percentile_cont(.95) within group (order by extract(epoch from done_at-created_at))::numeric,2) from jobs where id like 'hpa-%'" > "$EVIDENCE/completion-stats.tsv"
  prom_evidence 'histogram_quantile(0.95,sum by (le)(rate(lab_request_seconds_bucket[1m])))' > "$EVIDENCE/p95.json"
  note "Observed bounded 1 → 3 → 1 worker scale; measured load and completion"
}

gitops_experiment() {
  local bind mirror work commit
  : "${FLUX_BIN:?set FLUX_BIN to the pinned Flux executable}"
  note "Preparing the local Flux Git mirror"
  # kind may create a dual-stack bridge; IPAM entries have no stable ordering.
  bind=$(docker network inspect kind | python -c '
import ipaddress, json, sys
configs = json.load(sys.stdin)[0]["IPAM"]["Config"]
addresses = [ipaddress.ip_address(x["Gateway"]) for x in configs if x.get("Gateway")]
v4 = next((str(x) for x in addresses if x.version == 4), None)
if v4 is None:
    sys.exit("kind bridge has no IPv4 gateway for the temporary Git mirror")
print(v4)')
  [[ "$bind" =~ ^[0-9.]+$ ]]
  printf 'kind IPv4 bridge gateway: %s\n' "$bind" > "$EVIDENCE/git-network.txt"
  mirror=$(mktemp -d)
  work=$(mktemp -d)
  git init --initial-branch=main "$work"
  git -C "$work" config user.email "fixture@example.invalid"
  git -C "$work" config user.name "Queue Lab fixture"
  git init --bare --initial-branch=main "$mirror/repo.git"
  git -C "$work" remote add mirror "$mirror/repo.git"
  write_revision() {
    python gitops-spec.py "$1" > "$work/deployment.yaml"
    git -C "$work" add deployment.yaml
    git -C "$work" commit -m "Fixture desired state: $1"
    git -C "$work" push mirror main
  }
  write_revision v1
  python git_http.py "$mirror" "$bind" 18083 > "$EVIDENCE/git-mirror.txt" 2>&1 &
  GIT_PID=$!
  git_ref() { GIT_TERMINAL_PROMPT=0 git ls-remote "http://$bind:18083/repo.git" refs/heads/main; }
  wait_for git-protocol 25 git_ref
  "$FLUX_BIN" install --export --components=source-controller,kustomize-controller |
    k apply --server-side -f -
  k -n flux-system rollout status deploy/source-controller --timeout=120s
  k -n flux-system rollout status deploy/kustomize-controller --timeout=120s
  cat <<EOF | k apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: gitops-demo
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.33
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: queue-reconciler
  namespace: flux-system
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: reconcile-demo
  namespace: gitops-demo
rules:
  - apiGroups: ["apps"]
    resources: ["deployments", "replicasets"]
    verbs: ["get", "list", "watch", "create", "patch", "update", "delete"]
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: reconcile-demo
  namespace: gitops-demo
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: reconcile-demo
subjects:
  - kind: ServiceAccount
    name: queue-reconciler
    namespace: flux-system
---
apiVersion: source.toolkit.fluxcd.io/v1
kind: GitRepository
metadata:
  name: demo
  namespace: flux-system
spec:
  interval: 10s
  url: http://$bind:18083/repo.git
  ref:
    branch: main
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: demo
  namespace: flux-system
spec:
  interval: 10s
  retryInterval: 10s
  path: ./
  prune: true
  wait: true
  timeout: 55s
  serviceAccountName: queue-reconciler
  sourceRef:
    kind: GitRepository
    name: demo
EOF
  reconcile_ok() {
    local rev state
    rev=$(k -n flux-system get kustomization demo -o jsonpath='{.status.lastAppliedRevision}')
    state=$(k -n flux-system get kustomization demo -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
    [[ "$rev" == *"$1" && "$state" == True ]]
  }
  current_version() {
    [[ "$(k -n gitops-demo get deployment gitops-example -o jsonpath='{.spec.template.metadata.annotations.queue-lab/revision}')" == "$1" ]]
  }
  git_state() {
    k -n flux-system get gitrepository demo -o json > "$EVIDENCE/git-source-$1.json"
    k -n flux-system get kustomization demo -o json > "$EVIDENCE/git-sync-$1.json"
  }
  wait_for flux-initial 135 reconcile_ok "$(git -C "$work" rev-parse HEAD)"
  wait_for revision-v1 20 current_version v1
  git_state initial
  write_revision v2
  wait_for flux-change 120 reconcile_ok "$(git -C "$work" rev-parse HEAD)"
  wait_for revision-v2 20 current_version v2
  git_state changed
  k -n gitops-demo scale deploy/gitops-example --replicas=2
  corrected() { [[ "$(k -n gitops-demo get deploy gitops-example -o jsonpath='{.spec.replicas}')" == 1 ]]; }
  wait_for flux-drift 70 corrected
  git_state drift-corrected
  write_revision broken
  bad_revision() {
    local rev ready
    rev=$(k -n flux-system get kustomization demo -o jsonpath='{.status.lastAttemptedRevision}')
    ready=$(k -n flux-system get kustomization demo -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}')
    [[ "$rev" == *"$1" && "$ready" == HealthCheckFailed ]]
  }
  wait_for flux-unhealthy 130 bad_revision "$(git -C "$work" rev-parse HEAD)"
  git_state unhealthy
  git -C "$work" revert --no-edit HEAD
  git -C "$work" push mirror main
  wait_for flux-revert 130 reconcile_ok "$(git -C "$work" rev-parse HEAD)"
  current_version v2
  git_state reverted
  git -C "$work" log --oneline > "$EVIDENCE/git-fixture-history.txt"
  note "Observed Flux initial sync, revision update, drift correction, failed health and Git revert"
}

trap 'for pid in ${PROM_PID:-} ${GIT_PID:-}; do kill "$pid" 2>/dev/null || true; done' EXIT
if [[ "${LAB_EXTENDED_STAGE:-all}" != gitops ]]; then
  observability
  scale_experiment
fi
gitops_experiment
