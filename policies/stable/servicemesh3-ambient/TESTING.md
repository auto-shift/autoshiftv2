# Testing the servicemesh3-ambient policy split

Manual validation plan for the P1-A (split core mesh from tracing) and P1-B (version alignment)
changes on a live cluster managed by ACM.

## Prerequisites

| Requirement | Why |
|---|---|
| OCP 4.19+ managed cluster | Service Mesh 3 ambient mode requirement |
| ACM hub managing the cluster | Policy delivery |
| ODF (OpenShift Data Foundation) on the managed cluster | TempoStack S3 backend via NooBaa |
| AutoShift deployed on the hub | The policy framework |
| cluster-admin access on both hub and managed cluster | Policy inspection and resource verification |
| No Service Mesh 2.x on the managed cluster | Service Mesh 3 does not coexist with 2.x |
| User-workload monitoring enabled | Required for Kiali Prometheus integration |
| OVN-Kubernetes `routingViaHost: true` | Required for ambient probe behavior |

The following operator install policies must already be Compliant on the managed cluster before
these day-2 policies can take effect (enforced by `dependencies` in the PolicyGenerator config):

- `policy-servicemesh3-operator-install` (Sail Operator)
- `policy-kiali-operator-install` (Kiali Operator)
- `policy-tempo-operator-install` (Tempo Operator) — tracing only
- `policy-opentelemetry-operator-install` (OpenTelemetry Operator) — tracing only
- `policy-storage-cluster-test` (ODF storage readiness) — tracing only

## Phase 1: core mesh only (no tracing)

### Step 1: label the managed cluster

On the ACM hub, set the AutoShift values to place the core mesh policy. Do this through the
cluster's values file, not directly on the ManagedCluster (labels are stamped by the
`cluster-labels` policy).

Required labels:

```yaml
servicemesh3-ambient: 'true'
# Optional version pin — omit to get the default v1.31-latest
# servicemesh3operator-istio-version: 'v1.31.1'
```

Do NOT set `servicemesh3operator-tempo: 'true'` yet. This validates the split: core mesh deploys
independently of tracing.

### Step 2: wait for policy compliance and verify label propagation

On the hub, verify the `cluster-labels` policy stamped the `autoshift.io/*` labels onto the
ManagedCluster:

```bash
oc get managedcluster <cluster-name> -o json | jq -r '.metadata.labels["autoshift.io/servicemesh3-ambient"]'
# Expected: true
```

Verify the core policy reaches Compliant:

```bash
oc get policy policy-servicemesh3-ambient -n <policy-namespace> -o jsonpath='{.status.compliant}'
# Expected: Compliant
```

Verify the tracing policy is NOT placed (no PlacementDecision for this cluster):

```bash
oc get placementdecision -n <policy-namespace> \
  -l cluster.open-cluster-management.io/placement=placement-policy-servicemesh3-ambient-tracing \
  -o jsonpath='{.items[*].status.decisions[*].clusterName}'
# Expected: cluster name does NOT appear in the output
```

### Step 3: verify resources on the managed cluster

On the managed cluster, check that the control plane components are running:

```bash
# Istio control plane
oc get istio default -o jsonpath='{.status.state}'
# Expected: Healthy

# Istio version — should match the label or default
oc get istio default -o jsonpath='{.spec.version}'
# Expected: v1.31-latest (or the pinned version)

# IstioCNI
oc get istiocni default -o jsonpath='{.status.state}'
# Expected: Healthy

# IstioCNI version matches Istio
oc get istiocni default -o jsonpath='{.spec.version}'
# Expected: same as Istio version above

# ZTunnel
oc get ztunnel default -o jsonpath='{.status.state}'
# Expected: Healthy

# ZTunnel version matches Istio
oc get ztunnel default -o jsonpath='{.spec.version}'
# Expected: same as Istio version above

# Kiali (baseline, no tracing section)
oc get kiali kiali -n istio-system -o jsonpath='{.spec.external_services.tracing}'
# Expected: empty / not set

# istiod pod running
oc get pods -n istio-system -l app=istiod
# Expected: 1/1 Running

# ztunnel daemonset
oc get pods -n ztunnel -l app=ztunnel
# Expected: one pod per node, Running

# istio-cni daemonset
oc get pods -n istio-cni -l app=istio-cni-node
# Expected: one pod per node, Running

# Telemetry CR with Prometheus metrics only (no tracing provider)
oc get telemetry enable-prometheus-metrics -n istio-system -o yaml
# Expected: spec.metrics with prometheus provider, NO spec.tracing section

# Network/cluster OVN config (ambient prerequisite)
oc get network.operator.openshift.io cluster -o jsonpath='{.spec.defaultNetwork.ovnKubernetesConfig.gatewayConfig.routingViaHost}'
# Expected: true
```

### Step 4: verify tracing is NOT configured

```bash
# No enableTracing on the Istio CR
oc get istio default -o jsonpath='{.spec.values.meshConfig.enableTracing}'
# Expected: empty / not set

# No extensionProviders
oc get istio default -o jsonpath='{.spec.values.meshConfig.extensionProviders}'
# Expected: empty / not set

# No tracing-system namespace
oc get ns tracing-system
# Expected: NotFound

# No OTel collector in istio-system
oc get opentelemetrycollectors -n istio-system
# Expected: No resources found
```

### Step 5: deploy a test workload into the ambient mesh

```bash
# Create a test namespace and enroll it in ambient
oc new-project bookinfo
oc label namespace bookinfo istio.io/dataplane-mode=ambient

# Deploy the Istio bookinfo sample
oc apply -n bookinfo -f https://raw.githubusercontent.com/istio/istio/release-1.31/samples/bookinfo/platform/kube/bookinfo.yaml

# Wait for pods
oc wait --for=condition=Ready pods --all -n bookinfo --timeout=120s
```

Verify ambient enrollment using istioctl (if available) or ztunnel logs:

```bash
# Preferred: istioctl ztunnel workload list
istioctl ztunnel-config workloads | grep bookinfo
# Expected: workload entries for bookinfo pods

# Alternative: check ztunnel logs
oc logs -n ztunnel -l app=ztunnel --tail=50 | grep -i bookinfo
# Expected: log lines showing workload identity for bookinfo pods
```

### Step 6: deploy a waypoint proxy for L7 observability

In ambient mode, ztunnel handles only L4 (TCP) traffic. To get L7 (HTTP) metrics and distributed
tracing spans, the namespace needs a waypoint proxy.

```bash
# Deploy a waypoint for the bookinfo namespace
istioctl waypoint apply -n bookinfo --enroll-namespace

# Wait for the waypoint to be ready
oc wait --for=condition=Programmed gateway/waypoint -n bookinfo --timeout=60s

# Verify the waypoint pod is running
oc get pods -n bookinfo -l istio.io/gateway-name=waypoint
# Expected: 1/1 Running
```

If `istioctl` is not available, create the Gateway resource and enroll the namespace manually:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: waypoint
  namespace: bookinfo
  labels:
    istio.io/waypoint-for: service
spec:
  gatewayClassName: istio-waypoint
  listeners:
    - name: mesh
      port: 15008
      protocol: HBONE
```

```bash
oc apply -f waypoint.yaml
oc label namespace bookinfo istio.io/use-waypoint=waypoint
```

The namespace label is required to route traffic through the waypoint. Without it, the waypoint
runs but traffic bypasses it.

Verify traffic routes through the waypoint:

```bash
istioctl ztunnel-config services --namespace bookinfo 2>/dev/null | grep waypoint
# Expected: bookinfo services show "waypoint" in the waypoint column
```

Add a PodMonitor so the waypoint's L7 metrics reach Prometheus (the policy's PodMonitor covers
ztunnel, not user-created waypoints). This follows the same annotation-based relabeling pattern
as the ztunnel PodMonitor in the policy:

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PodMonitor
metadata:
  name: waypoint-monitor
  namespace: bookinfo
spec:
  selector:
    matchExpressions:
      - key: istio-prometheus-ignore
        operator: DoesNotExist
  podMetricsEndpoints:
    - path: /stats/prometheus
      interval: 30s
      relabelings:
        - action: keep
          sourceLabels:
            - __meta_kubernetes_pod_container_name
          regex: istio-proxy
        - action: keep
          sourceLabels:
            - __meta_kubernetes_pod_annotationpresent_prometheus_io_scrape
        - action: replace
          regex: (\d+);(([A-Fa-f0-9]{1,4}::?){1,7}[A-Fa-f0-9]{1,4})
          replacement: '[$2]:$1'
          sourceLabels:
            - __meta_kubernetes_pod_annotation_prometheus_io_port
            - __meta_kubernetes_pod_ip
          targetLabel: __address__
        - action: replace
          regex: (\d+);((([0-9]+?)(\.|$)){4})
          replacement: $2:$1
          sourceLabels:
            - __meta_kubernetes_pod_annotation_prometheus_io_port
            - __meta_kubernetes_pod_ip
          targetLabel: __address__
```

```bash
oc apply -f waypoint-podmonitor.yaml
```

### Step 7: validate traffic flows through the mesh

```bash
# Generate traffic
oc exec -n bookinfo deploy/ratings-v1 -- curl -s productpage.bookinfo.svc.cluster.local:9080/productpage | head -5
# Expected: HTML response from productpage

# Check waypoint is handling L7 traffic
oc logs -n bookinfo -l istio.io/gateway-name=waypoint --tail=20
# Expected: access logs showing HTTP requests
```

### Step 8: check Kiali (baseline, no tracing)

Access Kiali:

```bash
oc get route kiali -n istio-system -o jsonpath='{.spec.host}'
```

Open the route in a browser (HTTPS). Log in with OpenShift credentials.

**Expected in Kiali:**

- **Graph view**: Select the `bookinfo` namespace. The topology graph should show traffic flow
  between productpage, reviews, details, and ratings services. With a waypoint proxy, edges show
  HTTP status codes and response times.
- **Workloads view**: Each workload should show as healthy. The "Istio Config" column may show
  warnings if no authorization policies exist (expected for a test).
- **No tracing tab**: The distributed tracing section should be absent or show "Tracing is not
  available" since the tracing backend is not deployed.

### Step 9: check Prometheus metrics

```bash
# In the OCP web console: Observe → Metrics

# L4 metrics from ztunnel (always available in ambient)
istio_tcp_connections_opened_total{namespace="bookinfo"}
istio_tcp_sent_bytes_total{namespace="bookinfo"}
istio_tcp_received_bytes_total{namespace="bookinfo"}

# L7 metrics from waypoint proxy (available after step 6)
istio_requests_total{namespace="bookinfo"}
istio_request_duration_milliseconds_bucket{namespace="bookinfo"}
```

**Expected:** TCP metrics from ztunnel plus HTTP request metrics from the waypoint proxy. Without
the waypoint, only L4 (TCP) metrics are available.

## Phase 2: enable tracing

### Step 10: add the tracing label

Add to the managed cluster's values file:

```yaml
servicemesh3operator-tempo: 'true'
```

This triggers the tracing policy placement because the Placement for
`policy-servicemesh3-ambient-tracing` requires both `servicemesh3-ambient: true` AND
`servicemesh3operator-tempo: true`.

### Step 11: wait for tracing policy compliance

Verify the Tempo label propagated to the ManagedCluster:

```bash
oc get managedcluster <cluster-name> -o json | jq -r '.metadata.labels["autoshift.io/servicemesh3operator-tempo"]'
# Expected: true
```

```bash
# Verify the tracing PlacementDecision includes this cluster
oc get placementdecision -n <policy-namespace> \
  -l cluster.open-cluster-management.io/placement=placement-policy-servicemesh3-ambient-tracing \
  -o jsonpath='{.items[*].status.decisions[*].clusterName}'
# Expected: cluster name appears in the output

oc get policy policy-servicemesh3-ambient-tracing -n <policy-namespace> -o jsonpath='{.status.compliant}'
# Expected: Compliant (may take a few minutes for the full stack)
```

### Step 12: verify the tracing stack on the managed cluster

```bash
# tracing-system namespace exists
oc get ns tracing-system
# Expected: Active

# OTel collector running in istio-system
oc get pods -n istio-system -l app.kubernetes.io/name=otel-collector
# Expected: 1/1 Running

# TempoStack components in tracing-system
oc get pods -n tracing-system
# Expected: tempo-servicemesh-* pods (distributor, querier, query-frontend, ingester, compactor)

# TempoStack status
oc get tempostack tempo-servicemesh -n tracing-system -o jsonpath='{.status.conditions}'
# Expected: Ready condition True

# Tempo query-frontend route
oc get route -n tracing-system
# Expected: a route for the Jaeger query UI

# ObjectBucketClaim bound
oc get obc tempo-bucket-odf -n tracing-system -o jsonpath='{.status.phase}'
# Expected: Bound
```

### Step 13: verify the tracing patches applied to Istio, Telemetry, and Kiali

```bash
# Istio now has tracing enabled
oc get istio default -o jsonpath='{.spec.values.meshConfig.enableTracing}'
# Expected: true

# Istio has the OTel extension provider
oc get istio default -o jsonpath='{.spec.values.meshConfig.extensionProviders}' | python3 -m json.tool
# Expected: [{"name": "otel", "opentelemetry": {"port": 4317, "service": "otel-collector.istio-system.svc.cluster.local"}}]

# Telemetry CR now has BOTH Prometheus metrics AND otel tracing providers
oc get telemetry enable-prometheus-metrics -n istio-system -o yaml
# Expected: spec.metrics with prometheus provider AND spec.tracing with otel provider

# Kiali has tracing configured
oc get kiali kiali -n istio-system -o jsonpath='{.spec.external_services.tracing}' | python3 -m json.tool
# Expected: {"enabled": true, "provider": "tempo", "use_grpc": false,
#   "internal_url": "http://tempo-servicemesh-query-frontend.tracing-system.svc.cluster.local:3200", ...}
```

### Step 14: generate traffic and verify traces

The waypoint proxy deployed in Step 6 is required for L7 distributed tracing spans. Without it,
ztunnel produces only L4 telemetry and no trace spans appear in Tempo.

**Sampling note:** The tracing policy's Telemetry CR selects the otel provider but does not set
`randomSamplingPercentage`. Istio defaults to 1% sampling. For reliable test validation, temporarily
set 100% sampling:

```bash
oc apply -f - <<'EOF'
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata:
  name: test-full-sampling
  namespace: bookinfo
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: waypoint
  tracing:
  - randomSamplingPercentage: 100
    providers:
    - name: otel
EOF
```

The `targetRefs` is required because in ambient mode, namespace-scoped Telemetry does not apply to
waypoint proxies. The waypoint produces the L7 spans, so the override must target it explicitly.

Generate traffic:

```bash
for i in $(seq 1 20); do
  oc exec -n bookinfo deploy/ratings-v1 -- curl -s -o /dev/null productpage.bookinfo.svc.cluster.local:9080/productpage
  sleep 1
done
```

Remove the test override after validation:

```bash
oc delete telemetry test-full-sampling -n bookinfo
```

### Step 15: check distributed tracing spans

**Via the Tempo/Jaeger UI:**

```bash
oc get route -n tracing-system -l app.kubernetes.io/component=query-frontend -o jsonpath='{.items[0].spec.host}'
```

Open the route. Select service `productpage.bookinfo` from the dropdown. Click "Find Traces."

**Expected:**

- Traces appear showing the request path through bookinfo services.
- Each trace has multiple spans showing service-to-service calls routed through the waypoint.
- Span durations vary by environment; presence of spans is the success criterion, not specific
  timing.

**Via Kiali (now with tracing):**

- Open Kiali, navigate to the `bookinfo` namespace graph.
- Click on a service (such as `productpage`). The detail panel should now have a **Traces** tab.
- The traces tab shows recent traces with timing breakdown.
- Click a trace to see the span waterfall view.

### Step 16: validate the trace pipeline end to end

```bash
# Verify OTel collector is receiving spans
oc logs -n istio-system -l app.kubernetes.io/name=otel-collector --tail=20
# Expected: no errors, possibly exporter metrics

# Verify Tempo distributor is ingesting
oc logs -n tracing-system -l app.kubernetes.io/component=distributor --tail=20
# Expected: no errors about storage or ingestion

# Query Tempo directly for traces (optional)
TEMPO_ROUTE=$(oc get route -n tracing-system -l app.kubernetes.io/component=query-frontend -o jsonpath='{.items[0].spec.host}')
curl -sk "https://${TEMPO_ROUTE}/api/traces?service=productpage.bookinfo&limit=5" | python3 -m json.tool | head -20
# Expected: JSON with trace data
```

## Phase 3: validate the split (toggle tracing off)

This confirms that removing the tracing label leaves the core mesh intact.

### Step 17: remove the tracing label

Remove `servicemesh3operator-tempo: 'true'` from the cluster's values file.

### Step 18: verify policy unplacement

```bash
# Tracing PlacementDecision should no longer include this cluster
oc get placementdecision -n <policy-namespace> \
  -l cluster.open-cluster-management.io/placement=placement-policy-servicemesh3-ambient-tracing \
  -o jsonpath='{.items[*].status.decisions[*].clusterName}'
# Expected: cluster name does NOT appear

# Replicated tracing policy should be gone from the managed cluster namespace on the hub
oc get policy -n <cluster-name> | grep tracing
# Expected: no results

# Core mesh policy remains Compliant
oc get policy policy-servicemesh3-ambient -n <policy-namespace> -o jsonpath='{.status.compliant}'
# Expected: Compliant
```

### Step 19: verify core mesh still works

```bash
# Istio still healthy
oc get istio default -o jsonpath='{.status.state}'
# Expected: Healthy

# Traffic still flows
oc exec -n bookinfo deploy/ratings-v1 -- curl -s -o /dev/null -w "%{http_code}" productpage.bookinfo.svc.cluster.local:9080/productpage
# Expected: 200
```

**Important: musthave unplacement semantics.** Removing the tracing label unplaces the tracing
policy, but `musthave` merge semantics are additive. ACM does NOT reverse fields it previously
applied. The following persist on the managed cluster after unplacement:

- `enableTracing: true` and `extensionProviders` on the Istio CR
- The otel tracing provider on the Telemetry CR
- The tracing block on the Kiali CR
- The `tracing-system` namespace, TempoStack, OTel collector, and all tracing infrastructure

The core mesh policy does not remove these fields either — `musthave` enforces that its declared
fields are present, but has no opinion on fields it does not declare. Manual cleanup is required
to fully remove tracing config from the CRs. This is an install-time toggle by design; a runtime
on/off switch would require `mustonlyhave` semantics (which replaces the entire object, risking
field loss from other sources).

## Cleanup

```bash
# Remove the test workload and waypoint
oc delete project bookinfo

# Remove the ambient label from the cluster values to unplace both policies
# (remove servicemesh3-ambient: 'true' from the values file)
```

Note: removing the `servicemesh3-ambient` label unplaces the core mesh policy, but existing Istio,
IstioCNI, ZTunnel, and Kiali resources remain on the managed cluster until manually deleted. The
Sail Operator continues to run (it is managed by a separate operator install policy).

## Summary of what to look for

| Component | Without tracing | With tracing |
|---|---|---|
| `istio-system` namespace | istiod, kiali pods | + otel-collector pod |
| `ztunnel` namespace | ztunnel daemonset | unchanged |
| `istio-cni` namespace | istio-cni-node daemonset | unchanged |
| `tracing-system` namespace | does not exist | TempoStack pods, OBC |
| Istio CR `enableTracing` | not set | `true` |
| Istio CR `extensionProviders` | not set | otel provider |
| Telemetry CR | Prometheus metrics provider only | + otel tracing provider |
| Kiali tracing section | not set | Tempo backend configured |
| Kiali graph | topology, L4 metrics (L7 with waypoint) | + distributed traces on services |
| Prometheus metrics | `istio_tcp_*` from ztunnel, `istio_requests_*` from waypoint | unchanged |
| Distributed traces | not available | spans via waypoint through OTel to Tempo |
