#!/usr/bin/env bash
# Checks whether the Portal schema-discovery error has been logged by the gloo pod.
set -euo pipefail

NS="${NS:-zd9137}"
GLOO_NS="${GLOO_NS:-$NS}"

echo "== Gateway API + Portal resources in namespace '$NS' =="
kubectl -n "$NS" get gateway,httproute 2>/dev/null || true
kubectl -n "$NS" get apischemadiscoveries.portal.gloo.solo.io 2>/dev/null || true
kubectl -n "$NS" get apidocs.portal.gloo.solo.io 2>/dev/null \
  || echo "  (no ApiDoc — discovery failed before creating one, which is expected here)"
echo
echo "== ApiProduct approval status (downstream symptom) =="
kubectl -n "$NS" get apiproduct demo-api \
  -o jsonpath='{.status.state.State.approval}{"  "}{.status.state.State.message}{"\n"}' 2>/dev/null \
  || echo "  (ApiProduct status not populated yet)"
echo

echo "== Scanning gloo control-plane logs for the schema-discovery error =="
if kubectl -n "$GLOO_NS" logs deploy/gloo --tail=5000 2>/dev/null \
     | grep -iE "schema_reporter|failed to resolve|retrieving swagger doc" ; then
  echo
  echo ">> REPRODUCED: the 'failed to resolve \"definitions\" ... #/definitions/KeyValue' error above"
  echo "   matches zd-9137. Root cause: kin-openapi openapi2conv.ToV3 cannot rewrite a"
  echo "   #/definitions ref nested as additionalProperties -> array -> array."
else
  echo "  No matching log lines yet."
  echo "  - Discovery may not have run; wait ~30s and re-run: NS=$NS GLOO_NS=$GLOO_NS ./verify.sh"
  echo "  - Confirm the endpoint serves the doc:"
  echo "      kubectl -n $NS run curl --rm -it --image=curlimages/curl --restart=Never -- \\"
  echo "        -s demo-app:8080/api/v1/swagger"
fi
