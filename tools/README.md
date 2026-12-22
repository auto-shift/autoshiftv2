# tools/

Policy validation for AutoShift. Uses the ACM hub template resolver
(`go-template-utils/v7`) to validate policy templates offline without a live cluster.

## What it checks

1. **Rendering** — every policy under `policies/` renders without error: PolicyGenerator
   directories through kustomize and the PolicyGenerator plugin, the Helm holdouts through Helm
2. **Hub template resolution** — `{{hub ... hub}}` expressions resolve cleanly against
   synthetic ManagedClusterLabels and rendered-config ConfigMaps built from the example files
3. **Config section coverage** — strips `| default "..."` before spoke resolution so any
   config key the template consumes but the example file doesn't declare surfaces as `<no value>`
4. **Spoke template resolution** — `{{ }}` expressions resolve against ConfigMaps and
   Secrets from `testdata/`
5. **YAML validation** — all fully-resolved documents are valid YAML with no `<no value>` placeholders
6. **Output assertions** — specific strings must appear in rendered output (catches silent
   config omissions that produce no error but render an incomplete policy)
7. **Label contract** — every `autoshift.io/<key>` consumed by a policy template is declared
   in an `_example*.yaml` file

## Usage

```bash
cd tools
go test -tags integration ./... -v
```

Requires the Go version in `go.mod` and Helm 4.2 on `$PATH`, plus kustomize and the PolicyGenerator
plugin from `make install-policy-generator`.

The label contract report is written to `$LABEL_REPORT_OUTPUT` if set (used by CI
to produce the uploadable artifact).

## Extending

**New policy** — add a policy directory under `policies/<category>/<name>/`. No registration needed.

**New label** — add it under `labels:` in `autoshift/values/clustersets/_example.yaml`. CI will fail with `Missing` until you do.

**New config section** — add it under `config:` in the same example files.

**Hub lookups (Secrets/ConfigMaps on the hub)** — drop mock YAML in `tools/testdata/`.
The lookup is matched by `(apiVersion, kind, namespace, name)`.

**New API group**: no code change. The fake discovery client is built from whatever
`tools/testdata/` holds, so adding a stub of the new kind registers it. A namespaced kind must
carry `metadata.namespace` in the stub, or it registers as cluster-scoped and every namespaced
lookup misses.

## Testdata

Files in `tools/testdata/` are loaded automatically — drop a `.yaml` file and it is
available to `lookup`/`fromSecret`/`fromConfigMap` calls in spoke templates.
Each document is matched by `(apiVersion, kind, namespace, name)`.

## Testing

```bash
cd tools
go test ./...                          # unit tests; includes the slow imageset tests, which need bash, jq and yq v4
go test -tags integration ./...        # all tests — requires helm, kustomize and PolicyGenerator
go test -tags integration ./... -v     # verbose (shows per-policy pass/fail)
```
