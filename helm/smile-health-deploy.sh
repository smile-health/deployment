#!/usr/bin/env bash
# smile-health deployment script
# Deploys all services to the smile-health namespace on badr-dev
# Usage: ./smile-health-deploy.sh [service]
#   service: auth|core|main|warehouse|sync|notification|wms|frontend|vs|all (default: all)

set -e

KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config.badr-dev}"
NS="smile-health"
HV="$(cd "$(dirname "$0")" && pwd)"
CHART="$HV/smile-app-0.1.0-patched.tgz"

export KUBECONFIG

if [ ! -f "$CHART" ]; then
  echo "ERROR: Patched helm chart not found at $CHART"
  echo "See docs/06-helm-structure.md for details."
  exit 1
fi

deploy_service() {
  local name=$1
  local values=$2
  echo "→ Deploying $name..."
  helm upgrade --install "$name" "$CHART" \
    --namespace "$NS" \
    --values "$values" \
    --wait --timeout 120s
  echo "✓ $name deployed"
}

# WMS (MySQL) memakai chart yang sama, tapi chart tidak merender probe.
# Probe dipasang lewat kubectl patch setelah helm upgrade (helm upgrade berikutnya menimpa
# patch ini, jadi fungsi ini selalu dijalankan setelah deploy wms).
# Endpoint kesehatan: GET / pada port 3000 (src/app.ts WMS backend, 200 {"status":"success"}).
patch_wms_probes() {
  echo "→ Patching probes on smile-health-wms..."
  kubectl -n "$NS" patch deployment smile-health-wms --type=strategic -p '{
    "spec": {"template": {"spec": {"containers": [{
      "name": "smile-app",
      "readinessProbe": {"httpGet": {"path": "/", "port": "http-port"},
                         "initialDelaySeconds": 15, "periodSeconds": 10, "timeoutSeconds": 3, "failureThreshold": 6},
      "livenessProbe":  {"httpGet": {"path": "/", "port": "http-port"},
                         "initialDelaySeconds": 60, "periodSeconds": 20, "timeoutSeconds": 5, "failureThreshold": 6}
    }]}}}
  }'
  kubectl -n "$NS" rollout status deployment/smile-health-wms --timeout=180s
}

# Deployment/Service smile-health-wms lama dibuat manual (bukan oleh Helm). Supaya
# `helm upgrade --install` tidak gagal dengan "exists and cannot be imported", adopsi dulu.
adopt_wms_if_unmanaged() {
  local kind
  for kind in deployment service; do
    if kubectl -n "$NS" get "$kind" smile-health-wms >/dev/null 2>&1 && \
       [ "$(kubectl -n "$NS" get "$kind" smile-health-wms -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}')" != "Helm" ]; then
      echo "→ Adopting existing $kind/smile-health-wms into Helm release"
      kubectl -n "$NS" label "$kind" smile-health-wms app.kubernetes.io/managed-by=Helm --overwrite
      kubectl -n "$NS" annotate "$kind" smile-health-wms \
        meta.helm.sh/release-name=smile-health-wms meta.helm.sh/release-namespace="$NS" --overwrite
    fi
  done
}

TARGET="${1:-all}"

case "$TARGET" in
  auth|core|main|warehouse|sync|notification|wms|frontend|vs|all) ;;
  *)
    echo "Unknown service: $TARGET"
    echo "Usage: $0 [auth|core|main|warehouse|sync|notification|wms|frontend|vs|all]"
    exit 1
    ;;
esac

case "$TARGET" in
  auth|all)
    deploy_service smile-health-auth-service "$HV/backend/smile-health-auth-service-dev-onprem.yaml"
    ;;&
  core|all)
    deploy_service smile-health-core "$HV/backend/smile-health-core-dev-onprem.yaml"
    ;;&
  main|all)
    deploy_service smile-health-main "$HV/backend/smile-health-main-dev-onprem.yaml"
    ;;&
  warehouse|all)
    deploy_service smile-health-warehouse-service "$HV/backend/smile-health-warehouse-service-dev-onprem.yaml"
    ;;&
  sync|all)
    deploy_service smile-health-sync-service "$HV/backend/smile-health-sync-service-dev-onprem.yaml"
    ;;&
  notification|all)
    deploy_service smile-health-notification "$HV/backend/smile-health-notification-dev-onprem.yaml"
    ;;&
  wms|all)
    adopt_wms_if_unmanaged
    deploy_service smile-health-wms "$HV/backend/smile-health-wms-dev-onprem.yaml"
    patch_wms_probes
    ;;&
  frontend|all)
    deploy_service smile-health-frontend "$HV/frontend/smile-health-frontend-dev.yaml"
    ;;&
  vs|all)
    echo "→ Applying VirtualService..."
    kubectl apply -f "$HV/backend/virtualservice/vs-smile-health-dev-onprem.yml"
    kubectl apply -f "$HV/backend/virtualservice/vs-smile-health-api-dev-onprem.yml"
    echo "✓ VirtualService applied"
    ;;

esac

echo ""
echo "✓ Done. Check pod status:"
echo "  kubectl get pods -n $NS"
