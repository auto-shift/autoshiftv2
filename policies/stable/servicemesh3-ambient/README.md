# servicemesh3-ambient

Configures Red Hat OpenShift Service Mesh 3 in ambient mode. Ambient mode provides a sidecar-free
mesh architecture with transparent L4 capabilities through ztunnel and optional L7 processing
through waypoint proxies.

## Policies

This directory produces separate core-mesh and tracing policies with independent placements:

| Policy | Placement | Purpose |
|---|---|---|
| `policy-servicemesh3-ambient` | `servicemesh3-ambient: 'true'` | Core mesh: Istio, IstioCNI, ZTunnel, Kiali, monitoring |
| `policy-servicemesh3-ambient-tracing` | `servicemesh3-ambient: 'true'` AND `servicemesh3operator-tempo: 'true'` | Tempo, OpenTelemetry Collector, Istio and Kiali tracing patches |

The tracing policy depends on the core mesh policy and on storage infrastructure for the Tempo
S3 backend.

## Dependencies

### Core mesh

| Dependency | Policy |
|---|---|
| Sail Operator | `policy-servicemesh3-operator-install` |
| Kiali Operator | `policy-kiali-operator-install` |
| User workload monitoring | `policy-uwm-enable-test` |

### Tracing (additional)

| Dependency | Policy |
|---|---|
| Core mesh | `policy-servicemesh3-ambient` |
| Tempo Operator | `policy-tempo-operator-install` |
| OpenTelemetry Operator | `policy-opentelemetry-operator-install` |
| Red Hat OpenShift Data Foundation storage cluster | `policy-storage-cluster-test` |

## Configuration labels

Set these in a clusterset or per-cluster values file. See `autoshift/values/clustersets/_example.yaml`
for the full catalog.

| Label | Default | Effect |
|---|---|---|
| `servicemesh3-ambient` | `false` | Gates the core mesh Placement |
| `servicemesh3operator-istio-version` | `v1.31-latest` | Version on the Istio, IstioCNI, and ZTunnel CRs |
| `servicemesh3operator-tempo` | `false` | Gates the tracing Placement |

### Structured config

New runtime settings use the rendered-config ConfigMap rather than labels. Set values under the
`config.servicemesh3-ambient` key in a clusterset or per-cluster values file.

| Key | Allowed values | Default | Effect |
|---|---|---|---|
| `mtls.mode` | `STRICT`, `PERMISSIVE` | `STRICT` | Mesh-wide PeerAuthentication mTLS mode in `istio-system` |

Example override in a clusterset values file:

```yaml
hubClusterSets:
  hub:
    config:
      servicemesh3-ambient:
        mtls:
          mode: PERMISSIVE
```

## Deployed components

### Core mesh (manifests/)

| Component | Namespace | Resource |
|---|---|---|
| Namespaces | `istio-system`, `istio-cni`, `ztunnel` | Mesh infrastructure namespaces |
| Network | cluster | Sets `routingViaHost: true` for ambient CNI compatibility |
| IstioCNI | istio-cni | CNI plugin for transparent traffic capture |
| Istio control plane | istio-system | istiod for xDS configuration (ambient profile) |
| ZTunnel | `ztunnel` | Per-node L4 proxy DaemonSet for mTLS |
| Kiali | istio-system | Service mesh visualization with OpenShift OAuth |
| Telemetry | istio-system | Enables Prometheus metrics for all proxies |
| ServiceMonitor | istio-system | Prometheus scraping for istiod |
| PodMonitor | `ztunnel` | Prometheus scraping for ztunnel L4 metrics |
| ClusterRoleBinding | cluster | Kiali monitoring RBAC |
| PeerAuthentication | istio-system | Mesh-wide mTLS mode from `config.servicemesh3-ambient.mtls.mode` |

### Cluster network ownership

The core policy manages the singleton `Network.operator.openshift.io/cluster` resource and enforces
`spec.defaultNetwork.ovnKubernetesConfig.gatewayConfig.routingViaHost: true`. This is a cluster-wide
Red Hat OpenShift Container Platform network setting, not an ambient-mesh setting. On an OVN-Kubernetes
cluster, it changes pod egress from the default shared gateway mode to local gateway mode: traffic
from every pod goes through the host networking stack on its node and follows that host's routing
table. It affects workloads outside the mesh as well.

Before enabling `servicemesh3-ambient`, coordinate with the cluster network owner. Confirm that the
cluster uses OVN-Kubernetes, that host routes, firewalls, and network address translation support
the intended egress paths, and that no other policy or administrator owns this field. Local gateway
mode does not receive Open vSwitch hardware-offload benefits. The Cluster Network Operator can
apply this field after installation, but convergence can take up to 30 minutes. Validate ordinary
workload egress, not only mesh traffic, before treating the change as complete.

When `autoshift.dryRun` is `true`, the core policy is inform-only. It reports the required
`routingViaHost` value but does not create or change the `Network` resource.

The policy uses `musthave`. Removing the `servicemesh3-ambient` label stops enforcement but leaves
`routingViaHost: true` in place. To roll back, first confirm that the ambient mesh no longer needs
local gateway mode and that the network owner approves the change. Then remove
`servicemesh3-ambient` from the cluster's values, confirm that the policy no longer targets the
cluster and is no longer enforcing `routingViaHost`, and only then restore the shared gateway mode:

```bash
oc patch network.operator.openshift.io cluster --type=merge \
  --patch '{"spec":{"defaultNetwork":{"ovnKubernetesConfig":{"gatewayConfig":{"routingViaHost":false}}}}}'
```

The current core policy owns this prerequisite together with the ambient mesh. A future separate
prerequisites policy could make that ownership and Placement independent; until then, enabling the
ambient policy opts the entire cluster into local gateway mode. See the [Red Hat OpenShift Container
Platform gateway configuration documentation](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/networking-ovn_kubernetes_architecture_con)
for the upstream behavior and verification procedure.

### Tracing (manifests-tracing/)

| Component | Namespace | Resource |
|---|---|---|
| Istio tracing patch | istio-system | Adds OpenTelemetry extension provider to Istio CR |
| Telemetry tracing | istio-system | Enables trace export to the OTEL collector |
| Kiali tracing patch | istio-system | Adds Tempo query URL to Kiali CR |
| Namespace | tracing-system | Tracing infrastructure namespace |
| OpenTelemetryCollector | istio-system | Receives spans from Istio, exports to Tempo |
| ObjectBucketClaim | tracing-system | Red Hat OpenShift Data Foundation S3 bucket for Tempo storage |
| Secret | tracing-system | S3 credentials derived from the OBC |
| ConfigMap | tracing-system | S3 CA bundle for Tempo |
| TempoStack | tracing-system | Distributed tracing backend with Jaeger query |

## Waypoint proxies

The core mesh provides L4 mTLS and TCP telemetry through ztunnel. For L7 features (HTTP metrics,
authorization policies, distributed tracing), deploy a waypoint proxy in each application namespace:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: <namespace>-waypoint
  namespace: <namespace>
  labels:
    istio.io/waypoint-for: service
spec:
  gatewayClassName: istio-waypoint
  listeners:
    - name: mesh
      port: 15008
      protocol: HBONE
```

Then label the namespace to route traffic through the waypoint:

```bash
oc label namespace <namespace> istio.io/use-waypoint=<namespace>-waypoint
```

The `istio.io/use-waypoint` value is the name of the Gateway resource, not a fixed string.

### Waypoint metrics

Waypoint proxies need a PodMonitor in the application namespace for L7 metrics such as
`istio_requests_total` to appear in Kiali. The ztunnel PodMonitor only provides L4 TCP metrics.
The Sail Operator does not create this automatically. See
`policies/community/servicemesh3-ambient-demo/` for a working example.

## Disabling tracing

Removing the `servicemesh3operator-tempo: 'true'` label from a cluster stops policy enforcement but
does not remove resources the tracing policy already created. The `musthave` patches on the Istio CR,
Telemetry CR, and Kiali CR persist, as do the TempoStack, OpenTelemetryCollector,
ObjectBucketClaim, and the `tracing-system` namespace. This is consistent with how all AutoShift
policies behave: placement removal stops enforcement, not resource cleanup.

The core-mesh policy uses `musthave` on these shared CRs and does not specify the tracing fields, so
it does not remove them. Explicit cleanup is required.

Before running cleanup commands, remove `servicemesh3operator-tempo` from the cluster's values and
confirm that the tracing policy no longer targets the cluster. Otherwise an in-flight reconciliation
can reapply the fields during cleanup. To verify, check whether the cluster still shows in the
tracing Placement decisions on the hub:

```bash
oc get placementdecision -n <policy-namespace> \
  -l cluster.open-cluster-management.io/placement=placement-policy-servicemesh3-ambient-tracing \
  -o jsonpath='{.items[*].status.decisions[*].clusterName}'
```

When the cluster name is no longer displayed in the output, proceed with cleanup:

```bash
# Remove tracing fields from the Istio CR
oc patch istio default -n istio-system --type=json -p '[
  {"op":"remove","path":"/spec/values/meshConfig/enableTracing"},
  {"op":"remove","path":"/spec/values/meshConfig/extensionProviders"}
]'

# Remove the tracing section from the Telemetry CR (preserves metrics)
oc patch telemetry enable-prometheus-metrics -n istio-system --type=json \
  -p '[{"op":"remove","path":"/spec/tracing"}]'

# Remove the tracing section from the Kiali CR
oc patch kiali kiali -n istio-system --type=json \
  -p '[{"op":"remove","path":"/spec/external_services/tracing"}]'

# Remove tracing infrastructure (namespace deletion removes the OBC, Secret, and ConfigMap)
oc delete otelcol otel -n istio-system
oc delete tempostack servicemesh -n tracing-system
oc delete namespace tracing-system
```

## Verification

```bash
# Core components
oc get istio,istiocni,ztunnel
oc get pods -n istio-system
oc get pods -n istio-cni
oc get pods -n ztunnel

# Mesh enrollment (choose ztunnel instance with -n ztunnel)
istioctl ztunnel-config services -n ztunnel | grep <namespace>

# Kiali dashboard
oc get route kiali -n istio-system

# Tracing (when enabled)
oc get tempostack -n tracing-system
oc get otelcol -n istio-system
```
