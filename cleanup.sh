#!/usr/bin/env bash
# Tears down the zd-9137 reproducer.
set -euo pipefail

NS="${NS:-zd9137}"
GLOO_NS="${GLOO_NS:-$NS}"
HERE="$(cd "$(dirname "$0")" && pwd)"

sed "s/__NS__/$NS/g" "$HERE/manifests/30-portal-gatewayapi.yaml" | kubectl delete -f - --ignore-not-found || true
kubectl -n "$NS" delete apischemadiscovery.portal.gloo.solo.io demo-api --ignore-not-found || true
# inline variant leftovers (inline-apidoc.sh)
kubectl -n "$NS" delete apidoc.portal.gloo.solo.io demo-api --ignore-not-found || true
kubectl -n "$NS" delete portal.portal.gloo.solo.io portal-developer --ignore-not-found || true
kubectl -n "$NS" delete -f "$HERE/manifests/10-bad-schema-app.yaml" --ignore-not-found || true
kubectl -n "$NS" delete configmap demo-schema --ignore-not-found || true
helm -n "$GLOO_NS" uninstall gloo || true
kubectl delete ns "$NS" --ignore-not-found
[ "$GLOO_NS" != "$NS" ] && kubectl delete ns "$GLOO_NS" --ignore-not-found || true

echo "Left in place (cluster-scoped, remove manually if desired):"
echo "  - gloo-gateway GatewayClass"
echo "  - Kubernetes Gateway API CRDs"
