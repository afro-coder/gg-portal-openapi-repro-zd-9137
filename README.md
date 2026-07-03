# zd-9137 — Gloo Gateway 1.20.x Portal schema-discovery reproducer

Reproduces the Portal API-discovery error from the ticket, **live-verified on Gloo
Gateway 1.20.16**:

```
error occurred while reporting schema for target devops/demo-api:
retrieving swagger doc from url http://demo-app.devops.svc.cluster.local:8080/api/v1/swagger:
failed to resolve "definitions" in fragment in URI: "#/definitions/KeyValue": struct field "definitions" not found
```

## Root cause (corrected + verified)

Gloo Portal auto-discovery fetches the app's OpenAPI doc and, because it is
**Swagger 2.0**, converts it to OpenAPI 3.0 with kin-openapi's `openapi2conv.ToV3`
before loading it (`pkg/utils/openapiutils/openapi_utils.go` →
`apidiscovery/schema_reporter_service.go`, running in the `gloo` pod). The
conversion fails to rewrite a `#/definitions/X` ref to `#/components/schemas/X`
in a specific position, so the OpenAPI-3 loader can't resolve it against the v3
root (which has `components`, not `definitions`).

**The trigger is version-dependent, and Gloo Gateway 1.20.x is affected:**

| kin-openapi | `additionalProperties → items → $ref`<br>(`map[string][]X` — the customer's `entries`) | `additionalProperties → items → items → $ref`<br>(`map[string][][]X`) |
|---|---|---|
| **v0.131.0** (Gloo GW **1.20.x**) | ❌ FAILS | ❌ FAILS |
| v0.132.0+ (fix [PR #1067](https://github.com/getkin/kin-openapi/releases)) | ✅ OK | ❌ FAILS |
| v0.140.0 (latest) | ✅ OK | ❌ FAILS |
| native OpenAPI 3.0 (any) | ✅ OK | ✅ OK |

- Gloo Gateway **1.20.16 ships kin-openapi v0.131.0** (confirmed via `go version -m`
  on the gloo binary; solo-projects pinned it in v1.20.0-beta2 for CVE-2025-30153,
  so the whole 1.20.x line is affected).
- The customer's `schema file.json` has `WidgetMap.entries` =
  `additionalProperties.items.$ref` → **fails as-is on 1.20.x**.
- ⚠️ That same file converts fine under kin-openapi ≥ v0.132.0, so validating it
  with a newer library (or swagger-editor) wrongly suggests it is "clean". Always
  test against the kin-openapi version the customer's Gloo actually ships.

### Verified live on this reproducer's cluster (Gloo 1.20.16)

| Served doc | Shape | Result |
|---|---|---|
| customer's `schema file.json` | `additionalProperties.items.$ref` | ❌ discovery error |
| `schemas/single-level-swagger.json` | single-level, minimal | ❌ discovery error |
| `schemas/bad-swagger.json` | doubly-nested array | ❌ discovery error |
| `schemas/fixed-swagger.json` | `additionalProperties.$ref → KeyValueList` | ✅ **ApiDoc created** |

## What this deploys (all in ONE namespace, default `zd9137`)

Modeled on the customer's actual resources (`devops-apps.txt`) — a **Kubernetes
Gateway API** Portal setup:

- Gloo Gateway 1.20.16 EE with Kube Gateway API + Portal enabled.
- `demo-app`: an nginx backend serving a **synthetic offending
  schema** (`schemas/bad-swagger.json` by default) at
  `/api/v1/swagger`. Override with `SCHEMA=<path> ./install.sh`.
- **`ApiSchemaDiscovery`** (`portal.gloo.solo.io/v1`) `demo-api`
  with `fetchEndpoint` + `servedBy` — the discovery resource.
- **`Gateway`** `http` (`gloo-gateway` class) + **`HTTPRoute`**
  `demo-api` exposing the app (controller `solo.io/gloo-gateway`).
- **`ApiProduct`** `demo-api` referencing the HTTPRoute.

### Two symptoms reproduced (identical to the ticket except the namespace — use `NS=devops` for byte-identical lines)

1. Discovery failure (target is `<namespace>/<cr-name>`):
   ```
   reporting schema for target zd9137/demo-api: All attempts fail:
   #1: retrieving swagger doc from url http://demo-app.zd9137.svc.cluster.local:8080/api/v1/swagger:
       failed to resolve "definitions" in fragment in URI: "#/definitions/KeyValue": struct field "definitions" not found
   ```
2. Downstream Gateway-API / Portal failure (because discovery never produced an ApiDoc):
   ```
   error in RoutePlugin: no api doc found for HTTPRoute demo-api.zd9137
   ```
   — the same message the customer's ApiProduct reports as
   `approval: FAILED — "no api doc found for HTTPRoute demo-api.devops"`.

## Prerequisites

- A **dedicated/clean** cluster. Gloo Gateway (Kube Gateway API) is a cluster
  singleton (cluster-scoped `GatewayClass`). A local `kind create cluster` works.
- `kubectl`, `helm`, and a Gloo Gateway license key in `GLOO_LICENSE`.

## Run

```bash
cd reproducer
GLOO_LICENSE="$GLOO_LICENSE" ./install.sh     # NS=zd9137, VERSION=1.20.16 (kin-openapi v0.131.0)
./verify.sh                                    # greps the gloo pod logs for the error
```

## Demonstrate the fix

`schemas/fixed-swagger.json` restructures `entries` so the ref no longer
sits under `additionalProperties.items` (it points `additionalProperties` at a
named `KeyValueList` definition instead). This converts cleanly on v0.131.0. Run
the whole thing serving that doc instead of the customer's:

```bash
SCHEMA=schemas/fixed-swagger.json ./install.sh
```

(or, on an existing install, recreate the `demo-schema` ConfigMap from it and
restart the `gloo` pod — the reporter caches per target in-memory and only repolls
on backing-pod restart). Discovery then succeeds, an ApiDoc is created, and the
ApiProduct/HTTPRoute `no api doc found` error clears.

## Inline variant (`ApiDoc` instead of a fetched `ApiSchemaDiscovery`)

`ApiSchemaDiscovery` is **fetch-only** (`spec.openapi.fetchEndpoint` — the CRD has
no inline field). The inline mechanism is an **`ApiDoc`** (`spec.openapi.inlineString`),
which is the resource discovery would otherwise produce. `inline-apidoc.sh` swaps
the fetch-based `ApiSchemaDiscovery` for an `ApiDoc` carrying the customer's actual
schema inline, plus a `Portal` so the portal plugin stitches it:

```bash
./install.sh          # first bring up gloo + backend + Gateway/HTTPRoute/ApiProduct
./inline-apidoc.sh    # then swap in the inline ApiDoc + Portal
```

This proves the bug is **independent of the source**: the swagger-2.0→3.0
conversion still runs (now at stitch time) and fails identically —

```
portal/stitch_schema.go: failed to load swagger from api doc zd9137/demo-api:
  failed to get swag from api doc: failed to resolve "definitions" in fragment in URI:
  "#/definitions/KeyValue": struct field "definitions" not found
```

So supplying the schema inline (rather than via a fetched endpoint) does **not**
work around the bug — only upgrading kin-openapi, serving OpenAPI 3.0, or
restructuring the field does.

### Fix options for the customer (all verified on v0.131.0)

1. **Upgrade Gloo** to a build that bundles kin-openapi ≥ v0.132.0.
2. **Serve native OpenAPI 3.0** from the app — bypasses the v2→v3 conversion.
3. **Restructure the field** on the app side: inline the KeyValue schema (no `$ref`
   under `additionalProperties`), or point `additionalProperties` at a named list
   definition (as in `fixed-swagger.json`).

## Files

| Path | Purpose |
|------|---------|
| `install.sh` | Install Gloo 1.20.16 + deploy the backend (serving `schemas/bad-swagger.json`), one namespace |
| `verify.sh` | Grep gloo logs for the discovery error |
| `inline-apidoc.sh` | Inline variant: `ApiDoc` (inlineString) + `Portal` — same error at stitch stage |
| `cleanup.sh` | Uninstall + delete namespace |
| `values/gloo-gateway-values.yaml` | Helm values (Kube Gateway + Portal) |
| `manifests/10-bad-schema-app.yaml` | Offending backend (nginx) + Service |
| `manifests/20-apischemadiscovery.yaml` | `ApiSchemaDiscovery` CR (the customer's discovery resource) |
| `manifests/30-portal-gatewayapi.yaml` | `Gateway` + `HTTPRoute` + `ApiProduct` (the Gateway-API Portal wiring) |
| `manifests/40-portal.yaml` | `Portal` selecting the ApiProduct (used by the inline variant) |
| `schemas/bad-swagger.json` | **Served by default** — doubly-nested variant, fails on every kin-openapi version |
| `schemas/single-level-swagger.json` | Minimal single-level repro (the customer's shape) — fails on 1.20.x |
| `schemas/fixed-swagger.json` | Restructured doc that converts on v0.131.0 |
# gg-portal-openapi-repro-zd-9137
