# servicemesh3-ambient Policy Improvement Spec

Consensus audit by Claude (Opus 4.6) and Codex (GPT-5.6-Terra), 2026-11-19.
Cross-referenced against Red Hat OpenShift Service Mesh 3.3 installation guide (Chapter 4),
Sail Operator API, and AutoShift conventions (AGENTS.md).

## Priority 1 — Correctness bugs (must fix)

### P1-A: Split core mesh from tracing, then gate tracing properly

**Problem**: The `servicemesh3operator-tempo` label only controls Kiali's tracing panel
(07-kiali.yaml). But all 6 tracing-related manifests (04-namespace-tracing-system, 10-otelcollector,
14-objectbucketclaim, 15-secret, 16-configmap, 17-tempostack) plus the Istio tracing
config (extensionProvider + enableTracing in 07-istio-default) always deploy. The policy also hard-depends on `policy-tempo-operator-install`,
`policy-opentelemetry-operator-install`, and `policy-storage-cluster-test` — dependencies
that cannot be conditionally removed per cluster by hub templates.

A cluster with `servicemesh3-ambient: true` but `servicemesh3operator-tempo: false` gets a
full Tempo stack that requires ODF — and fails without it.

Additionally, `09-telemetry-enable-prometheus-metrics.yaml` only enables Prometheus metrics.
It lacks `spec.tracing` with `providers: [{name: otel}]`. The Istio CR defines the `otel`
extension provider and the OTEL collector is deployed, but without the Telemetry CR
selecting the tracing provider, no traces flow. The collector sits idle.

**Fix**: Split the policy into two separate policies with clear resource ownership:

**Core mesh** (`policy-servicemesh3-ambient`):
- Namespaces: istio-system, istio-cni, ztunnel
- Network/cluster (routingViaHost)
- IstioCNI CR
- Istio CR (ambient profile, NO tracing extensionProvider, NO enableTracing)
- ZTunnel CR
- Telemetry CR with Prometheus metrics provider only (keeps metrics for core)
- ServiceMonitor (istiod)
- PodMonitor (ztunnel)
- Kiali CR (baseline — OpenShift auth, Prometheus, cluster-wide access, NO tracing block)
- ClusterRoleBinding (kiali-monitoring-rbac)
- Dependencies: servicemesh3-operator, kiali only

**Tracing** (`policy-servicemesh3-ambient-tracing`):
- Namespace: tracing-system
- Istio patch: adds `otel` extensionProvider and `enableTracing: true` via musthave
- Telemetry patch: adds `spec.tracing` with `providers: [{name: otel}]` via musthave
- Kiali patch: adds tracing block (Tempo URL, Jaeger query) via musthave
- OpenTelemetryCollector
- ObjectBucketClaim (tempo-bucket-odf)
- Secret (tempo-s3-secret)
- ConfigMap (tempo-s3-ca-bundle)
- TempoStack
- Placement: `servicemesh3-ambient: true` AND `servicemesh3operator-tempo: true`
- Dependencies: core mesh policy, tempo, opentelemetry, storage-cluster-test

This avoids the empty-ConfigurationPolicy-reports-Compliant trap that hub-template
conditionals risk, and keeps static dependencies honest.

**Toggle semantics**: Enabling tracing (`servicemesh3operator-tempo: true`) adds
configuration via musthave patches. Disabling it later (setting the label to `false`)
unplaces the tracing policy, which stops enforcement but does not remove the patched
fields — musthave merge semantics are additive. Document this as an install-time / one-way
toggle: once tracing is enabled, disabling the label stops new enforcement but does not
clean up existing tracing config. Full removal requires manual cleanup or a dedicated
teardown procedure. This is consistent with how other AutoShift operator policies behave.

**Reference**: Red Hat Service Mesh 3.3 Observability Guide; AGENTS.md non-negotiable on
empty ConfigurationPolicy.

### P1-B: Version handling — format mismatch and component divergence

**Problem**: Three issues:
1. `_example.yaml` originally declared `servicemesh3operator-istio-version: '1.24.3'` (no `v` prefix)
2. Manifest defaults originally used `v1.28-latest` (with `v` prefix) — a different version line entirely
3. ZTunnel has no `version` field, so it drifts to the CRD default

Sail Operator expects `vX.Y.Z` or `vX.Y-latest` in `spec.version`. The bare `1.24.3`
diverges from every Red Hat example (`v${ISTIO_VERSION}`). ZTunnel should match Istio and
IstioCNI to prevent component skew.

**Fix**:
1. Normalize `_example.yaml` to `v`-prefixed format (e.g., `v1.31.1` or `v1.31-latest`)
2. Align the manifest default with the declared example value — choose one supported version
3. Add `version` to `08-ztunnel-default.yaml` using the same hub template as Istio/IstioCNI
4. Document the label contract as requiring `vX.Y.Z` or `vX.Y-latest` format

## Priority 2 — Convention compliance

### P2-A: Add `test/` directory with readiness assertions

**Problem**: No `test/` directory. An 18-manifest policy (note: two files use the `07-`
prefix) with 5 hard dependencies and asynchronous resource creation (OBC -> Secret ->
TempoStack) has zero inform-only readiness checks.

**Fix**: Create `test/` with inform-only policies that assert:
- Istio CR is Ready
- IstioCNI CR is Ready
- ZTunnel CR is Ready
- Kiali CR is Ready
- (In the tracing policy) TempoStack is Ready, OTel collector is Running, OBC is Bound

Must render both paths: ambient-only and ambient-with-tracing. Add an `_example` values
profile that sets `servicemesh3operator-tempo: true` so the tracing branch gets validated.

### P2-B: Network/cluster ownership scope

**Problem**: `05-network-cluster.yaml` modifies the cluster-wide OVN-Kubernetes singleton.
Disabling the ambient mesh placement does not undo the networking change. Other policies or
platform baselines may also manage this object.

**Fix**: Consider moving `routingViaHost: true` to a separate prerequisite policy (e.g.,
`policy-servicemesh3-ambient-prereqs`) that is independently documented as a cluster-wide
networking change. At minimum, add a comment/README note about the blast radius.

### P2-C: Fix misleading policy-generator-config comment

**Problem**: The comment in `policy-generator-config.yaml` claims each manifest is a
"first-class ConfigurationPolicy" while `consolidateManifests: true` bundles them. After the
P1-A split this is less severe (fewer manifests per policy), but the comment must match the
actual behavior.

**Fix**: Fix the comment. If core mesh still uses `consolidateManifests: true`, document why
(fewer policy objects to manage). Consider `consolidateManifests: false` for better
per-component compliance visibility.

## Priority 3 — Enhancements

### P3-A: RHEL 10 / RHCOS 10 nativeNftables support

**Problem**: Red Hat docs require `spec.values.global.nativeNftables: true` on both Istio
and IstioCNI CRs for RHEL 10 / RHCOS 10 nodes. The policy has no support for this.

**Fix**: Add a label `servicemesh3operator-nftables` and conditionally set
`nativeNftables: true` in both CRs via hub template. Declare the label in `_example.yaml`
and ensure an example profile renders its enabled branch. Avoid runtime node-OS detection;
an explicit label follows repository conventions.

### P3-B: README corrections

**Problem**: README uses `kubectl` instead of `oc`. The "separate ConfigurationPolicies"
claim is in `policy-generator-config.yaml`, not the README, but the README does overstate
Tempo optionality and version coverage. Also missing: OpenShift 4.19+ / Gateway API CRD
prerequisite.

**Fix**: Update README to match actual behavior after P1 and P2 fixes. Add OCP 4.19+
prerequisite note. Use `oc` throughout.

### P3-C: Discovery selectors

**Dropped from spec.** Discovery selectors control which namespaces the control plane
watches, not which ones enroll in the mesh. Enrollment requires the explicit
`istio.io/dataplane-mode=ambient` label. The default (discover all) adds config overhead
in large clusters but is not a correctness issue. If needed later, it is a separate
performance-tuning enhancement, not part of this fix.

## Implementation order

1. P1-A (split core mesh from tracing + fix Telemetry CR + gate tracing) — biggest
   functional bug, requires structural change
2. P1-B (version alignment) — correctness, low risk, independent of P1-A
3. P2-A (add test/ directory, both render paths) — validates the P1 changes
4. P2-B + P2-C (network scope, fix comment) — documentation/architecture
5. P3-A, P3-B — enhancements, separate PRs

## Test plan

After each change, run `make test`. Specific validations:
- **P1-A**: Verify tracing manifests do not render when `servicemesh3operator-tempo: false`.
  Verify tracing manifests DO render (including Telemetry tracing provider) when
  `servicemesh3operator-tempo: true`. Add an `_example` profile for the enabled-tracing path.
- **P1-B**: Verify `_example.yaml` values produce valid `vX.Y.Z` Sail Operator version
  strings in the rendered Istio, IstioCNI, and ZTunnel CRs.
- **P2-A**: Inform-only test policies render and resolve in both paths.

## Agreed by

- Claude (Opus 4.6) — primary auditor
- Codex (GPT-5.6-Terra) — independent auditor, codex-reviewer

### Codex review notes (incorporated)

1. Policy split (P2-B) promoted into P1-A — static dependencies cannot be conditionally
   removed, so the split must happen first to enable proper tracing gating.
2. Manifest count corrected: 18 files (two with `07-` prefix), not 17.
3. Version label format conclusion strengthened — bare `1.24.3` is wrong per Sail API. Version updated to v1.31.1 per SM3 operator v3.5.0 bundle.
4. Test plan expanded: must render both ambient-only and ambient-with-tracing paths.
5. `nativeNftables` fix specified as label-driven, not runtime detection.
6. Misleading comment location corrected (policy-generator-config.yaml, not README).
7. OCP 4.19+ / Gateway API prerequisite added to P3-B.
8. Discovery selectors dropped from spec (P3-C) — not a correctness issue.
