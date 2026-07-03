#!/usr/bin/env bash
# zd-9137 reproducer: Gloo Gateway 1.20.x Portal schema-discovery failure.
#
# Installs Gloo Gateway 1.20 EE (Kube Gateway API + Portal) and deploys a backend
# that serves a Swagger 2.0 doc whose KeyValue $ref sits in the map->array->array
# shape that breaks kin-openapi's openapi2conv.ToV3. Portal auto-discovery then
# logs the exact customer error.
#
# EVERYTHING is scoped to a single namespace (default: zd9137): Gloo is installed
# there, and the demo app + annotated service live there too.
set -euo pipefail

NS="${NS:-zd9137}"                 # namespace for the whole reproducer
GLOO_NS="${GLOO_NS:-$NS}"          # Gloo release namespace (same by default)
VERSION="${VERSION:-1.20.16}"      # Gloo Gateway 1.20.x version (latest EE 1.20.x chart)
GWAPI_VERSION="${GWAPI_VERSION:-v1.3.0}"
HERE="$(cd "$(dirname "$0")" && pwd)"

: "${GLOO_LICENSE:?Set GLOO_LICENSE to your Gloo Gateway license key}"

echo ">> Checking cluster connectivity..."
if ! kubectl cluster-info >/dev/null 2>&1; then
  echo "ERROR: cannot reach the cluster. If this is the EKS SSO context, run:" >&2
  echo "         aws sso login --profile \$AWS_PROFILE" >&2
  exit 1
fi

echo ">> NOTE: Gloo Gateway (Kube Gateway API) is cluster-singleton (GatewayClass is"
echo "         cluster-scoped). Use a clean/dedicated cluster, e.g. 'kind create cluster'."

echo ">> [1/4] Installing Kubernetes Gateway API CRDs ($GWAPI_VERSION, standard channel)..."
kubectl apply -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GWAPI_VERSION}/standard-install.yaml"

echo ">> [2/4] Installing Gloo Gateway $VERSION EE (Kube Gateway + Portal) into '$GLOO_NS'..."
helm repo add glooe https://storage.googleapis.com/gloo-ee-helm >/dev/null 2>&1 || true
helm repo update >/dev/null
helm upgrade --install gloo glooe/gloo-ee \
  --namespace "$GLOO_NS" --create-namespace \
  --version "$VERSION" \
  --set-string license_key="$GLOO_LICENSE" \
  -f "$HERE/values/gloo-gateway-values.yaml"

echo ">> Waiting for the gloo control plane (runs API discovery) to be ready..."
kubectl -n "$GLOO_NS" rollout status deploy/gloo --timeout=300s
echo ">> Waiting for the portal server (best-effort)..."
kubectl -n "$GLOO_NS" rollout status deploy/gateway-portal-web-server --timeout=180s || \
  echo "   (portal-web-server not ready yet; discovery runs in the gloo pod regardless)"

echo ">> [3/4] Deploying the offending backend into '$NS' (serving the customer's real schema)..."
kubectl get ns "$NS" >/dev/null 2>&1 || kubectl create ns "$NS"

# The served doc: a synthetic bad schema by default; override with SCHEMA=schemas/fixed-swagger.json etc.
SCHEMA="${SCHEMA:-$HERE/schemas/bad-swagger.json}"
[ -f "$SCHEMA" ] || { echo "ERROR: schema file not found: $SCHEMA" >&2; exit 1; }
echo "   serving schema: $SCHEMA ($(wc -c < "$SCHEMA") bytes)"
# plain create (not apply) so the 237 KB file doesn't hit apply's annotation-size limit
kubectl -n "$NS" delete configmap demo-schema --ignore-not-found >/dev/null 2>&1
kubectl -n "$NS" create configmap demo-schema --from-file=swagger.json="$SCHEMA"

kubectl -n "$NS" apply -f "$HERE/manifests/10-bad-schema-app.yaml"
# restart so the pod picks up the (possibly changed) demo-schema ConfigMap — subPath
# mounts don't auto-update, so re-runs / SCHEMA= overrides need a fresh pod.
kubectl -n "$NS" rollout restart deploy/demo-app
kubectl -n "$NS" rollout status deploy/demo-app --timeout=120s

echo ">> Creating Gateway API + Portal resources (ApiSchemaDiscovery, Gateway, HTTPRoute, ApiProduct)..."
sed "s/__NS__/$NS/g" "$HERE/manifests/20-apischemadiscovery.yaml" | kubectl apply -f -
sed "s/__NS__/$NS/g" "$HERE/manifests/30-portal-gatewayapi.yaml"   | kubectl apply -f -

echo ">> [4/4] Giving Portal discovery time to fetch + fail..."
sleep 30

NS="$NS" GLOO_NS="$GLOO_NS" "$HERE/verify.sh"
