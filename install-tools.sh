#!/usr/bin/env bash
set -Eeuo pipefail
out="${1:?target bin directory}"
suite="${2:?suite}"
mkdir -p "$out"
fetch() { curl -fLSs --retry 2 --retry-delay 2 --connect-timeout 15 --max-time 100 "$1" -o "$2"; }
kurl=https://dl.k8s.io/release/v1.33.1/bin/linux/amd64/kubectl
fetch "$kurl" "$out/kubectl"
fetch "$kurl.sha256" "$out/kubectl.sha256"
printf '%s  %s\n' "$(cat "$out/kubectl.sha256")" "$out/kubectl" | sha256sum --check -
chmod 755 "$out/kubectl"
dir=$(mktemp -d)
trap 'rm -r "$dir"' EXIT
kubeconform=https://github.com/yannh/kubeconform/releases/download/v0.7.0
fetch "$kubeconform/kubeconform-linux-amd64.tar.gz" "$dir/kubeconform-linux-amd64.tar.gz"
fetch "$kubeconform/CHECKSUMS" "$dir/kubeconform-checksums"
(cd "$dir"; grep -E '[[:space:]]kubeconform-linux-amd64.tar.gz$' kubeconform-checksums | sha256sum --check -)
tar -xzf "$dir/kubeconform-linux-amd64.tar.gz" -C "$out" kubeconform
if [[ $suite != static ]]; then
  fetch https://kind.sigs.k8s.io/dl/v0.29.0/kind-linux-amd64 "$out/kind"
  fetch https://kind.sigs.k8s.io/dl/v0.29.0/kind-linux-amd64.sha256sum "$dir/kind.sum"
  printf '%s  %s\n' "$(awk 'NR==1 {print $1}' "$dir/kind.sum")" "$out/kind" | sha256sum --check -
  chmod 755 "$out/kind"
fi
archive() {
  local org=$1 project=$2 version=$3 name="${2}_${3}_linux_amd64.tar.gz"
  local base="https://github.com/$org/$project/releases/download/v$version"
  fetch "$base/$name" "$dir/$name"
  fetch "$base/${project}_${version}_checksums.txt" "$dir/$project.sum"
  (cd "$dir"; grep -F "$name" "$dir/$project.sum" | sha256sum --check -)
  tar -xzf "$dir/$name" -C "$out" "$project"
}
if [[ $suite == extended || $suite == gitops ]]; then
  flux=https://github.com/fluxcd/flux2/releases/download/v2.6.4
  fetch "$flux/flux_2.6.4_linux_amd64.tar.gz" "$dir/flux_2.6.4_linux_amd64.tar.gz"
  fetch "$flux/flux_2.6.4_checksums.txt" "$dir/flux.sum"
  (cd "$dir"; grep -F flux_2.6.4_linux_amd64.tar.gz flux.sum | sha256sum --check -)
  tar -xzf "$dir/flux_2.6.4_linux_amd64.tar.gz" -C "$out" flux
fi
if [[ $suite == extended ]]; then
  archive anchore syft 1.32.0
  archive anchore grype 0.104.1
fi
