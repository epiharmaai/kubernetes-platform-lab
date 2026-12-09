#!/usr/bin/env bash
# Only create/use a newly created local kind cluster. No ambient kubectl context.
set -Eeuo pipefail

EVIDENCE="${EVIDENCE:-$PWD/evidence}"
mkdir -p "$EVIDENCE"
: "${KUBECONFIG:?set a dedicated KUBECONFIG under RUNNER_TEMP or mktemp}"
: "${LAB_CLUSTER:?set LAB_CLUSTER to a fresh queue-lab-* name}"
[[ $LAB_CLUSTER =~ ^queue-lab-[a-z0-9-]+$ && $KUBECONFIG = /* ]]
k() { kubectl --kubeconfig "$KUBECONFIG" --context "kind-$LAB_CLUSTER" --request-timeout=150s "$@"; }
ns() { k -n queue-lab "$@"; }
require_cluster() {
  test -s "$KUBECONFIG.owner"
  test "$(cat "$KUBECONFIG.owner")" = "$(k get ns kube-system -o jsonpath='{.metadata.uid}')"
  kind get clusters | grep -Fxq "$LAB_CLUSTER"
}
wait_for() {
  local describe=$1 limit=$2 deadline=$((SECONDS + $2)); shift 2
  while (( SECONDS < deadline )); do
    if "$@"; then return 0; fi
    sleep 2
  done
  echo "Timed out: $describe (${limit}s)" >&2; return 1
}
note() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$EVIDENCE/timeline.txt"; }
client() { ns exec client -- python client.py http://api:8080 "$@"; }
outsider() { k -n outsider exec client -- python client.py http://api:8080 "$@"; }
db() { ns exec db-0 -- "$@"; }
dbin() { ns exec -i db-0 -- "$@"; }
query() { db psql -X -U platform -d platform -At -v ON_ERROR_STOP=1 -c "$1"; }
endpoint_count() {
  ns get endpointslices -l kubernetes.io/service-name=api -o json |
      python -c 'import json,sys; print(sum(1 for s in (json.load(sys.stdin).get("items") or []) for e in (s.get("endpoints") or []) if (e.get("conditions") or {}).get("ready") is True))'
}
has_endpoint() { [[ $(endpoint_count) -ge 1 ]]; }
no_endpoint() { [[ $(endpoint_count) -eq 0 ]]; }
database_ready() { ns rollout status statefulset/db --timeout=120s; }
db_replaced() { local uid; uid="$(ns get pod db-0 -o jsonpath='{.metadata.uid}' 2>/dev/null)" && [[ -n "$uid" && "$uid" != "$1" ]]; }
clean() {
  [[ -f "$KUBECONFIG.created" && $(cat "$KUBECONFIG.created") == "$LAB_CLUSTER" ]] || return 0
  kind delete cluster --name "$LAB_CLUSTER"
  rm -f "$KUBECONFIG" "$KUBECONFIG.owner" "$KUBECONFIG.created"
}

bootstrap() {
  test ! -e "$KUBECONFIG" && test ! -e "$KUBECONFIG.created"
  ! kind get clusters | grep -Fxq "$LAB_CLUSTER" || { echo "cluster already exists" >&2; return 1; }
  printf '%s\n' "$LAB_CLUSTER" > "$KUBECONFIG.created"
  cat > "$EVIDENCE/kind-config.yaml" <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking:
  disableDefaultCNI: true
  podSubnet: 192.168.0.0/16
nodes:
  - role: control-plane
  - role: worker
  - role: worker
EOF
  # kind 0.29.0 default image is Kubernetes 1.33.1 (override is explicitly versioned).
  kind create cluster --name "$LAB_CLUSTER" --kubeconfig "$KUBECONFIG" \
      --config "$EVIDENCE/kind-config.yaml" --image kindest/node:v1.33.1@sha256:050072256b9a903bd914c0b2866828150cb229cea0efe5892e2b644d5dd3b34f --retain
  k get ns kube-system -o jsonpath='{.metadata.uid}' > "$KUBECONFIG.owner"
  # Calico's stock manifest is for this exact pod CIDR, uses kube-proxy and enforces policy.
  k apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.30.3/manifests/calico.yaml
  k -n kube-system rollout status ds/calico-node --timeout=240s
  k wait node --all --for=condition=Ready --timeout=150s
  k -n kube-system rollout status deploy/coredns --timeout=100s
  k -n local-path-storage rollout status deploy/local-path-provisioner --timeout=100s
  local a="$LAB_CLUSTER-worker" b="$LAB_CLUSTER-worker2"
  k label nodes "$a" "$b" workload=queue
  # The host-path volume binds to the designated untainted worker.
  k label node "$a" storage=local
  k taint node "$b" pool=queue:NoSchedule
  k get nodes --show-labels > "$EVIDENCE/nodes.txt"
  k -n kube-system get ds calico-node -o wide > "$EVIDENCE/cni.txt"
  note "Named three-node kind cluster ready with Calico"
}

install_edge() {
  for n in queue-lab outsider; do
    k create ns "$n"
    k label ns "$n" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=v1.33
  done
  # Minimal native Kubernetes Ingress provider; no LoadBalancer, CRDs, Gateway or public endpoint.
  k apply -f edge.yaml
  k -n edge rollout status deploy/traefik --timeout=125s
}

load_app_image() {
  [[ ${LAB_IMAGE_TAG:?} =~ ^[a-z0-9][a-z0-9._-]{0,40}$ ]]
  docker build --tag "queue-lab:$LAB_IMAGE_TAG" .
  kind load docker-image --name "$LAB_CLUSTER" "queue-lab:$LAB_IMAGE_TAG"
}

deploy_app() {
  load_app_image
  builddir="$(mktemp -d)"
  python manifests.py "$builddir"
  k kustomize "$builddir/base" > "$EVIDENCE/base-rendered.yaml"
  k kustomize "$builddir/overlays/ci" > "$EVIDENCE/ci-rendered.yaml"
  diff -q "$EVIDENCE/base-rendered.yaml" "$EVIDENCE/ci-rendered.yaml" && return 1
  # Token generated per invocation. Never pass via workflow output or save in evidence.
  python -c 'import json,secrets; print(json.dumps({"apiVersion":"v1","kind":"Secret","metadata":{"name":"database","namespace":"queue-lab"},"stringData":{"owner-password":secrets.token_urlsafe(32),"runtime-password":secrets.token_urlsafe(32)}}))' |
      ns create -f -
  # Dry-run cannot see a ServiceAccount that was only dry-run in the same stream.
  for file in "$builddir"/base/*-queue-runtime.json; do k apply -f "$file"; done
  k apply --dry-run=server -k "$builddir/overlays/ci" >/dev/null
  # Install with the schema job held until the runtime login has been created.
  kubectl kustomize "$builddir/overlays/ci" |
    awk 'BEGIN{RS="---\n";ORS=""} {if ($0 !~ /kind: Job\n/) printf "%s---\n",$0}' |
    k apply -f -
  cp "$builddir/hpa.json" "$EVIDENCE/hpa-spec.json"
  database_ready
  ns get secret database -o jsonpath='{.data.runtime-password}' | base64 --decode |
    python -c "import re,sys; p=sys.stdin.read(); assert re.fullmatch(r'[A-Za-z0-9_-]+',p); print(\"CREATE ROLE queue_runtime LOGIN PASSWORD '\"+p+\"';\")" |
    dbin psql -q -X -U platform -d platform -v ON_ERROR_STOP=1
  ns apply -f "$(grep -l '"kind": "Job"' "$builddir"/base/*.json)"
  rm -r "$builddir"
  ns wait job/migrate --for=condition=Complete --timeout=120s
  ns rollout status deployment/api --timeout=120s
  ns rollout status deployment/worker --timeout=120s
  ns wait pod/client --for=condition=Ready --timeout=90s
  k -n outsider wait pod/client --for=condition=Ready --timeout=90s
  ns get pods -l app=api -o wide | tee "$EVIDENCE/api-placement.txt"
  ns get pods -l app=api -o json | python -c 'import json,sys; assert len({p["spec"]["nodeName"] for p in json.load(sys.stdin)["items"]}) == 2'
  ns create job probe-once --from=cronjob/availability-sample
  ns wait job/probe-once --for=condition=Complete --timeout=70s
}

access_checks() {
  note "Restricted readiness, network isolation and RBAC checks"
  client get /ready 200
  client tcp api 8080 allow
  client tcp db 5432 deny
  outsider tcp api.queue-lab.svc.cluster.local 8080 deny
  outsider tcp db.queue-lab.svc.cluster.local 5432 deny
  [[ $(ns auth can-i list secrets --as=system:serviceaccount:queue-lab:queue-runtime || true) == no ]]
  [[ $(ns auth can-i get configmap/settings --as=system:serviceaccount:queue-lab:settings-reader) == yes ]]
  [[ $(k -n outsider auth can-i get configmap/settings --as=system:serviceaccount:queue-lab:settings-reader || true) == no ]]
  if ns run forbidden --image=postgres:17.5-bookworm --privileged --dry-run=server \
      > "$EVIDENCE/admission.txt" 2>&1; then
    echo "Expected Pod Security rejection" >&2; return 1
  fi
  grep -F 'violates PodSecurity' "$EVIDENCE/admission.txt"
  k -n edge port-forward svc/traefik 18081:80 > "$EVIDENCE/ingress-forward.txt" 2>&1 & local fpid=$!
  trap 'kill "$fpid" 2>/dev/null || true' RETURN
  ingress_live() {
    local status
    status="$(curl -sS --max-time 3 -o "$EVIDENCE/ingress-live.json" -w '%{http_code}'       -H 'Host: queue.lab.test' http://127.0.0.1:18081/live 2>> "$EVIDENCE/ingress-probes.txt")" || return 1
    printf '%s %s\n' "$(date -u +%FT%TZ)" "$status" >> "$EVIDENCE/ingress-probes.txt"
    [[ $status == 200 ]]
  }
  wait_for ingress 55 ingress_live
  [[ $(curl -sS --max-time 3 -w '%{http_code}' -o /dev/null -H 'Host: queue.lab.test' http://127.0.0.1:18081/metrics) == 404 ]]
  kill "$fpid"
  wait "$fpid" || true
  trap - RETURN
}

bad_rollout() {
  note "01 readiness failure: old pods remain ready during failed rollout"
  client get /ready 200
  ns patch deployment api --type=json -p '[{"op":"replace","path":"/spec/progressDeadlineSeconds","value":45},{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/path","value":"/not-ready"}]'
  if ns rollout status deployment/api --timeout=75s > "$EVIDENCE/rollout.txt" 2>&1; then
    echo "Broken readiness rollout unexpectedly available"; return 1
  fi
  [[ $(ns get deploy api -o jsonpath='{.status.conditions[?(@.type=="Progressing")].reason}') == ProgressDeadlineExceeded ]]
  ns describe pod -l app=api > "$EVIDENCE/rollout-pods.txt"
  client get /ready 200
  ns rollout undo deployment/api
  ns patch deployment api --type=merge -p '{"spec":{"progressDeadlineSeconds":120}}'
  ns rollout status deployment/api --timeout=85s
  client get /ready 200
  note "01 recovered without losing the ready service"
}

scheduler() {
  note "02 unschedulable batch pod, required placement and taint assertions"
  ns get pod client -o json | python -c '
import json,sys
d=json.load(sys.stdin)
d["metadata"]={"name":"placement","namespace":"queue-lab"}
d.pop("status",None)
for k in ["nodeName","priority","preemptionPolicy"]: d["spec"].pop(k,None)
d["spec"]["nodeSelector"]={"workload":"queue","scenario":"placement"}
d["spec"]["tolerations"]=[{"key":"pool","operator":"Equal","value":"queue","effect":"NoSchedule"}]
print(json.dumps(d))' | ns apply -f -
  unsched() { [[ $(ns get pod placement -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}') == Unschedulable ]]; }
  wait_for Unschedulable 45 unsched
  ns describe pod placement > "$EVIDENCE/placement-failure.txt"
  grep -iE 'affinity|selector' "$EVIDENCE/placement-failure.txt"
  k label node "$LAB_CLUSTER-worker2" scenario=placement
  ns wait pod/placement --for=condition=Ready --timeout=85s
  [[ $(ns get pod placement -o jsonpath='{.spec.nodeName}') == "$LAB_CLUSTER-worker2" ]]
  ns delete pod placement --wait=true --timeout=50s
  k label node "$LAB_CLUSTER-worker2" scenario-
  client get /ready 200
  note "02 recovered by adding the intended label; kept the taint and selector"
}

missing_endpoints() {
  note "03 incorrect Service selector, with healthy Pods and zero endpoints"
  wait_for initial-endpoints 25 has_endpoint
  ns patch service api --type=json -p '[{"op":"replace","path":"/spec/selector/app","value":"not-the-api"}]'
  wait_for empty-endpoints 40 no_endpoint
  ns get endpointslices -l kubernetes.io/service-name=api -o wide > "$EVIDENCE/no-endpoints.txt"
  ns rollout status deploy/api --timeout=20s
  ns patch service api --type=json -p '[{"op":"replace","path":"/spec/selector/app","value":"api"}]'
  wait_for recovered-endpoints 40 has_endpoint
  client get /ready 200
  note "03 EndpointSlice controller repopulated healthy endpoints"
}

policy_fault() {
  note "04 wrong NetworkPolicy peer blocks reachable service, DNS succeeds"
  client tcp api 8080 allow
  ns patch networkpolicy client --type=json -p '[{"op":"replace","path":"/spec/egress/1/to/0/podSelector/matchLabels/app","value":"wrong-backend"}]'
  wait_for cut-network 30 client tcp api 8080 deny
  ns get networkpolicy client -o yaml > "$EVIDENCE/policy-fault.yaml"
  ns patch networkpolicy client --type=json -p '[{"op":"replace","path":"/spec/egress/1/to/0/podSelector/matchLabels/app","value":"api"}]'
  wait_for restored-network 30 client tcp api 8080 allow
  outsider tcp api.queue-lab.svc.cluster.local 8080 deny
  note "04 corrected one selector, verified both allowed and denied paths"
}

worker_interrupt() {
  note "05 kill active worker mid-transaction, verify replay and idempotency"
  ns patch deployment worker --type=json -p '[{"op":"replace","path":"/spec/template/spec/containers/0/env/1","value":{"name":"JOB_DELAY","value":"12"}}]' 
  ns rollout status deployment/worker --timeout=90s
  local worker
  worker="$(ns get pod -l app=worker --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')"
  client post example abc 202
  # Match the actual claimed log before forcing the container to stop from its kind node.
  claim() { ns logs "$worker" --tail=20 | grep -Fq '"event":"claimed","id":"example"'; }
  wait_for in-flight-claim 15 claim
  [[ $(query "select count(*) from jobs where id='example' and done_at is null") == 1 ]]
  local node container
  node=$(ns get pod "$worker" -o jsonpath='{.spec.nodeName}')
  container=$(ns get pod "$worker" -o jsonpath='{.status.containerStatuses[0].containerID}')
  [[ "$node" == "$LAB_CLUSTER"-worker* && "$container" =~ ^containerd://[a-f0-9]{64}$ ]]
  docker exec "$node" crictl stop --timeout 0 "${container#containerd://}"
  killed() { [[ $(ns get pod "$worker" -o jsonpath='{.status.containerStatuses[0].lastState.terminated.exitCode}') == 137 ]]; }
  wait_for confirmed-worker-kill 60 killed
  ns get pod "$worker" -o jsonpath='{.status.containerStatuses[0].lastState.terminated}' > "$EVIDENCE/worker-termination.json"
  ns patch deployment worker --type=json -p '[{"op":"replace","path":"/spec/template/spec/containers/0/env/1","value":{"name":"JOB_DELAY","valueFrom":{"configMapKeyRef":{"name":"settings","key":"worker-delay"}}}}]' 
  ns rollout status deployment/worker --timeout=90s
  client wait example ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
  client post example abc 200
  client post example xyz 409
  [[ $(query "select count(*) from jobs where id='example' and done_at is not null") == 1 ]]
  note "05 replay completed once; same id/different input rejected"
}

recovery() {
  note "06 database Pod replacement, then logical data loss and verified restore"
  local uid pv start tempfile
  uid="$(ns get pod db-0 -o jsonpath='{.metadata.uid}')"
  pv="$(ns get pvc data-db-0 -o jsonpath='{.spec.volumeName}')"
  ns delete pod db-0 --timeout=50s
  wait_for new-db-pod 80 db_replaced "$uid"
  database_ready
  [[ "$pv" = "$(ns get pvc data-db-0 -o jsonpath='{.spec.volumeName}')" ]]
  wait_for api-after-db 40 client get /ready 200
  client wait example ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
  tempfile="$(mktemp)"
  db pg_dump -U platform -d platform --format=custom --no-owner --no-acl > "$tempfile"
  test -s "$tempfile"
  query "select id, payload, checksum from jobs order by id" > "$EVIDENCE/data-before.tsv"
  ns scale deployment/worker --replicas=0
  ns rollout status deployment/worker --timeout=70s
  query "truncate jobs"
  client get /jobs/example 404
  [[ $(query "select count(*) from jobs") == 0 ]]
  start="$(date +%s)"
  dbin pg_restore -U platform -d platform --data-only --single-transaction --exit-on-error < "$tempfile"
  rm -f "$tempfile"
  query "select id, payload, checksum from jobs order by id" > "$EVIDENCE/data-after.tsv"
  cmp "$EVIDENCE/data-before.tsv" "$EVIDENCE/data-after.tsv"
  client wait example ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
  ns scale deployment/worker --replicas=1
  ns rollout status deployment/worker --timeout=70s
  note "06 restored exact records and verified through API; restore+verification $(( $(date +%s)-start ))s"
}

extended() {
  source ./extended.sh
}

diagnostics() {
  k get pods -A -o wide > "$EVIDENCE/final-pods.txt"
  if k get namespace queue-lab >/dev/null 2>&1; then
    k -n queue-lab get events --sort-by=.metadata.creationTimestamp > "$EVIDENCE/events.txt"
    ns get sts,deploy,pvc,pdb,svc,endpointslice,hpa -o wide > "$EVIDENCE/workloads.txt"
  fi
  if k get namespace flux-system >/dev/null 2>&1; then
    k -n flux-system get gitrepositories,kustomizations -o yaml > "$EVIDENCE/flux-status.yaml" || true
    for c in source-controller kustomize-controller; do
      k -n flux-system logs "deployment/$c" --tail=80 > "$EVIDENCE/$c.log" || true
    done
  fi
  if k get namespace edge >/dev/null 2>&1; then k -n edge logs deployment/traefik --tail=150 > "$EVIDENCE/traefik.log" || true; fi
  for c in api worker; do ns logs "deployment/$c" --tail=150 > "$EVIDENCE/$c.log" || true; done
}
case "${1:-}" in
  up) bootstrap; require_cluster; install_edge; deploy_app;;
  up-gitops) bootstrap; require_cluster; load_app_image;;
  verify) require_cluster; access_checks; bad_rollout; scheduler; missing_endpoints; policy_fault; worker_interrupt; recovery;;
  extended) require_cluster; extended;;
  gitops) require_cluster; LAB_EXTENDED_STAGE=gitops extended;;
  diagnostics) require_cluster && diagnostics;;
  down) clean;;
  *) echo "Use up, up-gitops, verify, extended, gitops, diagnostics or down" >&2; exit 2;;
esac
