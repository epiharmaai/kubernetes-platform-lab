#!/usr/bin/env bash
set -Eeuo pipefail
: "${EVIDENCE:?}"
mkdir -p "$EVIDENCE"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
for script in platform.sh extended.sh install-tools.sh; do bash -n "$script"; done
python3 -m venv "$scratch/venv"
"$scratch/venv/bin/python" -m pip --disable-pip-version-check install -r requirements.txt
"$scratch/venv/bin/python" -m unittest -v 2>&1 | tee "$EVIDENCE/unit-tests.txt"
python3 manifests.py "$scratch/rendered"
kubectl kustomize "$scratch/rendered/base" > "$EVIDENCE/base-rendered.yaml"
kubectl kustomize "$scratch/rendered/overlays/ci" > "$EVIDENCE/ci-rendered.yaml"
kubeconform -strict -summary -kubernetes-version 1.33.1 "$EVIDENCE/base-rendered.yaml" \
  "$EVIDENCE/ci-rendered.yaml" "$scratch/rendered/hpa.json" edge.yaml monitoring.yaml | tee "$EVIDENCE/schema.txt"
