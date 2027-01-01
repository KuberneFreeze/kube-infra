#!/usr/bin/env bash
# Proves that HTTPS, OIDC, RBAC, the admission policies and the network policies
# are enforced. Changes nothing in the cluster: read requests, server-side
# dry-runs and connection attempts only.
# Needs the tunnel (make tunnel) and the admin kubeconfig. Exit code 1 if any
# proof fails.
# Usage: scripts/demo-proofs.sh <cluster>
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cluster=${1:?usage: $0 <cluster>}
export KUBECONFIG="$root/.kube/$cluster-admin.yaml"
setting() {
  python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))[sys.argv[2]])' \
    "$root/clusters/$cluster.yaml" "$1"
}
domain=$(setting CLUSTER_DOMAIN)
registry=$(setting APP_REGISTRY)
failures=0

# check <label> <expected, extended regex> <actual>
check() {
  if [[ $3 =~ $2 ]]; then
    printf '  OK    %-42s %s\n' "$1" "$3"
  else
    printf '  FAIL  %-42s %s (expected: %s)\n' "$1" "${3:-no answer}" "$2"
    failures=$((failures + 1))
  fi
}

# Without --insecure, curl fails unless the certificate is trusted.
http() { curl -s -o /dev/null --max-time 10 -w "$1" "$2" || true; }

echo "HTTPS: HTTP redirects, the certificate is trusted"
for name in app argocd grafana headlamp prometheus alertmanager auth dex game; do
  check "http://$name" "^301 https://" "$(http '%{http_code} %{redirect_url}' "http://$name.$domain/")"
  check "https://$name" "^(200|302)$" "$(http '%{http_code}' "https://$name.$domain/")"
done

echo "OIDC: nothing is served without a login"
for name in prometheus alertmanager; do
  target=$(http '%{redirect_url}' "https://$name.$domain/")
  check "$name, no session" "^https://dex\.$domain/auth$" "${target%%\?*}"
done
target=$(http '%{redirect_url}' "https://game.$domain/screen")
check "game big screen, no session" "^https://dex\.$domain/auth$" "${target%%\?*}"
target=$(http '%{redirect_url}' "https://argocd.$domain/auth/login")
check "argocd login" "^https://dex\.$domain/auth$" "${target%%\?*}"
target=$(http '%{redirect_url}' "https://grafana.$domain/login/generic_oauth")
check "grafana login" "^https://dex\.$domain/auth$" "${target%%\?*}"
server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
check "Kubernetes API, no token" "^40[13]$" \
  "$(curl -sk -o /dev/null --max-time 10 -w '%{http_code}' "$server/api/v1/pods" || true)"

echo "RBAC: the Keycloak group decides"
# can <user> <group> <expected> <verb> <resource> <namespace>
can() {
  local answer
  answer=$(kubectl auth can-i "$4" "$5" -n "$6" \
    --as "oidc:$1@kubefreeze.local" --as-group "oidc:$2" 2>/dev/null || true)
  check "$1 ($2): $4 $5 in $6" "^$3$" "$answer"
}
can alice k8s-admins yes delete pods argocd
can bob k8s-viewers yes get pods argocd
can bob k8s-viewers no delete pods app
can carol app-devs yes delete pods app
can carol app-devs no get pods argocd
# Same rights in Grafana: kube-rbac-proxy asks these questions for every query.
can carol app-devs yes get pods/log app
can carol app-devs no get pods/log argocd
can carol app-devs yes get pods.metrics.k8s.io app
can carol app-devs no get pods.metrics.k8s.io argocd
# An AnalysisRun reads Prometheus without these checks: read only for developers.
can carol app-devs yes get rollouts.argoproj.io app
can carol app-devs no create analysisruns.argoproj.io app
can carol app-devs no patch rollouts.argoproj.io app

echo "Pod Invaders: the game can only delete its targets"
# game_can <expected> <verb> <resource> <namespace>
game_can() {
  local answer
  answer=$(kubectl auth can-i "$2" "$3" -n "$4" \
    --as system:serviceaccount:game:pod-invaders-server 2>/dev/null || true)
  check "the game: $2 $3 in $4" "^$1$" "$answer"
}
game_can yes delete pods arena
game_can no deletecollection pods arena
game_can no create pods arena
game_can no delete pods game
game_can no delete pods app
game_can no get secrets game

echo "Admission: ValidatingAdmissionPolicy refuses bad manifests"
labels='{app.kubernetes.io/name: demo, app.kubernetes.io/instance: demo, app.kubernetes.io/part-of: demo}'
# admission <label> <expected> <manifest>
admission() {
  local answer
  answer=$(kubectl -n app create --dry-run=server -f - 2>&1 <<<"$3" | grep -v '^Warning:' || true)
  # Keep the reason only: the policy name, then its message.
  answer=$(sed -E "s/.*ValidatingAdmissionPolicy '([^']+)'.*denied request: /\1: /" <<<"$answer")
  check "$1" "$2" "$answer"
}
pod() {
  echo "{apiVersion: v1, kind: Pod, metadata: {name: demo, labels: $labels}, spec: {containers: [{name: demo, image: '$1'}]}}"
}
deployment() {
  echo "{apiVersion: apps/v1, kind: Deployment, metadata: {name: demo, labels: $1}, spec: {selector: {matchLabels: {app: demo}}, template: {metadata: {labels: {app: demo}}, spec: {containers: [{name: demo, image: '${registry}kube-app:1.0.0', resources: $2}]}}}}"
}
resources='{requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 16Mi}}'
admission "image from Docker Hub" "^allowed-registries: " "$(pod docker.io/library/nginx:1.29.0)"
admission "image tagged latest" "^disallow-latest-tag: " "$(pod "${registry}kube-app:latest")"
admission "Deployment without labels" "^require-labels: " "$(deployment '{}' "$resources")"
admission "Deployment without resources" "^require-resources: " "$(deployment "$labels" '{}')"
admission "Rollout without resources" "^require-resources: " \
  "{apiVersion: argoproj.io/v1alpha1, kind: Rollout, metadata: {name: demo, labels: $labels}, spec: {selector: {matchLabels: {app: demo}}, template: {metadata: {labels: {app: demo}}, spec: {containers: [{name: demo, image: '${registry}kube-app:1.0.0'}]}}}}"
admission "NodePort Service" "^restrict-nodeport: " \
  "{apiVersion: v1, kind: Service, metadata: {name: demo, labels: $labels}, spec: {type: NodePort, ports: [{port: 80}]}}"
admission "valid Deployment (accepted)" "created \(server dry run\)$" "$(deployment "$labels" "$resources")"

echo "Network: a pod reaches only what it needs"
# reach <label> <expected> <namespace> <workload> <host> <port>
reach() {
  local answer
  # shellcheck disable=SC2016  # $0 and $1 are expanded inside the pod.
  answer=$(kubectl -n "$3" exec "$4" -- timeout 3 bash -c \
    'getent hosts "$0" >/dev/null || { echo "no DNS"; exit; }
     (exec 3<>"/dev/tcp/$0/$1") 2>/dev/null && echo open || echo closed' "$5" "$6" 2>/dev/null || true)
  check "$1" "^$2$" "$answer"
}
reach "argocd to the Keycloak database" closed argocd deploy/argocd-repo-server keycloak-db-rw.auth.svc.cluster.local 5432
reach "argocd to Loki" closed argocd deploy/argocd-repo-server loki.logging.svc.cluster.local 3100
reach "argocd to Prometheus" closed argocd deploy/argocd-repo-server prometheus-operated.monitoring.svc.cluster.local 9090
reach "argocd to the application database" closed argocd deploy/argocd-repo-server kube-app.app.svc.cluster.local 3306
reach "the application to Prometheus" closed app service/kube-app-web prometheus-operated.monitoring.svc.cluster.local 9090
reach "Alloy to Loki (needed)" open logging deploy/alloy loki.logging.svc.cluster.local 3100

echo
if ((failures > 0)); then
  echo "FAIL: $failures proof(s) missing"
  exit 1
fi
echo "OK: every proof passed"
