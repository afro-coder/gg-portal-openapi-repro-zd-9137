#!/usr/bin/env bash
# INLINE variant of the zd-9137 reproducer.
#
# ApiSchemaDiscovery is FETCH-ONLY (spec.openapi.fetchEndpoint — it has no inline
# field). The inline mechanism is an ApiDoc (spec.openapi.inlineString), which is
# the resource discovery would otherwise produce. This script swaps the
# fetch-based ApiSchemaDiscovery for an ApiDoc that carries the customer's actual
# schema INLINE, plus a Portal so the portal plugin stitches it.
#
# Result: the swagger-2.0 -> OpenAPI-3.0 conversion still runs (at stitch time)
# and fails with the SAME error, proving the bug is independent of the source:
#   portal/stitch_schema.go: failed to load swagger from api doc <NS>/demo-api:
#     failed to resolve "definitions" in fragment in URI: "#/definitions/KeyValue": struct field "definitions" not found
#
# Prereqs: ./install.sh has already run (gloo + backend Service + Gateway/HTTPRoute/ApiProduct).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
NS="${NS:-zd9137}"
SCHEMA="${SCHEMA:-$HERE/schemas/bad-swagger.json}"
[ -f "$SCHEMA" ] || { echo "ERROR: schema not found: $SCHEMA" >&2; exit 1; }

RENDERED="$(mktemp -t zd9137-apidoc-inline.XXXXXX.yaml)"
python3 - "$SCHEMA" "$NS" > "$RENDERED" <<'PY'
import sys
schema = open(sys.argv[1]).read(); ns = sys.argv[2]
indented = "\n".join(("      " + l).rstrip() for l in schema.splitlines())
print(f"""apiVersion: portal.gloo.solo.io/v1
kind: ApiDoc
metadata:
  name: demo-api
  namespace: {ns}
spec:
  openapi:
    inlineString: |
{indented}
  servedBy:
    - port: 8080
      targetRef:
        kind: Service
        name: demo-app
        namespace: {ns}
""")
PY

echo ">> removing fetch-based ApiSchemaDiscovery (inline ApiDoc replaces it)..."
kubectl -n "$NS" delete apischemadiscovery.portal.gloo.solo.io demo-api --ignore-not-found

echo ">> applying inline ApiDoc from $SCHEMA ($(wc -c < "$SCHEMA") bytes)..."
# server-side apply: a ~237 KB inlineString would blow kubectl's client-side
# last-applied annotation size limit.
kubectl apply --server-side -f "$RENDERED"

echo ">> applying Portal (so the portal plugin stitches the ApiDoc)..."
sed "s/__NS__/$NS/g" "$HERE/manifests/40-portal.yaml" | kubectl apply -f -

echo ">> restarting gloo for a clean translation pass..."
kubectl -n "$NS" rollout restart deploy/gloo >/dev/null 2>&1
kubectl -n "$NS" rollout status deploy/gloo --timeout=180s
echo ">> waiting ~40s for portal stitching..."
i=0; while [ $i -lt 8 ]; do
  kubectl -n "$NS" logs deploy/gloo --since=120s 2>/dev/null | grep -q "stitch_schema" && break
  sleep 5; i=$((i+1))
done

echo
echo "== inline ApiDoc stitching error (same kin-openapi bug, at stitch stage) =="
kubectl -n "$NS" logs deploy/gloo --since=180s 2>/dev/null \
  | grep "stitch_schema.go" | tail -1 \
  | python3 -c "import sys,json;d=sys.stdin.read().strip();print(json.loads(d)['msg'] if d else '(no stitch error found yet — re-run in a few seconds)')" 2>/dev/null \
  || echo "(no stitch error found yet — re-run in a few seconds)"
rm -f "$RENDERED"
