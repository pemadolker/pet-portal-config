#!/usr/bin/env bash
# From nothing to a running portal on one machine (experiment E1 times this).
#
#   bootstrap/bootstrap.sh            # cluster + Argo CD + add-ons + dev + prod
#   bootstrap/bootstrap.sh --no-prod  # skip prod (saves about 2 GB while developing)
#   bootstrap/bootstrap.sh --lite     # 8 GB laptop: prod only, no tracing (Tempo, Collector),
#                                     # Argo CD without its unused extras. About 5 GB in use.
#   APP_REPO=../pet-portal-app bootstrap/bootstrap.sh
#        # also builds the 15 images and loads them into Kind (no registry needed)
#
# Steps: 1 Kind cluster  2 Calico  3 Secrets  4 Argo CD  5 add-ons (root-cluster)
#        6 dev (root-dev, auto-sync)  7 prod (root-prod, synced by scripts/sync-prod.sh)
# Before the first run: bootstrap/configure.sh <github-org>, and push this repo.
# Needs: docker, kind >= 0.30, kubectl, openssl. About 12 GB of free RAM.
set -euo pipefail
cd "$(dirname "$0")/.."
START=$(date +%s)
CALICO_VERSION=v3.33.0
# Seconds to wait for each step. On a slow connection the nodes are still downloading
# images when the default runs out; nothing is wrong then, so wait longer:
#   WAIT=1200 bootstrap/bootstrap.sh --lite
WAIT=${WAIT:-300}
export WAIT
PROD=true; DEV=true; LITE=false
case "${1:-}" in
  --no-prod) PROD=false ;;
  --lite) LITE=true; DEV=false ;;   # experiments run against prod, so lite keeps prod and skips dev
  "") ;;
  *) echo "unknown option: $1 (use --no-prod or --lite)"; exit 1 ;;
esac
step() { printf '\n\033[1m[%ss] %s\033[0m\n' "$(( $(date +%s) - START ))" "$*"; }

for tool in docker kind kubectl openssl; do command -v $tool >/dev/null || { echo "missing: $tool"; exit 1; }; done
# A 4-node Kind cluster runs many pods that watch files; Linux's default inotify
# limits are too low for that and pods fail with "too many open files".
if [[ $(cat /proc/sys/fs/inotify/max_user_instances 2>/dev/null || echo 512) -lt 512 || $(cat /proc/sys/fs/inotify/max_user_watches 2>/dev/null || echo 524288) -lt 524288 ]]; then
  echo "Raise the inotify limits first (until reboot; see docs/runbook.md to keep them):"
  echo "  sudo sysctl fs.inotify.max_user_instances=512 fs.inotify.max_user_watches=524288"
  exit 1
fi
if grep -rq "CHANGE-ME" argocd/root-cluster.yaml; then echo "Run bootstrap/configure.sh <github-org> first (and push)."; exit 1; fi

step "1/7 Kind cluster (1 control plane + 3 workers)"
if kind get clusters | grep -qx pet-portal; then echo "cluster exists"; else kind create cluster --config bootstrap/kind-cluster.yaml --wait 0s; fi
kubectl config use-context kind-pet-portal >/dev/null

if [[ -n "${APP_REPO:-}" ]]; then
  step "1b Building the 15 images from $APP_REPO and loading them into Kind"
  REG=$(grep -E '^  imageRegistry:' envs/dev.yaml | awk '{print $2}')
  TAG_ENV=$($DEV && echo dev || echo prod)   # lite has no dev, so build what prod runs
  TAG=$(grep -E '^  tag:' "apps/frontend/values-$TAG_ENV.yaml" | sed -E 's/^  tag: "?([^" ]+)"?.*/\1/')
  "$APP_REPO/scripts/build-images.sh" "$REG" "$TAG" --kind
fi

step "2/7 Calico network plugin (enforces NetworkPolicy)"
kubectl apply --server-side -f "https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/calico.yaml" >/dev/null
kubectl -n kube-system rollout status ds/calico-node --timeout=${WAIT}s
kubectl wait --for=condition=Ready nodes --all --timeout=${WAIT}s

step "3/7 Secrets (random, never in Git)"
bootstrap/secrets.sh

step "4/7 Argo CD"
# On a re-run, ingress-nginx (installed by Argo CD) already registered its admission
# webhook, which checks every Ingress, including Argo CD's own. If its pod is not up
# yet, the API server cannot reach the webhook and rejects the apply. Wait for it.
if kubectl get validatingwebhookconfigurations -o name 2>/dev/null | grep -q ingress-nginx; then
  echo "  waiting for ingress-nginx (its webhook checks Argo CD's Ingress)"
  kubectl -n ingress-nginx wait --for=condition=Available deploy --all --timeout=${WAIT}s
fi
kubectl apply --server-side -k bootstrap/argocd >/dev/null
kubectl -n argocd rollout status deploy/argocd-server deploy/argocd-repo-server --timeout=${WAIT}s
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=${WAIT}s
if $LITE; then
  # Not used here: Dex (single sign-on), notifications, ApplicationSets. Saves about 150 MB.
  kubectl -n argocd scale deploy argocd-dex-server argocd-notifications-controller argocd-applicationset-controller --replicas=0 >/dev/null
fi
kubectl apply -f argocd/projects.yaml

wait_root() { # app-of-apps name timeout-seconds: its sync runs wave by wave, so it only
  # succeeds once every child app exists and the earlier waves are healthy
  local app=$1 timeout=$2 t=0 st
  while true; do
    st=$(kubectl -n argocd get application "$app" -o jsonpath='{.status.sync.status}/{.status.health.status}/{.status.operationState.phase}' 2>/dev/null || true)
    printf '\r  %s: %s   ' "$app" "${st:-waiting}"
    [[ $st == Synced/Healthy/Succeeded ]] && { echo; return 0; }
    (( t >= timeout )) && { echo; kubectl -n argocd get applications; return 1; }
    sleep 10; t=$((t + 10))
  done
}

wait_count() { # label-selector expected-count timeout-seconds: wait until the apps exist
  local sel=$1 want=$2 timeout=$3 t=0 n
  while true; do
    n=$(kubectl -n argocd get applications -l "$sel" --no-headers 2>/dev/null | wc -l || true)   # a slow API server just means: try again
    printf '\r  %s/%s applications created' "$n" "$want"
    (( n >= want )) && { echo; return 0; }
    (( t >= timeout )) && { echo; return 1; }
    sleep 5; t=$((t + 5))
  done
}

wait_apps() { # label-selector timeout-seconds
  local sel=$1 timeout=$2 t=0
  while true; do
    local total healthy
    total=$(kubectl -n argocd get applications -l "$sel" --no-headers 2>/dev/null | wc -l || true)
    healthy=$(kubectl -n argocd get applications -l "$sel" -o jsonpath='{range .items[*]}{.status.health.status}{"\n"}{end}' 2>/dev/null | grep -c '^Healthy$' || true)
    printf '\r  %s/%s healthy' "$healthy" "$total"
    [[ $total -gt 0 && $healthy -eq $total ]] && { echo; return 0; }
    (( t >= timeout )) && { echo; kubectl -n argocd get applications -l "$sel"; return 1; }
    sleep 10; t=$((t + 10))
  done
}

if $LITE; then
  step "5/7 Cluster add-ons (lite): ingress, metrics-server, Prometheus/Grafana, KEDA, Loki, Alloy, etcd registry"
  kubectl apply -f argocd/root-cluster-lite.yaml
else
  step "5/7 Cluster add-ons: ingress, metrics-server, Prometheus/Grafana, KEDA, Loki, Tempo, Collector, Alloy, etcd registry"
  kubectl apply -f argocd/root-cluster.yaml
fi
wait_root root-cluster $(( WAIT * 4 ))
wait_apps "pet-portal.bt/layer=addon" $(( WAIT * 4 ))

if $DEV; then
  step "6/7 dev environment (auto-sync, sync waves: platform -> 13 services -> gateway + frontend)"
  kubectl apply -f argocd/root-dev.yaml
  wait_count "pet-portal.bt/environment=dev" 16 "$WAIT"
  wait_apps "pet-portal.bt/environment=dev" $(( WAIT * 4 ))
else
  step "6/7 dev environment: skipped (--lite)"
fi

if $PROD; then
  step "7/7 prod environment (manual sync = release approval)"
  kubectl apply -f argocd/root-prod.yaml
  wait_count "pet-portal.bt/environment=prod" 16 "$WAIT"   # platform + 15 services
  scripts/sync-prod.sh
fi

step "Ready in $(( $(date +%s) - START )) s"
cat <<EOF
Add to /etc/hosts:  127.0.0.1 portal.local dev.portal.local grafana.portal.local argocd.portal.local mail.portal.local mail.dev.portal.local
  Portal (prod)  https://portal.local
  Portal (dev)   https://dev.portal.local
  Grafana        https://grafana.portal.local
  Argo CD        https://argocd.portal.local   user admin, password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
Logins: bootstrap/.secrets/credentials.txt
EOF
