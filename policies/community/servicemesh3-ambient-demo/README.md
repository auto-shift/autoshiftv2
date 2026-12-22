# servicemesh3-ambient-demo

End-to-end demonstration of Red Hat OpenShift Service Mesh 3 ambient mode.

## What it deploys

This policy deploys the [Istio bookinfo](https://istio.io/latest/docs/examples/bookinfo/) sample
application into a namespace enrolled in the ambient mesh with a waypoint proxy for L7 processing
and two traffic generators that exercise both ingress and mesh-internal paths.

| Resource | Purpose |
|---|---|
| Namespace `bookinfo-demo` | Labeled with `istio.io/dataplane-mode: ambient` and `istio.io/use-waypoint: bookinfo-waypoint` |
| Bookinfo application | 4 services, 6 deployments (productpage, details, ratings, reviews v1, v2, and v3) |
| Gateway `bookinfo-waypoint` | Waypoint proxy for L7 metrics, authorization, and tracing |
| PodMonitor `istio-waypoint-monitor` | Scrapes waypoint Envoy for L7 metrics (see [Waypoint metrics](#waypoint-metrics)) |
| Gateway `bookinfo-ingress` | Kubernetes Gateway API ingress (istio class, HTTP), on a ClusterIP Service |
| ConfigMap `bookinfo-ingress-options` | Sets the ingress Gateway's generated Service to ClusterIP, through `spec.infrastructure.parametersRef` |
| HTTPRoute `productpage` | Routes ingress Gateway traffic to the productpage Service |
| Route `bookinfo` | Edge-terminated OpenShift Route to the ingress Gateway, for access from outside the cluster |
| Deployment `traffic-gen-ingress` | Sends requests through the ingress Gateway every 5 seconds (opted out of ambient with `istio.io/dataplane-mode: none`) |
| Deployment `traffic-gen-mesh-internal` | Sends requests directly to the productpage Service every 5 seconds (enrolled in ambient mesh) |

## Traffic generators

Two traffic generators exercise different paths through the mesh:

- **`traffic-gen-ingress`** is opted out of the mesh (`istio.io/dataplane-mode: none`) and sends
  requests through the ingress Gateway, simulating external client traffic.
- **`traffic-gen-mesh-internal`** inherits ambient enrollment from the namespace and calls the
  productpage Service directly, generating in-mesh east-west traffic that traverses the waypoint.

Both generators produce logs showing the HTTP status code every 5 seconds.

## Waypoint metrics

The `istio-waypoint-monitor` PodMonitor scrapes the named `metrics` port (15020) on waypoint proxy
pods at `/stats/prometheus` for L7 metrics such as `istio_requests_total` and
`istio_request_duration_milliseconds`. Waypoint pods are selected by the
`gateway.istio.io/managed: istio.io-mesh-controller` label that the Sail Operator Helm template
sets on all managed gateway deployments.

No upstream PodMonitor YAML exists for waypoint proxies specifically. The Sail Operator confirms
waypoint pods expose `istio-proxy` with `prometheus.io` annotations and the named `metrics` port,
so targeting it directly keeps the config minimal.

The Red Hat OpenShift Service Mesh 3.x observability guide references `istio-waypoint-monitor` as
a scrape target that should appear in the OpenShift user-workload monitoring targets list, and
notes that the PodMonitor must be applied in each mesh namespace because OpenShift monitoring
ignores the `namespaceSelector` field.

References:

- [Red Hat OpenShift Service Mesh observability](https://docs.redhat.com/en/documentation/red_hat_openshift_service_mesh/latest/observe-ossm_about_observability_service_mesh): waypoint monitor targets, user-workload monitoring integration
- [Istio ambient waypoint configuration](https://istio.io/latest/docs/ambient/usage/waypoint/): L7 metrics through waypoints
- [Istio standard metrics reference](https://istio.io/latest/docs/reference/config/metrics/): `istio_requests_total` and related metrics

## External access

The ingress Gateway points `spec.infrastructure.parametersRef` at the `bookinfo-ingress-options`
ConfigMap, whose `service` key sets the type of the Service Istio generates for the Gateway to
ClusterIP instead of the default `LoadBalancer`. Without it, a cloud cluster gets a public load
balancer for the demo, and a bare-metal cluster without MetalLB never assigns the Gateway an
address. The `bookinfo` Route exposes the Gateway on the cluster's ingress
domain with the router's certificate instead.

The Route reaches the ingress Gateway, which is not enrolled in the mesh and forwards into it over
HBONE, so it works under the mesh-wide STRICT PeerAuthentication. A Route straight to the
productpage Service would be refused under STRICT, because the router is not in the mesh.

On a cluster that deployed the demo before this change, the ConfigMap switches the existing
Service to ClusterIP, and the cloud provider removes the load balancer.

References:

- [Red Hat OpenShift Service Mesh: Getting traffic into a mesh](https://docs.redhat.com/en/documentation/red_hat_openshift_service_mesh/latest/configure-ossm_configure_gateway_traffic_routing): exposing a gateway through a `LoadBalancer` Service or the OpenShift Router
- [Istio Gateway API: automated deployment](https://istio.io/latest/docs/tasks/traffic-management/ingress/gateway-api/#automated-deployment): customizing the Service Istio generates for a Gateway through `spec.infrastructure.parametersRef`

## Dependencies

Requires `policy-servicemesh3-ambient` (the core mesh infrastructure), which provides mesh-wide
mTLS STRICT via PeerAuthentication.

## Labels

| Label | Value | Effect |
|---|---|---|
| `servicemesh3-ambient` | `true` | Required by the dependency on `policy-servicemesh3-ambient` |
| `servicemesh3-ambient-demo` | `true` | Places this policy on the cluster |

## Teardown

Removing the `servicemesh3-ambient-demo` label stops policy enforcement but does not delete the
demo resources. To clean up:

```bash
oc delete namespace bookinfo-demo
```

## Validation

The test policy (`policy-servicemesh3-ambient-demo-test`) reports NonCompliant until all six bookinfo
deployments have available replicas, both Gateways (waypoint and ingress) are programmed, the
HTTPRoute is accepted with resolved refs, the Route is admitted, and both traffic generators are
available.

After the policy is Compliant, verify the mesh integration:

```bash
# Confirm ztunnel routes traffic through the waypoint
istioctl ztunnel-config services -n ztunnel | grep bookinfo-demo

# Verify ingress traffic generator is succeeding (200s)
oc logs -n bookinfo-demo deploy/traffic-gen-ingress --tail=5

# Verify mesh-internal traffic generator is succeeding (200s)
oc logs -n bookinfo-demo deploy/traffic-gen-mesh-internal --tail=5

# External access through the Route
echo "https://$(oc get route bookinfo -n bookinfo-demo -o jsonpath='{.spec.host}')/productpage"

# Check Kiali traffic graph for the bookinfo-demo namespace
```
