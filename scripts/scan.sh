#!/usr/bin/env bash
# Security scan of what ArgoCD applies (third-party Helm charts included) and
# of the Terraform code. Fails on any HIGH or CRITICAL finding that is not
# accepted, with its reason, in .trivyignore.yaml.
# Needs docker. Usage: scripts/scan.sh [cluster]   (default: example)
set -euo pipefail

trivy_image=aquasec/trivy:0.70.0@sha256:be1190afcb28352bfddc4ddeb71470835d16462af68d310f9f4bca710961a41e

root=$(cd "$(dirname "$0")/.." && pwd)
cluster=${1:-example}
out=$(mktemp -d)
trap 'rm -r -- "$out"' EXIT
mkdir "$out/platform" "$out/terraform"

for dir in "$root"/platform/*/; do
  name=$(basename "$dir")
  [[ -f "$dir/kustomization.yaml" ]] || continue
  "$root/scripts/render.sh" "$cluster" "platform/$name" >"$out/platform/$name.yaml"
done
# The code only: a local plan or state holds real values.
cp "$root"/terraform/*.tf "$out/terraform/"
cp "$root/.trivyignore.yaml" "$out/"
chmod -R a+rX "$out"

# --skip-check-update: the rules shipped with the pinned image, so that the
# result changes only when this repository does.
docker run --rm -v "$out:/scan:ro" -w /scan "$trivy_image" config --quiet \
  --skip-check-update --severity HIGH,CRITICAL --exit-code 1 \
  --ignorefile .trivyignore.yaml .
echo "OK: no unaccepted HIGH or CRITICAL finding"
