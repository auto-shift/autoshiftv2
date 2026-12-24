# connectivity-link

Installs Red Hat Connectivity Link and creates the Kuadrant stack it manages: Authorino for
authentication and authorization, and Limitador for rate limiting. Models-as-a-Service in Red Hat
OpenShift AI enforces API keys through Authorino and quotas through Limitador, so a MaaS gateway
never programs without this stack.

## Policies

| Policy | Mode | What it does |
|---|---|---|
| `policy-rhcl-gatewayclass` | enforce | The `openshift-default` GatewayClass, which brings in the Gateway API provider and the Istio CRDs. See [The GatewayClass comes first](#the-gatewayclass-comes-first) |
| `policy-rhcl-gatewayclass-ready` | inform | The GatewayClass is `Accepted` and the `EnvoyFilter` CRD exists |
| `policy-rhcl-operator-install` | enforce | The `rhcl-operator` subscription, in `openshift-operators`. Waits for `policy-rhcl-gatewayclass-ready` |
| `policy-rhcl-kuadrant` | enforce | The `kuadrant-system` namespace, the `Kuadrant` and the cluster-wide `Authorino`. Waits for the Operator |
| `policy-rhcl-ready` | inform | `Kuadrant` reports `Ready` |
| `policy-rhcl-authorino-cert` | enforce | Annotates the Authorino Service so service-ca issues its serving certificate. Waits for `policy-rhcl-ready` |
| `policy-rhcl-authorino-cert-ready` | inform | The `authorino-server-cert` Secret exists |

`rhcl` abbreviates the policy names to stay within the 40-character limit.

## Enabling

```yaml
hubClusterSets:
  hub:
    labels:
      connectivity-link: 'true'
      connectivity-link-subscription-name: rhcl-operator
      connectivity-link-channel: stable-1.5
      connectivity-link-source: redhat-operators
      connectivity-link-source-namespace: openshift-marketplace
      # connectivity-link-version: 'rhcl-operator.v1.x.y'   # optional CSV pin
```

Set labels in values files only. The `cluster-labels` policy stamps them onto each cluster.

## Packaging: 1.5 and 1.4

The channel decides which packaging you get. The policy defaults to `stable-1.5`, which needs
OpenShift 4.20 or later. The `rhcl-operator` package's own default channel, `stable`, ends at 1.4.3
and receives no further updates.

- **1.5:** the bundle declares no OLM dependencies. Its one Deployment,
  `kuadrant-operator-controller-manager`, deploys the Authorino, Limitador, DNS and MCP Gateway
  Operators itself through a `KuadrantControlPlane` custom resource, applies their CRDs, and takes
  their images from the bundle's related images.
- **1.4:** OLM installs the Authorino, Limitador and DNS Operators as separate dependencies of
  `rhcl-operator`, each with its own CSV.

The policies are the same for both versions, and install none of those Operators by name.

Do not manage or delete the `KuadrantControlPlane` named `default`. The Operator creates it, and
deleting it cascade-deletes Authorino, Limitador, DNS and the MCP Gateway.

## Upgrading from 1.4

Operator Lifecycle Manager upgrades to 1.5 only from 1.4.4 or later, and the `stable` channel ends at
1.4.3. A cluster on 1.4.3 whose channel changes straight to `stable-1.5` stays on 1.4.3. Change the
label in two steps:

1. Set `connectivity-link-channel: stable-1.4` and wait until the installed version is 1.4.6.
2. Set `connectivity-link-channel: stable-1.5`. The Operator moves through each 1.5 release to the
   newest one.

Check the installed version between the steps:

```bash
oc get subscriptions.operators.coreos.com rhcl-operator -n openshift-operators \
  -o jsonpath='{.status.installedCSV}{"\n"}'
```

- **No channel label:** the cluster follows the `stable-1.5` default. Set the label to `stable-1.4`
  first when it runs 1.4.
- **Pinned versions:** `config.connectivity-link.versions` must list every version on the path, from
  1.4.4 to the target, because the Operator installs each one in turn.
- **Disconnected clusters:** mirror every version on the path from both channels.

## Who can create Connectivity Link resources

From 1.5.3 the Operator allows only users who can create `Kuadrant` resources in every namespace to
create one, and it removes the cluster roles that 1.4 leaves behind. It does not change role
aggregation in Operator Lifecycle Manager (CVE-2026-133354), which still gives project
administrators and editors access to the other Connectivity Link resources. Red Hat describes how to
turn it off in
[Mitigating CVE-2026-133354 on clusters that use Connectivity Link](https://access.redhat.com/kb/7151380).

List the `Kuadrant` resources after an upgrade. Only `kuadrant` in `kuadrant-system` comes from this
policy, and the Operator does not remove one that somebody else created earlier:

```bash
oc get kuadrants.kuadrant.io -A
```

## The GatewayClass comes first

On OpenShift, the Gateway API provider for Connectivity Link is the cluster's own Gateway API
controller. Creating a GatewayClass with `controllerName: openshift.io/gateway-controller/v1` is what
makes the cluster ingress operator install OpenShift Service Mesh 3, and with it the Istio CRDs.

The 1.5 Operator needs those CRDs to start. On a cluster with no such GatewayClass,
`kuadrant-operator-controller-manager` exits at startup with
`no matches for kind "EnvoyFilter" in version "networking.istio.io/v1alpha3"`, the CSV goes
`Failed`, and `Kuadrant` never exists. A cluster where something else already created a
GatewayClass, for example for a MaaS gateway, never shows this.

`policy-rhcl-gatewayclass` creates `openshift-default` with no dependencies, and the Operator
install waits until it is `Accepted` and the `EnvoyFilter` CRD exists. Other policies that apply
the same GatewayClass, such as mcp-gateway, agree with it.

## The Kuadrant stack

The subscription installs the Operator into `openshift-operators`. The components that enforce
anything run from `kuadrant-system`, and exist only once the `Kuadrant` and `Authorino` custom
resources do.

- `Kuadrant` enables observability, so the Operator creates the Limitador and Authorino monitors
  that user workload monitoring scrapes. MaaS usage metrics depend on them.
- `Authorino` is cluster-wide, because MaaS authorizes requests for every model namespace through
  one instance.
- `policy-rhcl-ready` matters because MaaS waits for `Kuadrant` to be `Ready`. Without this check
  the failure surfaces much later, as a MaaS Gateway that never programs, with nothing pointing back
  here.

## Authorino TLS, and the deadlock it avoids

MaaS talks to Authorino over TLS, with a serving certificate from OpenShift's service-ca operator.
The pieces are circular:

1. Authorino will not start with TLS enabled until its certificate Secret exists.
2. service-ca issues the certificate when the Authorino Service is annotated.
3. The Authorino Operator creates that Service only once Authorino starts.

Requesting TLS in the initial `Authorino` therefore guarantees it never starts, and leaves no
Service to annotate. `Kuadrant` then reports:

```
Ready=False AuthorinoNotReady: listener secret name authorino-server-cert not found
```

This policy drives `spec.listener.tls.enabled` from a managed-cluster lookup of the Secret, so the
sequence runs itself: Authorino starts with TLS off, its Service appears,
`policy-rhcl-authorino-cert` annotates it, service-ca issues the Secret, and the next evaluation
turns TLS on. Three details make this the only arrangement that converges:

- `spec.listener.tls` is a required field, so it cannot be left to the Operator's default.
- `musthave` merges, so removing the field from a manifest would not remove it from a cluster that
  already has it. Only driving the value converges.
- Only one enforcing policy can own the field. Two policies writing it would fight on every
  evaluation.

The certificate comes from service-ca, not from cert-manager, as in the Red Hat procedure for MaaS:
the Envoy-to-Authorino connection is trusted through the cluster's internal CA bundle.

## Configuration

The `Authorino` and `Kuadrant` specs are read from `config.connectivity-link`, the same key the
version pin uses, and merged over the policy's base. Maps merge key by key, the configured value
wins. A field removed from config returns to its base value when the base states it (clusterWide,
replicas, the Authorino log fields, oidcServer TLS), because the base is written on every
evaluation. A field the base does not state stays at its live value: `musthave` never removes a
field, so to clear one, set it in config to the operator's documented default rather than deleting
the key.

```yaml
hubClusterSets:
  hub:
    config:
      connectivity-link:
        authorino:            # base: clusterWide true, replicas 1, logLevel info, logMode production, oidcServer TLS off
          replicas: 2
          logLevel: debug
        kuadrant:             # base: observability.enable true
          observability:
            enable: true
```

`authorino.listener.tls` is the exception: it always follows the service-ca certificate, as
described in the previous section, so a configured value is dropped. Other `listener` fields are
kept.

## Operator memory, set on the Subscription

On Connectivity Link 1.5.0 the `kuadrant-operator-controller-manager` is OOMKilled at its shipped
memory limit (CONNLINK-1878). Later releases use less memory, but an upgrade from 1.4 passes through
1.5.0. The operator-install policy sets `spec.config.resources` on the
Subscription: requests `200m` CPU and `512Mi` memory, limits `200m` CPU and `2Gi` memory.

- **Not the Deployment:** OLM regenerates the operator Deployment from the CSV, so a patch applied
  to the Deployment directly is reset on the next reconcile or upgrade. The Subscription field is
  the one OLM applies and keeps.
- **CPU is restated:** `config.resources` replaces the container's whole resources block, so the
  CPU values are the shipped defaults, included to keep them.
- **Harmless on other versions,** where the shipped limit is enough.

Check that OLM applied it:

```bash
oc get deploy kuadrant-operator-controller-manager -n openshift-operators \
  -o jsonpath='{.spec.template.spec.containers[0].resources}{"\n"}'
```

## MCP Gateway

Connectivity Link 1.5 includes the MCP Gateway Operator. The Kuadrant Operator deploys it through
`KuadrantControlPlane`, with the other components, so no separate Operator is installed for it. The
MCP catalog in Red Hat OpenShift AI needs it. On 1.4 it is not included.

## Disconnected

Connectivity Link supports disconnected installs
([Install Connectivity Link, chapter 2](https://access.redhat.com/documentation/en-us/red_hat_connectivity_link/1.5/html-single/install_connectivity_link/index#con-rhcl-install-disconnected_rhcl-install-disconnected)).
On 1.5 the Kuadrant Operator deploys the Authorino, Limitador, DNS and MCP Gateway components from
images that are also the `rhcl-operator` bundle's related images, so mirroring `rhcl-operator` with
oc-mirror brings all of them. Two things to cover in the mirror configuration:

- The gateway's `wasm-shim` image is pulled from `registry.access.redhat.com/rhcl-1/`, not
  `registry.redhat.io`. An `ImageDigestMirrorSet` that covers only `registry.redhat.io` misses it,
  and the pod sits in `ImagePullBackOff`. The `config.disconnected.mirrors` example in the
  [developer guide](../../../docs/developer-guide.md) lists both registries.
- The Gateway API provider is OpenShift Service Mesh 3, and its Istio images are in neither the
  Connectivity Link catalog nor the OpenShift release payload. The cluster ingress operator
  installs the `servicemeshoperator3` package itself, at the exact version it names in its
  `GATEWAY_API_OPERATOR_VERSION` setting (`servicemeshoperator3.v3.3.1` on OpenShift 4.22.18), and
  no Subscription or CSV for it appears that a mirror check would notice. Mirror that package at
  that version from `redhat-operator-index`: a channel-head-only mirror skips it once the
  `stable` head moves on, and without it there is no `istiod` and no Gateway. Read the version
  from the running cluster with
  `oc get deployment ingress-operator -n openshift-ingress-operator -o yaml | grep -A1 GATEWAY_API_OPERATOR`,
  and check it again after every OpenShift z-stream update.

## Verifying

```bash
oc get gatewayclass openshift-default -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}{"\n"}'
oc get crd envoyfilters.networking.istio.io
oc get kuadrant kuadrant -n kuadrant-system -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'
oc get authorino authorino -n kuadrant-system -o jsonpath='{.spec.listener.tls.enabled}{"\n"}'
oc get secret authorino-server-cert -n kuadrant-system
oc get pods -n kuadrant-system
```
