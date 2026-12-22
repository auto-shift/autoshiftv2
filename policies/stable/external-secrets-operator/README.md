# external-secrets-operator AutoShift Policy

## Overview
This policy installs the external-secrets-operator operator by using AutoShift patterns.

New here? Start with [quickstart.md](quickstart.md) — paste-ready values-file examples for
each bootstrap trust mode, from empty deployment to consumed secrets.

## Status
✅ **Operator Installation**: Ready to deploy  
🔧 **Configuration**: Requires operator-specific setup (see below)

## Choose how secrets reach a cluster

[![Secret delivery options for External Secrets Operator, by security](../../../docs/diagrams/autoshift-eso-delivery-options.drawio.svg)](../../../docs/diagrams/autoshift-eso-delivery-options.drawio.svg)

Every copy of a secret is something to protect. Choose the most secure method a cluster can use,
in this order:

1. **Most secure: each cluster pulls from the store with its own identity.** Declare the store in
   `config.eso.secretStores` on every cluster. Have it authenticate with that cluster's own
   identity: cloud workload identity, or Vault JWT, Kubernetes or certificate authentication. No
   hub holds a copy, so a compromised hub cannot read the secrets from its own storage. It can
   still deploy policies to the clusters, so protect hub administrator access either way.
2. **Secure: Red Hat Advanced Cluster Management copies the secret inside the cluster's policy**
   with `fromSecret` or `copySecretData`. Use it for the first credential a cluster needs to reach
   the store, and for small values meant for specific clusters. It adds no trust on the hub and reaches only the
   clusters the policy is placed on.
3. **Least secure, last resort: the hub relay** (`config.eso.hubBootstrap`). Use it only when you
   need what the other methods cannot do. That means secrets that cross several hub tiers, an
   external store that only the top hub can reach, a refresh interval, or push secrets back to
   the parent.

| Security property | Cluster pulls from the store | Policy copy | Hub relay |
|---|---|---|---|
| Copies of the secret on hubs | None | Encrypted, in each placed cluster's namespace | Plain Secrets in each hub's `eso-shared` |
| Trust added to the hub API server | None | None | `APIServer.spec.clientCA` trusts the bootstrap CA |
| Damage if a signing key leaks | Limited to what the store grants that identity | Not applicable | The CA key can sign in to the hub as any user, including a cluster administrator |
| Revoking one cluster's access | In the store, immediately | Remove the placement, then delete the copied Secret on the cluster: ACM leaves it in place | Not possible per certificate: remove its RBAC, or rotate the CA |
| Who can read a delivered secret | The identity the store authorizes | Only clusters the policy is placed on | Every child of the hub, for anything in `eso-shared` |
| Credential lifetime | Short-lived where the store supports it | Until the hub Secret changes | Client certificate lifetime |

The hub relay is opt-in: nothing in it runs until `config.eso.hubBootstrap` is set. In
`selfSigned` mode it delivers each spoke's client key with `copySecretData`, so it depends on the
policy copy and adds its own exposure on top. If you run it:

- Keep the bootstrap CA key on the hub, and limit who can read Secrets in the `cert-manager`
  namespace there.
- Keep client certificate lifetimes short, so a leaked certificate expires quickly.
- Treat `eso-shared` as readable by every child, because it is (see the warning).
- Prefer `externalCA` mode where you can, so each spoke mints its own key and the key never
  leaves the spoke.

> [!WARNING]
> Every child of a hub can read every Secret in that hub's `eso-shared` namespace. The
> `hub-bootstrap-reader` Role there grants `get`, `list` and `watch` on all Secrets to every
> child's client certificate. Put only fleet-wide, low-value secrets in `eso-shared`. Deliver a
> secret meant for one cluster through a namespace of its own with
> `hubBootstrap.additionalReadStores`, or directly from the store.

### The hub relay across tiers

[![Hub relay across tiers for External Secrets Operator](../../../docs/diagrams/autoshift-eso-hub-relay.drawio.svg)](../../../docs/diagrams/autoshift-eso-hub-relay.drawio.svg)

On the hub of hubs, `policy-eso-hub-secrets` pulls store credentials from an external store into
`eso-shared`. Each child reads that namespace through its `hub-bootstrap` store, over the parent
hub API. A hub that serves children of its own lists a secret in `config.eso.secrets` to hold its
own copy in its `eso-shared`. Push secrets travel the other way, into the parent's
`eso-writeback` namespace.

## Architecture: cross-cluster cert auth flow

*Mechanism deep-dives: [the bootstrap store](mechanics.md#2-the-bootstrap-store-clustercluster-secret-transport) and [mTLS trust modes](mechanics.md#3-mtls-trust-modes) in mechanics.md.*

[![Hub bootstrap trust for External Secrets Operator](../../../docs/diagrams/autoshift-eso-bootstrap-trust.drawio.svg)](../../../docs/diagrams/autoshift-eso-bootstrap-trust.drawio.svg)

For the cluster→cluster bootstrap, an ESO `kubernetes`-provider store on a **spoke** reads
Secrets straight from the **hub** apiserver over **mutual TLS**. Two independent trust chains
are minted on the hub and meet at the spoke's store:

- **Client identity (blue)** — the spoke *proves who it is* to the hub. A self-signed
  bootstrap CA signs one client cert **per managed cluster** owned by this deployment (CN
  `<certCNPrefix>.<managedClusterName>.<baseDomain>`, RBAC'd to read Secrets in the hub's
  `sharedNamespace`, `eso-shared` by default); the CA is wired **additively** into the hub `APIServer.spec.clientCA`
  so the hub accepts those certs. This is the default `selfSigned` mode; the two external-CA
  modes share the same per-cluster identity contract — see [Trust modes](#trust-modes-configesohubbootstrapmode).
- **Server trust (green)** — the spoke *trusts the cert the hub presents*. The hub's existing
  serving CA is **discovered** (a matching `namedCertificates` entry if one serves the
  apiserver host, else the operator-managed signer) and shipped to the spoke as the store's
  `caProvider`. Nothing about the hub's serving setup is overwritten; no extra DNS is required.

```mermaid
flowchart TB
  classDef client fill:#e3f2fd,stroke:#1565c0,color:#0d2c54;
  classDef serve  fill:#e8f5e9,stroke:#2e7d32,color:#14361b;
  classDef wire   fill:#fff3e0,stroke:#e65100,color:#4a2500;
  classDef store  fill:#f3e5f5,stroke:#6a1b9a,color:#2e0a3d;
  classDef gate   fill:#fffde7,stroke:#f9a825,color:#4a3b00;

  subgraph HUB["HUB cluster — placed on hubClusterSets only"]
    direction TB
    G0["⛔ PRECURSOR GATE · policy-eso-boot-readiness-hub Compliant<br/>(← policy-eso-boot-prereqs RBAC — see Boot prerequisites)<br/>holds the hub boot policies Pending via spec.dependencies"]:::gate
    G0 ==>|gates · spec.dependencies| A1
    G0 ==>|gates · spec.dependencies| S0

    subgraph SIGN["CLIENT-SIGNING CHAIN · policy-eso-boot-clientca-self (runtime, cluster-admin)"]
      direction TB
      A1["ClusterIssuer hub-bootstrap-selfsigned<br/>selfSigned"]:::client
      A2["Certificate hub-bootstrap-ca (isCA)<br/>Secret hub-bootstrap-ca @ cert-manager<br/><b>the bootstrap CA — long-lived root</b>"]:::client
      A3["Issuer hub-bootstrap-ca-issuer @ cert-manager<br/>ca: hub-bootstrap-ca"]:::client
      A4["PER managed cluster owned by this deployment<br/>(ManagedCluster label autoshift.io/owning-namespace == policy ns):<br/>Certificate hub-bootstrap-client-&lt;cluster&gt; @ cert-manager · CN = certCNPrefix.cluster.baseDomain<br/>+ Role hub-bootstrap-reader in sharedNamespace (read for every child)<br/>+ per-cluster Role scoped to the Secret names the cluster declares"]:::client
      A1 -->|signs| A2 -->|backs| A3 -->|issues per-cluster client cert| A4
    end

    subgraph WIRE["clientCA wiring (additive — operator signers stay trusted)"]
      direction TB
      W1["ConfigMap hub-bootstrap-client-ca @ openshift-config<br/>= CA ca.crt"]:::wire
      W2["APIServer/cluster · spec.clientCA.name<br/>hub now TRUSTS certs signed by the bootstrap CA"]:::wire
      W1 --> W2
    end
    A2 -->|ca.crt| W1

    subgraph SERVE["SERVING-CA DISCOVERY · policy-eso-boot-serving-ca (runtime)"]
      direction TB
      S0["lookup APIServer/cluster + apiserverurl.openshift.io ClusterClaim<br/>derive apiserver host from spec.value"]:::serve
      S1{"namedCertificates entry<br/>whose names match the host?"}:::serve
      S2["YES → fromSecret openshift-config/NAMEDCERT tls.crt<br/>(leaf+intermediate chain; pins current serving leaf)"]:::serve
      S3["NO → fromConfigMap openshift-config-managed/<br/>kube-apiserver-server-ca (operator-managed signer)<br/>(rotation-clean default)"]:::serve
      S4["ConfigMap hub-bootstrap-hub-ca @ policy ns<br/>ca.crt = discovered serving CA"]:::serve
      S0 --> S1
      S1 -->|custom cert| S2 --> S4
      S1 -->|no match| S3 --> S4
    end
  end

  subgraph COPY["COPY · policy-eso-boot-store (HUB templates read policy ns → write spoke ESO ns)"]
    direction TB
    C1["Secret hub-bootstrap-client @ spoke ESO ns<br/>(client cert+key, from the deployment's policy ns)"]:::client
    C2["ConfigMap hub-bootstrap-hub-ca @ spoke ESO ns<br/>(serving CA ca.crt)"]:::serve
  end
  A4 -. cert/key Secret lives in policy ns .-> C1
  S4 -->|copied| C2

  subgraph SPOKE["SPOKE cluster — ESO consumes both halves"]
    direction TB
    GS["⛔ PRECURSOR GATE · policy-eso-boot-readiness-spoke Compliant<br/>holds policy-eso-boot-store Pending via spec.dependencies"]:::gate
    GS ==>|gates · spec.dependencies| ST
    ST["ClusterSecretStore (hub-bootstrap)<br/>provider.kubernetes.server.url = hubServer<br/>caProvider → hub-bootstrap-hub-ca / ca.crt  (SERVER trust)<br/>auth.cert → hub-bootstrap-client tls.crt/tls.key  (CLIENT id)<br/>remoteNamespace = sharedNamespace (eso-shared)"]:::store
    ES["ExternalSecrets → read Secrets from hub through the store"]:::store
    ST --> ES
  end
  C1 -->|auth.cert| ST
  C2 -->|caProvider| ST

  ST ==>|"presents client cert → validated by spec.clientCA"| W2
  ST ==>|"verifies hub serving cert ← ca.crt"| S4
```

> **Serving-cert rotation (named-cert path only).** The named-cert branch ships `tls.crt` —
> the **serving leaf chain**, not the issuing CA — so the spoke pins the current leaf. When the
> hub rotates its serving cert the spoke briefly distrusts it, then **self-heals**: the
> serving-ca policy re-discovers the new cert and the copy policy re-ships it as the store's
> `caProvider`. Recovery is a **two-hop** chain (serving-ca re-stash → copy re-ship), and each
> hop's *detection* latency is its **compliant** `evaluationInterval` (default 10m), not the 30s
> noncompliant one — so the fail-window can be tens of minutes with defaults. During it,
> already-synced Secrets persist; only refreshes/new pulls error. The **default-signer path has
> no such window** (it ships the CA bundle, not a leaf). A named serving cert for the external
> host always selects the leaf path; there is no setting that substitutes a CA bundle for it.

The same server-trust pattern, decoupled from the bootstrap hub, is available **per store** for a
*user-defined* kubernetes store reading an *arbitrary* remote apiserver: add a `caSource` to the
store and `policy-eso-secret-stores` delivers that CA into the store's own
`caProvider` ConfigMap in the per-cluster `<ManagedClusterName>` namespace (see
[Per-store server-CA delivery](#per-store-server-ca-delivery-casource)):

```mermaid
flowchart LR
  classDef serve fill:#e8f5e9,stroke:#2e7d32,color:#14361b;
  classDef store fill:#f3e5f5,stroke:#6a1b9a,color:#2e0a3d;
  G1["hub ConfigMap (store.caSource)<br/>namespace/name/key = remote serving CA"]:::serve
  G2["ConfigMap caProvider.name @ ManagedClusterName ns<br/>key = caProvider.key · policy-eso-secret-stores"]:::serve
  G3["same store · policy-eso-secret-stores<br/>caProvider → caProvider.name/ca.crt<br/>(namespace auto-filled = ManagedClusterName)"]:::store
  G1 -->|hub fromConfigMap → deliver| G2 -->|caProvider| G3
```

## Responsibilities — which policy owns what

Policies are grouped into PolicySets. **All placement lives in
`policy-generator-config.yaml`** (`policySets`, each with a `placementPath` to a Placement
file at the directory root). Policy manifests carry none. Most policies pair an *enforce*
ConfigurationPolicy (does the work, records per-item failures into a status ConfigMap) with an
*inform gate* (surfaces those failures as NonCompliant detail). The full ownership map lives in
[responsibilities.md](responsibilities.md):

- [PolicySet table](responsibilities.md#policysets) — what deploys where (hubs-only versus all clusters) and why the groups exist.
- [Per-file breakdown](responsibilities.md#per-file-breakdown) — every template file, its Policy, and each ConfigurationPolicy's concrete job; use it to answer "which policy owns that object?".

## Quick Deploy

### Test Locally
```bash
# A PolicyGenerator directory, not a Helm chart: rendering it needs the ${...}
# placeholders substituted first. The validation suite does that, resolves hub and
# spoke templates, and is what CI runs.
cd tools && go test -tags integration ./internal/resolver/...
```

### Enable on Clusters
Edit AutoShift values files to add the operator labels:

```yaml
# In autoshift/values/clustersets/hub.yaml (or other clusterset files)
hubClusterSets:
  hub:
    labels:
      external-secrets-operator: 'true'
      external-secrets-operator-subscription-name: 'openshift-external-secrets-operator'
      external-secrets-operator-channel: 'stable-v1'
      external-secrets-operator-source: 'redhat-operators'
      external-secrets-operator-source-namespace: 'openshift-marketplace'
      # external-secrets-operator-version: 'external-secrets-operator.v1.x.x'  # Optional: pin to specific CSV version

managedClusterSets:
  managed:
    labels:
      external-secrets-operator: 'true'
      external-secrets-operator-subscription-name: 'openshift-external-secrets-operator'
      external-secrets-operator-channel: 'stable-v1'
      external-secrets-operator-source: 'redhat-operators'
      external-secrets-operator-source-namespace: 'openshift-marketplace'
      # external-secrets-operator-version: 'external-secrets-operator.v1.x.x'  # Optional: pin to specific CSV version

# For specific clusters (optional override)
clusters:
  my-cluster:
    labels:
      external-secrets-operator: 'true'
      external-secrets-operator-channel: 'fast'  # Override channel for this cluster
```

Labels are defined in values files only — never directly on managed clusters. The cluster-labels policy handles propagating these labels from the values files to managed clusters.

### AutoShift Policy Discovery
New policies are automatically discovered by the ApplicationSet. In Git mode, the ApplicationSet uses a `policies/*` wildcard to pick up all subdirectories. No manual registration is required — simply adding your policy folder under `policies/` is sufficient.

## Configuration

Full key-by-key tables for every chart value, runtime config key, and label live in
[config-reference.md](config-reference.md); the underlying mechanisms (bootstrap store, trust
modes, two-hop credential transport, gates, cleanup) are described in
[mechanics.md](mechanics.md); a per-PolicySet / per-policy / per-ConfigurationPolicy ownership
map lives in [responsibilities.md](responsibilities.md); the sections below explain
configuration in context.

### Namespace Scope
This operator is configured as:
- **Cluster-scoped**: Manages resources across all namespaces (default)
- **Namespace-scoped**: Limited to specific target namespaces (if `targetNamespaces` enabled in values.yaml)

To change scope, edit `values.yaml` and uncomment/configure the `targetNamespaces` field.

### Version Control
This policy supports AutoShift's operator version control system:

- **Automatic Upgrades**: By default, the operator follows automatic upgrade paths within its channel
- **Version Pinning**: Add `external-secrets-operator-version` label to pin to a specific CSV version
- **Manual Control**: Pinned versions require manual updates to upgrade

To pin to a specific version, set the version label in your clusterset or per-cluster values file:
```yaml
external-secrets-operator-version: 'external-secrets-operator.v1.x.x'
```

Find available CSV versions:
```bash
# List available versions for this operator
oc get packagemanifests external-secrets-operator -o jsonpath='{.status.channels[*].currentCSV}'
```

### ExternalSecretsConfig passthrough (`externalSecretsConfig` / `config.eso.externalSecretsConfig`)

The install policy creates the singleton `ExternalSecretsConfig` CR (name `cluster`) that makes
the operator deploy the external-secrets pods. Its **spec** is not modeled field-by-field —
the chart value `externalSecretsOperator.externalSecretsConfig` *is* the default spec,
verbatim (any CRD field goes there), and `config.eso.externalSecretsConfig` in the AutoShift
values is a same-shaped override deep-merged over it at ACM propagation time (override wins).
Key summary: the `externalSecretsConfig` rows in
[config-reference.md](config-reference.md#externalsecretsoperator).
The rendered config already resolves the AutoShift values levels, so setting the key at any
level composes naturally.

Full precedence, highest first: **cluster (`clusters.<name>.config`) > clusterset
(`hubClusterSets`/`managedClusterSets.<set>.config`) > AutoShift deployment defaults
(top-level `config:`) > chart values file.**

**Lists replace wholesale.** sprig `merge` does no listMap-style keyed merging — a list set at
a higher level replaces the lower level's list entirely, `networkPolicies` included. This is a
deliberate, honest limitation: emulating the API server's `listType=map` semantics inside the
templates would be behavior that is hard to see and debug from the config alone. When you
override `networkPolicies`, restate every entry you still want — including the chart default's
`allow-https-egress` :443 rule.

Two operator rules apply to `networkPolicies`:

- **An empty list keeps the default.** `networkPolicies: []` is an empty value to sprig `merge`, so
  the chart default's `allow-https-egress` rule fills it back in. To drop that rule, set a non-empty
  list that leaves it out.
- **Removing an entry replaces the object.** The `ExternalSecretsConfig` CRD makes each entry's
  `name` and `componentName` immutable, so the API server rejects an update that drops an entry.
  When an entry on the live object is missing from config, `policy-eso-install` deletes and
  recreates `ExternalSecretsConfig` with the new list in one step. The ESO deployments keep running,
  and Secrets that are already synced stay in place. The operator does not delete the NetworkPolicy it created for
  the removed entry, `eso-user-<name>`, so the policy deletes it. Any other rejected update does
  not replace the object: it fails and names the reason.

Defaults always apply *unless* something above them overrides. One caveat: a **zero value**
(`0`, `false`, `""`) at one level cannot override a nonzero value from a lower-precedence
level (sprig `merge` treats destination zeros as empty and fills them) — set such values at
the lowest level that needs them instead of zero-overriding above.

**Why this matters — operand egress is deny-all by default.** The OpenShift ESO operator
applies static NetworkPolicies to the operand namespace: a base `deny-all` plus allows for
DNS and TCP **6443** only. A store provider on a blocked port fails with
`context deadline exceeded` in the controller pod and `InvalidProviderConfig` on the store.
The chart's **default spec therefore includes `allow-https-egress`** — core controller egress
to TCP **443**, covering the common provider endpoints (Vault routes, AWS/Azure/GCP APIs) —
and the hub-bootstrap store rides the operator's own :6443 allow. Providers on any *other*
port need an entry of their own:

```yaml
# The same block works at every AutoShift values level; set it at the widest scope that fits:
#   config:                       <- deployment-wide default (top level of the values file)
#   hubClusterSets.<set>.config:  <- per clusterset
#   managedClusterSets.<set>.config:
#   clusters.<name>.config:       <- per cluster (highest precedence)
config:
  eso:
    externalSecretsConfig:
      controllerConfig:
        # overriding networkPolicies REPLACES the chart default's list — restate the 443 rule
        networkPolicies:
          - name: allow-https-egress                       # kept from the chart default
            componentName: ExternalSecretsCoreController   # |Webhook|CertController|BitwardenSDKServer
            egress:
              - ports:
                  - protocol: TCP
                    port: 443
          - name: allow-vault-8200-egress                  # the addition that prompted the override
            componentName: ExternalSecretsCoreController
            egress:
              - ports:
                  - protocol: TCP
                    port: 8200
                # optionally scope the destination:
                # to:
                #   - ipBlock: { cidr: 10.0.0.0/16 }
        # trustedCABundle: { name: my-ca-bundle, key: ca-bundle.crt }  # outbound-TLS CA (CM in operand ns)
```

Verify what the operator applied: `oc get networkpolicy -n external-secrets-operator` — the
`eso-sys-*` policies are the operator's static set; your custom ones appear alongside them.

## Secret Stores (`config.eso.secretStores`)

`policy-eso-secret-stores` creates ESO `SecretStore` /
`ClusterSecretStore` objects on each managed cluster from the per-cluster
rendered-config ConfigMap (read via hub-template `lookup`, the same mechanism the
`cluster-config-maps` policy uses). Key-by-key tables for every store field:
[`config.eso.secretStores[]`](config-reference.md#configesosecretstores-list-item-wrapper)
in config-reference.md.

These policies are driven from the per-cluster ESO config:

| Policy | Creates |
|---|---|
| `policy-eso-secret-stores` | the `SecretStore` / `ClusterSecretStore` objects + the spoke-side auth `ExternalSecret`s (`authSecretConfig`, pulled from the hub via the bootstrap store) + (opt-in) per-store remote serving-CA delivery (`caSource`), from `config.eso.secretStores` |
| `policy-eso-hub-secrets` | (hubs only) the **hub-side** `ExternalSecret`s that materialize each `authSecretConfig` credential with an `external` origin into the owning cluster's namespace on the hub, so the spoke can pull it. One hub-resident copy serves every owned cluster across all deployments — see [Auth secrets](#auth-secrets-authsecretconfig) |
| `policy-eso-cert-auth-rbac` | the RBAC backing the kubernetes-provider `cert` auth method (`certAuthRBAC`) — see [Kubernetes cert auth RBAC](#kubernetes-cert-auth-rbac-certauthrbac) |
| `policy-eso-secret-reader` | the `secret-reader` ServiceAccount + RBAC for consuming provisioned Secrets — see [Reading provisioned Secrets](#reading-provisioned-secrets-secret-reader) |

`policy-eso-secret-stores`, `policy-eso-hub-secrets`, and `policy-eso-cert-auth-rbac` read `config.eso.secretStores`, below.

`config.eso.secretStores` is a **list of single-key items**. The key selects the
object kind; the rendered manifest differs by kind:

| Key | Renders | Scope | `metadata.namespace` |
|---|---|---|---|
| `clusterSecretStore` | `kind: ClusterSecretStore` | cluster-wide | omitted |
| `secretStore` | `kind: SecretStore` | namespaced | **required** |

Each item has `name` (and `namespace` for `secretStore`), a `spec` (the ESO
`SecretStoreSpec`, rendered verbatim), and an optional `authSecretConfig` (provisions
the auth Secret the store references — see [Auth secrets](#auth-secrets-authsecretconfig)).
An item that is missing these — no recognized kind key, no `name`, or a `secretStore`
without a `namespace` — is a per-store precondition error (recorded and skipped; the
other stores still provision).
The provider is independent of the kind — any provider can be used under either kind.
Set this where the config lives (`hubClusterSets.*.config` /
`managedClusterSets.*.config` / per-cluster `clusters/<name>.yaml` config) — never as a
label.

### ClusterSecretStore versus SecretStore — what changes in `spec`

These rules come from the ESO API (see the [ESO API reference](https://external-secrets.io/latest/api/spec/)); the policy does
not enforce them, so set them correctly in config:

- `caProvider.namespace` and `serviceAccountRef.namespace` / `secretRef.namespace` on
  auth refs are **only honored by `ClusterSecretStore`**. On a `SecretStore` they are
  ignored (refs always resolve in the SecretStore's own namespace) — omit them.
- `spec.conditions` (namespace restrictions) apply to `ClusterSecretStore` **only**.
- For a `ClusterSecretStore`, set an explicit `.namespace` on every auth ref unless
  you want referent (per-consuming-namespace) resolution.
- For a **kubernetes** provider, an **unset** `provider.kubernetes.server.caProvider.namespace`
  is auto-filled with the `<ManagedClusterName>` namespace — where the store's own `caSource`
  delivery lands the remote serving CA (see
  [Per-store server-CA delivery](#per-store-server-ca-delivery-casource)). Set it explicitly to override.

### Removing a store — pruning (`pruneRemovedStores` / per-store `prune`)

*Sweep mechanics (baked labels, label-driven `mustnothave`): [mechanics.md §8](mechanics.md#8-cleanup-baked-prune-labels-label-driven-sweeps-explicit-teardown).*

When a store entry is **removed from config**, everything it created is pruned by default: the
`ClusterSecretStore`/`SecretStore` itself, its spoke auth ExternalSecrets (**and their target
Secrets** — `creationPolicy: Owner` garbage-collects them), its hub-side credential
ExternalSecrets (`policy-eso-hub-secrets`), its delivered-CA ConfigMap, and its cert-auth RBAC
(`policy-eso-cert-auth-rbac`). Two knobs control this:

```yaml
config:
  eso:
    pruneRemovedStores: true      # deployment-wide default (chart default: true;
                                  # values-level: externalSecretsOperator.pruneRemovedStores)
    secretStores:
      - clusterSecretStore:
          name: vault-backend
          prune: false            # per-store override — this store's objects survive removal
          spec: ...
```

How it works: every emitted object is stamped with `autoshift.io/eso-prune: "true"|"false"`
(next to an ownership label — `autoshift.io/eso-store`, `…/eso-store-auth`, `…/eso-store-ca`,
`…/eso-hub-secret`, `…/eso-cert-auth-rbac`). The decision is **baked at emission time** because by
the time the sweep runs, the config entry is gone — the live object's label is the record of
intent. Each policy then diffs the labeled live objects against what the current render wants and
`mustnothave`s the leftovers whose label says `"true"`.

Consequences of the label-baking design:

- Flipping `pruneRemovedStores` **after** removing a store does nothing — its objects already
  carry the old decision. Relabel (`oc label ... autoshift.io/eso-prune=true --overwrite`) or
  delete manually.
- Stores that legitimately **share a target auth Secret** (identical signature) should agree on
  `prune`, or the shared ExternalSecret's label follows whichever store applied last (hub-side
  credentials AND the flag across declarers: any store wanting retention wins).
- If you take over a **delivered-CA ConfigMap** manually (drop `caSource`, keep `caProvider`),
  remove its `autoshift.io/*` labels first — otherwise the sweep treats it as a removed store's
  leftover.

Safety gates: sweeps are disabled whenever the policy reports **any** store error (a
declared-but-misconfigured store must never lose its live objects while you fix its config) and
when the rendered config could not be read at all (a transient miss must never prune a working
fleet). Unlabeled objects (created manually or by anything else) are never candidates.

### Auth secrets (`authSecretConfig`)

*Concept walkthrough: [the two-hop credential transport](mechanics.md#4-authsecretconfig-the-two-hop-credential-transport); key tables:
[`authSecretConfig`](config-reference.md#authsecretconfig) in config-reference.md.*

Most auth methods reference a Kubernetes Secret (the Vault token, AppRole SecretID,
client cert/key, a bearer token, cloud creds, ...). `authSecretConfig` — an optional
key sibling to `spec` on any store item — provisions those Secret(s) so you do not have to
manage them separately.

**How they are delivered: ESO is the transport (two hops), not a cross-cluster copy.** The
spoke's ESO materializes each auth Secret by pulling the value from the **hub** through the
**hub-bootstrap `ClusterSecretStore`** (see [hub bootstrap](#clustercluster-hub-bootstrap-configesohubbootstrap)).
For each store credential there are two ExternalSecrets:

1. **hub side** (`policy-eso-hub-secrets`, placed on hubs), only when the source has an
   `external` block. Pulls the value from your external secret manager into a Secret
   named `hubSecretName` in `sharedNamespace` on the hub (`eso-shared` by default). That
   namespace is the bootstrap store's `remoteNamespace`. One hub-resident copy serves every
   owned cluster that reads the same namespace. Children that use the default store can
   `get`, `list`, and `watch` every Secret in `eso-shared`, including Secrets other
   deployments placed there. Omit `external` and the Secret is assumed already present in
   that namespace (native). Place a native seed there only when every such child may read it.
2. **spoke side** (`policy-eso-secret-stores`) — an ExternalSecret against the hub-bootstrap
   store pulls `hubSecretName` from the hub into the local auth Secret your `spec` references.

The only hub→spoke *copy* left anywhere in the chart is the bootstrap client cert.

**`spec` is authoritative.** You write the auth refs in `spec` the normal ESO way; you do
**not** restate Secret names/keys/namespaces anywhere else. `authSecretConfig` names the
method (`fromRef`) and, per component (its `SecretKeySelector` sub-keys), a `sources` entry
saying which hub Secret backs it — and, if not already on the hub, where to fetch it from:

```yaml
authSecretConfig:
  fromRef: kubernetesCert    # the auth method (see table); its components are clientCert, clientKey
  refreshInterval: 1h        # optional; how often the spoke ExternalSecret re-pulls (default 1h)
  sources:
    clientCert:
      hubSecretName: eso-cert-src   # Secret in the hub policy ns (bootstrap remoteRef.key)
      key: tls.crt                  # property within it -> the ref's key
    clientKey:
      hubSecretName: eso-cert-src
      key: tls.key
spec:
  provider:
    kubernetes:
      auth:
        cert:
          clientCert: { name: eso-cert, key: tls.crt }   # authoritative — target read from here
          clientKey:  { name: eso-cert, key: tls.key }
```

For each sourced component the policy reads that component's ref out of `spec` (its
`name`/`key`/`namespace`) for the **target** Secret, and builds a spoke ExternalSecret data
entry `{secretKey: ref.key, remoteRef: {key: hubSecretName, property: source.key}}`. No
`spec` mutation, nothing to keep in sync.

**Materializing the hub Secret from an external SM (`external`).** Add an `external` block to
a source and `policy-eso-hub-secrets` provisions `hubSecretName` on the hub for you:

```yaml
sources:
  tokenSecretRef:
    hubSecretName: vault-token
    key: token
    external:
      storeRef: { name: hub-vault, kind: ClusterSecretStore }  # a store that EXISTS ON THE HUB
      remoteRef: { key: secret/data/eso/vault-token, property: token }
```

`external.storeRef` must name a store that already exists **on the hub** (e.g. a `vault`
`ClusterSecretStore` you defined via this deployment's own `secretStores`, or a pre-existing
one). `remoteRef` supports `key` (required), `property`, and `version` (all rendered as
strings, so a numeric-looking `version: 2` is safe).

`external` is detected by **presence**: an empty or half-filled `external:` block is a loud
per-credential error in the `eso-hub-secrets-status` ConfigMap, never a silent fallback to
native. Only omitting (or misspelling) the `external` key itself means native.

`policy-eso-hub-secrets` resolves everything at **runtime on the hub**: it lists
`ManagedCluster`s and reads each owned cluster's `<name>.rendered-config` ConfigMap from that
cluster's owning namespace. The hub's config-policy-controller service account must be allowed
those reads — if the policy sits Compliant but emits nothing (no ExternalSecrets, no status
ConfigMap), check for lookup RBAC denials in the policy status and grant the reads via
[`bootPrereqs.rbac`](#boot-prerequisites-hub-side-rbac-bootprereqs) rather than widening the
policy itself.

**`sources` is one map; the policy branches on it** (a single invariant keeps source→target
unambiguous):

- **One entry, no `key` → whole-Secret pull.** When the method's refs all live in **one**
  Secret, give a single keyless entry and the whole hub Secret is extracted (all keys) into
  that one shared target:
  ```yaml
  authSecretConfig:
    fromRef: kubernetesCert
    sources:
      clientCert: { hubSecretName: eso-cert-src }   # no key -> whole Secret (dataFrom.extract)
  # cert's clientCert + clientKey both name eso-cert -> one Secret gets tls.crt + tls.key
  ```
  This is **rejected** if the method's refs point at *different* Secrets — give one keyed
  entry per component instead.

- **Everything else → per-component, each entry WITH a `key`.** One entry per component;
  `source.key` -> the property pulled for that component's target key. Use it for distinct
  keys and/or different Secrets:
  ```yaml
  authSecretConfig:
    fromRef: kubernetesCert
    sources:
      clientCert: { hubSecretName: cert-a, key: tls.crt }   # -> Secret cert-a
      clientKey:  { hubSecretName: key-b,  key: tls.key }   # -> Secret key-b
  ```
  A keyless entry that is **not** the lone source is rejected.

**Grouping & where each Secret lands.** Components are grouped by the target Secret their
refs name — same Secret → **merge** (several keys in one ExternalSecret); different Secrets →
**separate** ExternalSecrets. Provide sources only for the components you want; optional ones
(e.g. appRole `roleRef` when `roleId` is inline) are left unsourced.

**Target conflicts are precondition errors** (recorded in the status ConfigMap; the offending
store is skipped, the others still provision):
- two components writing the **same key** of one target Secret (silent last-write-wins would
  be miserable to debug);
- two **stores** claiming the same target Secret with *different* sources or
  `refreshInterval` — the two ExternalSecrets would fight over one Secret. Identical claims
  are fine (the rendered ExternalSecrets are the same object), so stores that genuinely share
  one credential can each declare it.

**Where each ExternalSecret (and its Secret) is created:**
- `SecretStore` → the store's own namespace (ESO resolves auth refs there; the ref's
  `.namespace` is ignored).
- `ClusterSecretStore` → the ref's `.namespace`, which is therefore **required** (a CSS
  ref with no namespace means per-consuming-namespace/referent creds — provision those
  yourself).

Other notes:
- With a per-component `key`, `source.key` (the hub property) and the spec ref's `key` (the
  local target key) may differ. Whole-copy preserves source key names.
- Omit `authSecretConfig` for methods that need no static Secret (Vault `kubernetes` auth
  via `serviceAccountRef`, or the Kubernetes provider's `serviceAccount` auth — ESO mints
  the token).
- A native `hubSecretName` (no `external`) must already exist in `sharedNamespace` on the hub
  (`eso-shared` by default). Every child that reads that namespace can list it.
  With `external`, `policy-eso-hub-secrets` materializes it — that store must be reachable
  on the hub or its hub ExternalSecret sits NotReady (and the spoke pull waits).
- Native seeds are **verified, and a missing one is PENDING, not an error**:
  `policy-eso-hub-secrets` checks each natively-declared Secret exists in `sharedNamespace`
  (and carries the declared `key`) and reports gaps by name under a separate
  `pending` key in its status ConfigMap (`eso-hub-secrets-status`) — so a forgotten seed
  surfaces there, not as a NotReady spoke ExternalSecret an hour later. Pending is
  deliberately soft: it never skips other credentials, never blocks store creation, and never
  suspends the removed-credential sweep — only real config errors do that. This is what makes
  **chained stores** converge: when store B's auth Secret is produced by store A's flow, B's
  seed is simply pending on early evaluations and clears once A syncs — each evaluation more
  stores come up. A native name that this policy itself materializes (an `external`
  declaration elsewhere targets the same Secret) is exempt from the check entirely. The check
  reads existence and key names only; Secret values are never rendered anywhere.

#### Supported `fromRef` values

`fromRef` selects the auth **method**; `sources` keys are its **components**. An unknown
`fromRef` or component, a provider not in `spec.provider`, a sourced component whose ref
is not set in `spec`, or a source missing `hubSecretName` **records the store's problem and
skips just that store** (per-store skip, surfaced via the status ConfigMap + gate — see
[Precondition failures](#precondition-failures-where-to-look-status-configmap-gate)); every
other store still provisions.

| `fromRef` | `base` (under `spec.provider.<provider>`) | components |
|---|---|---|
| `vaultToken` | `vault` / `auth` | `tokenSecretRef` |
| `vaultAppRole` | `vault` / `auth.appRole` | `secretRef`, `roleRef` |
| `vaultLdap` | `vault` / `auth.ldap` | `secretRef` |
| `vaultUserPass` | `vault` / `auth.userPass` | `secretRef` |
| `vaultJwt` | `vault` / `auth.jwt` | `secretRef` |
| `vaultKubernetes` | `vault` / `auth.kubernetes` | `secretRef` |
| `vaultCert` | `vault` / `auth.cert` | `clientCert`, `secretRef` |
| `vaultIam` | `vault` / `auth.iam` | `accessKeyID`, `secretAccessKey`, `sessionToken` |
| `vaultGcp` | `vault` / `auth.gcp` | `secretAccessKey` |
| `kubernetesToken` | `kubernetes` / `auth.token` | `bearerToken` |
| `kubernetesCert` | `kubernetes` / `auth.cert` | `clientCert`, `clientKey` |

This table is the policy's `internal.authRefPaths` map in `values.yaml`, keyed by
`fromRef`. Each entry is `{ provider, base: "<dotted path under spec.provider.<provider>>",
components: { <name>: "<dotted path from the base block to the ref>" } }` (the policy
splits the dotted strings into segments at Helm render time). **`auth` is not assumed** —
it is part of `base`, so a provider that does not nest creds under `auth` (e.g. Azure Key
Vault's `authSecretRef`) just uses a different `base`; `base: ""` means refs sit directly
on the provider block. A component path may be multiple segments, so a ref nested under an
intermediate key is fine — e.g. `vaultIam`'s `accessKeyID` is `secretRef.accessKeyIDSecretRef`.
The component **name** is what `sources` keys on; it can differ from the spec key. To
support a new auth method/provider, add an entry — no template edits needed.

### Vault provider — common options

```yaml
config:
  eso:
    secretStores:
      - clusterSecretStore:
          name: vault-backend
          spec:
            # controller: ""                 # optional: which ESO instance owns this store
            # refreshInterval: 0              # optional: seconds; how often store auth is revalidated
            conditions:                       # ClusterSecretStore only — restrict consuming namespaces
              - namespaceSelector:
                  matchLabels:
                    eso: 'enabled'
                # namespaces: [team-a, team-b]
                # namespaceRegexes: ['^app-.*$']
            provider:
              vault:
                server: 'https://vault.example.com:8200'   # required
                path: 'secret'                             # KV mount; /data auto-appended for v2
                version: 'v2'                              # v1 | v2 (default v2)
                # namespace: 'platform'                    # Vault Enterprise namespace (data requests)
                caProvider:                                # pull CA from a ConfigMap/Secret
                  type: ConfigMap                          # ConfigMap | Secret
                  name: vault-ca
                  key: ca.crt
                  namespace: 'external-secrets-operator'   # ClusterSecretStore only
                # caBundle: <base64 PEM>                   # OR inline the CA instead of caProvider
                auth:                                      # pick exactly ONE method
                  kubernetes:                              # see "Vault auth methods" below for all options
                    mountPath: 'kubernetes'                # default 'kubernetes'
                    role: 'eso-reader'                     # required (Vault role)
                    serviceAccountRef:
                      name: 'external-secrets'
                      namespace: 'external-secrets-operator'
                      # audiences: ['vault']
```

A namespaced equivalent (`SecretStore`) drops cross-namespace fields. The
`tokenSecretRef` is written normally in `spec`; `authSecretConfig` provisions the Secret it
points at by pulling it from the hub (through the bootstrap store):

```yaml
      - secretStore:
          name: vault-backend
          namespace: 'team-a'                  # required for SecretStore
          authSecretConfig:
            fromRef: vaultToken                # mirror spec.provider.vault.auth.tokenSecretRef
            sources:
              tokenSecretRef:
                hubSecretName: vault-token     # Secret in the hub policy ns the bootstrap store serves
                key: token                     # property within it
                # external: {storeRef, remoteRef}  # add to materialize vault-token on the hub from an SM
          spec:
            provider:
              vault:
                server: 'https://vault.example.com:8200'
                path: 'secret'
                version: 'v2'
                auth:
                  tokenSecretRef:              # authoritative; Secret created in team-a from source
                    name: vault-token
                    key: token
```

### Vault auth methods

Set exactly one of these under `spec.provider.vault.auth`. Fields/defaults are from the
[ESO Vault provider](https://external-secrets.io/latest/provider/hashicorp-vault/). On a `ClusterSecretStore` you may add `.namespace` to any
`secretRef` / `serviceAccountRef` to pin it to a central namespace; on a `SecretStore`
those `.namespace` fields are ignored. `auth.namespace` (Vault Enterprise auth namespace)
may be set alongside any method.

**`kubernetes`** — Vault Kubernetes auth (most common in-cluster):
```yaml
auth:
  kubernetes:
    mountPath: 'kubernetes'                  # default 'kubernetes'
    role: 'eso-reader'                       # required — Vault role bound to the SA
    serviceAccountRef:                       # preferred: mint a short-lived SA token
      name: 'external-secrets'
      namespace: 'external-secrets-operator' # ClusterSecretStore only
      # audiences: ['vault']
    # secretRef:                             # OR a Secret holding a SA JWT (key defaults to 'token')
    #   name: sa-token
    #   key: token
    # (omit both to use the ESO controller's own SA token)
```

**`tokenSecretRef`** — static Vault token:
```yaml
auth:
  tokenSecretRef:
    name: vault-token
    key: token                               # required
    # namespace: external-secrets-operator   # ClusterSecretStore only
```

**`appRole`** — AppRole RoleID + SecretID:
```yaml
auth:
  appRole:
    path: 'approle'                          # default 'approle' (mount path)
    roleId: '<role-id>'                      # inline RoleID...
    # roleRef:                               # ...OR pull RoleID from a Secret
    #   name: approle-creds
    #   key: role-id
    secretRef:                               # SecretID (required)
      name: approle-creds
      key: secret-id
```

**`ldap`**:
```yaml
auth:
  ldap:
    path: 'ldap'                             # default 'ldap'
    username: 'svc-user'                     # required
    secretRef:
      name: ldap-creds
      key: password
```

**`userPass`**:
```yaml
auth:
  userPass:
    path: 'userpass'                         # default 'userpass'
    username: 'svc-user'                     # required
    secretRef:
      name: userpass-creds
      key: password
```

**`jwt` / OIDC**:
```yaml
auth:
  jwt:
    path: 'jwt'                              # default 'jwt'
    role: 'my-jwt-role'
    # ---- one token source ----
    secretRef:                               # static JWT in a Secret
      name: jwt-token
      key: jwt
    # kubernetesServiceAccountToken:         # OR mint a SA token via TokenRequest
    #   serviceAccountRef:
    #     name: my-app-sa
    #     audiences: ['vault']
```

**`cert`** — TLS certificate auth method:
```yaml
auth:
  cert:
    path: 'cert'                             # default 'cert'
    vaultRole: 'my-cert-role'                # optional
    clientCert:                              # client cert
      name: cert-auth
      key: tls.crt
    secretRef:                               # client private key
      name: cert-auth
      key: tls.key
```

**`iam`** — AWS IAM auth (Vault verifies a signed STS request):
```yaml
auth:
  iam:
    path: 'aws'                              # Vault mount of the AWS auth method
    vaultRole: 'my-vault-aws-role'           # required
    region: 'us-east-1'
    # role: 'arn:aws:iam::111122223333:role/assume-first'  # optional AWS role to assume first
    # externalID: '...'                      # optional STS ExternalId
    # vaultAwsIamServerID: 'vault.example.com'             # X-Vault-AWS-IAM-Server-ID header
    secretRef:                               # static creds...
      accessKeyIDSecretRef:     { name: aws-creds, key: access-key-id }
      secretAccessKeySecretRef: { name: aws-creds, key: secret-access-key }
      sessionTokenSecretRef:    { name: aws-creds, key: session-token }    # required if temporary
    # jwt:                                    # ...OR IRSA via a SA
    #   serviceAccountRef: { name: irsa-sa }
    # (omit secretRef and jwt to use the controller pod's IRSA / EKS Pod Identity)
```

**`gcp`** — GCP IAM auth:
```yaml
auth:
  gcp:
    path: 'gcp'                              # default 'gcp'
    role: 'my-vault-gcp-role'                # required
    # projectID: 'my-project'
    # ---- credential source: one of these, or omit for pod identity ----
    workloadIdentity:                        # GKE Workload Identity
      serviceAccountRef: { name: ksa }
      clusterLocation: us-central1
      clusterName: my-gke
      clusterProjectID: my-project
    # secretRef:                             # OR a GCP SA key
    #   secretAccessKeySecretRef: { name: gcp-sa-key, key: key.json }
    # serviceAccountRef: { name: impersonate-this-gsa }    # OR SA impersonation
```

### Kubernetes provider — read Secrets from a remote cluster

Use this when the source of truth is native `Secret`s in another cluster's API server
([ESO Kubernetes provider](https://external-secrets.io/latest/provider/kubernetes/)). ESO connects to the remote apiserver and reads
Secrets from `remoteNamespace`.

```yaml
config:
  eso:
    secretStores:
      - clusterSecretStore:
          name: remote-cluster
          spec:
            provider:
              kubernetes:
                server:
                  url: 'https://remote-apiserver.example.com:6443'  # default: in-cluster
                  caProvider:                                        # validate remote apiserver cert
                    type: ConfigMap
                    name: remote-ca
                    key: ca.crt
                    namespace: 'external-secrets-operator'
                  # caBundle: <base64 PEM>                           # OR inline the CA
                remoteNamespace: 'shared-secrets'                    # remote ns to read (default 'default')
                auth:
                  # ---- pick exactly ONE: serviceAccount | cert | token ----
                  serviceAccount:
                    name: eso-remote-reader
                    namespace: 'external-secrets-operator'
                    # audiences: ['https://remote-apiserver.example.com']
                  # cert:
                  #   clientCert: { name: remote-creds, key: tls.crt }
                  #   clientKey:  { name: remote-creds, key: tls.key }
                  # token:
                  #   bearerToken: { name: remote-creds, key: token }
                # authRef:                                           # OR a Secret bundling kubeconfig-style auth
                #   name: kubeconfig-secret
```

> **Out-of-band prerequisites (not created by this policy):** the `remote-ca`
> ConfigMap, the `eso-remote-reader` ServiceAccount and its token on this cluster,
> and RBAC on the *remote* cluster granting that identity `get`/`list` on Secrets in
> `remoteNamespace`. An `ExternalSecret` then reads remote Secrets where
> `remoteRef.key` = remote Secret name and `remoteRef.property` = a key within it.

### Kubernetes cert auth RBAC (`certAuthRBAC`)

*Key tables: [`certAuthRBAC`](config-reference.md#certauthrbac) in config-reference.md.*

When a store uses the **kubernetes** provider with **cert** auth
(`spec.provider.kubernetes.auth.cert`), the apiserver identifies the client by the
certificate's **CN** (a `User`). A **separate policy**,
`policy-eso-cert-auth-rbac`, reads the same
`config.eso.secretStores` list and generates the RBAC that grants that user secret
access — so the cert can read/write the secrets the store manages. (The
`...-stores` policy creates the store object; this one creates only the RBAC. Both are
gated on the `autoshift.io/external-secrets-operator` label.)

This is the **authorization** half. For the apiserver to *accept* the cert in the first
place, its signing CA must be in the apiserver's client-CA trust bundle — wired hub-only by
`policy-eso-boot-clientca-self`.

Add `certAuthRBAC` (sibling of `spec`) with the CN as `username`. For now the username
is a literal value (deriving it from the cert programmatically can come later). The
policy then creates a (Cluster)Role + binding granting `get`/`list`/`create`/`update`/`delete`
on `secrets`:

```yaml
- clusterSecretStore:
    name: remote-cert
    certAuthRBAC:
      username: 'eso-remote-cert-cn'        # the cert CN -> RBAC subject (kind: User)
      # namespaces: [team-a, team-b]        # optional: explicit target namespaces
      # verbs: [get, list, create, update, delete]   # optional: override the default verb set
    spec:
      provider:
        kubernetes:
          server: { url: 'https://remote-apiserver.example.com:6443' }
          remoteNamespace: 'shared-secrets'
          auth:
            cert:
              clientCert:
                name: eso-remote-cert
                key: tls.crt
                namespace: external-secrets-operator
              clientKey:
                name: eso-remote-cert
                key: tls.key
                namespace: external-secrets-operator
```

Scope of the generated RBAC, by store kind:

| Store kind | Target namespaces | Objects created |
|---|---|---|
| `SecretStore` | `certAuthRBAC.namespaces`, else `remoteNamespace`, else the store's namespace | `Role` + `RoleBinding` per namespace |
| `ClusterSecretStore` (no scoping) | — (cluster-wide) | `ClusterRole` + `ClusterRoleBinding` |
| `ClusterSecretStore` with `certAuthRBAC.namespaces` or explicit `spec.conditions[].namespaces` | those namespaces | `ClusterRole` + a `RoleBinding` per namespace |

Notes:
- `username` is **required** when a kubernetes store uses cert auth — the template
  **fails** otherwise (`spec.provider.kubernetes.auth.cert requires
  certAuthRBAC.username`).
- RBAC bindings cannot express label selectors, so a `ClusterSecretStore` whose
  `conditions` use only `namespaceSelector`/`namespaceRegexes` (no explicit
  `namespaces`) falls back to a cluster-wide `ClusterRoleBinding`.
- Role/binding names are `eso-cert-<kind>-<storeName>`.
- The cert Secret itself (`clientCert`/`clientKey`) can be provisioned by an
  `authSecretConfig` with `fromRef: kubernetesCert` and a `sources` entry per component
  (see [Auth secrets](#auth-secrets-authsecretconfig)) — same Secret merges, different
  Secrets are provisioned separately. Or supply it out of band.

### Full examples

Complete `config.eso.secretStores` blocks you can drop into a clusterset
(`hubClusterSets.*.config` / `managedClusterSets.*.config`) or per-cluster
(`clusters/<name>.yaml`) config. Examples 1–2 write the auth ref in `spec` normally and
use `authSecretConfig` (`fromRef` + `sources`) to provision the Secret it points at by
pulling it from the hub through the bootstrap store. Example 3 shows cert auth, where
`certAuthRBAC` drives the separate RBAC policy. Example 4 is the end-to-end two-hop: a root
store on the hub sourced from a single manual seed, feeding `external` spoke stores.

#### 1. Kubernetes provider + `authSecretConfig` (bearer-token auth)

Read native `Secret`s from a remote cluster's API server, authenticating with a bearer
token. The `token.bearerToken` ref is written in `spec`; `fromRef: kubernetesToken`
tells the policy to provision *that* Secret, pulling the value from a hub Secret through
the bootstrap store. Since this is a `ClusterSecretStore`, the ref carries `.namespace`
(where the ExternalSecret + Secret are created).

```yaml
config:
  eso:
    secretStores:
      - clusterSecretStore:
          name: remote-cluster
          authSecretConfig:
            fromRef: kubernetesToken               # mirror spec.provider.kubernetes.auth.token.bearerToken
            sources:                               # hub Secret the bootstrap store serves
              bearerToken:
                hubSecretName: remote-reader-token
                key: token
          spec:
            provider:
              kubernetes:
                server:
                  url: https://remote-apiserver.example.com:6443
                  caProvider:                      # validate the remote apiserver cert
                    type: ConfigMap
                    name: remote-ca
                    key: ca.crt
                    namespace: external-secrets-operator   # ClusterSecretStore only
                remoteNamespace: shared-secrets    # remote namespace to read from
                auth:
                  token:                           # authoritative; Secret provisioned from source above
                    bearerToken:
                      name: remote-reader-token
                      key: token
                      namespace: external-secrets-operator   # CSS: where the Secret is created
```

> The remote apiserver's bearer token (a long-lived SA token, or a kubeconfig token)
> must exist as the `remote-reader-token` Secret in `eso-shared` on the **hub** (the
> bootstrap store's `remoteNamespace`; place it there natively, or add an `external` block
> so `policy-eso-hub-secrets` materializes it). Children that use the default store can
> list every Secret in that namespace. The identity the token represents needs `get` and
> `list` on Secrets in `remoteNamespace` on the **remote** cluster. The `remote-ca`
> ConfigMap is an out-of-band prerequisite.
> `KubernetesAuth` accepts exactly one of `serviceAccount`/`cert`/`token`, so do not combine
> this with another method.

#### 2. Vault provider with OIDC (`jwt`) authentication

Vault's OIDC/JWT auth method verifies a JWT and returns a Vault token. Here a static JWT
lives in a hub Secret; the `jwt.secretRef` is written in `spec`, and `fromRef: vaultJwt`
provisions that Secret on the managed cluster by pulling it from the hub. The OIDC backend
is mounted at `oidc` (set `path` to your actual mount).

```yaml
config:
  eso:
    secretStores:
      - clusterSecretStore:
          name: vault-oidc
          authSecretConfig:
            fromRef: vaultJwt                      # mirror spec.provider.vault.auth.jwt.secretRef
            sources:                               # hub Secret the bootstrap store serves
              secretRef:
                hubSecretName: vault-oidc-jwt
                key: jwt
          spec:
            provider:
              vault:
                server: https://vault.example.com:8200    # required
                path: secret                       # KV mount; /data auto-appended for v2
                version: v2
                caProvider:                        # pull Vault's CA from a ConfigMap
                  type: ConfigMap
                  name: vault-ca
                  key: ca.crt
                  namespace: external-secrets-operator     # ClusterSecretStore only
                auth:
                  jwt:
                    path: oidc                     # mount path of the OIDC/JWT auth method (default 'jwt')
                    role: eso-reader               # Vault JWT/OIDC role bound to policies
                    secretRef:                     # authoritative; Secret provisioned from source above
                      name: vault-oidc-jwt
                      key: jwt
                      namespace: external-secrets-operator   # CSS: where the Secret is created
```

> The JWT must already exist as the `vault-oidc-jwt` Secret on the **hub** in
> `eso-shared` (the bootstrap store's `remoteNamespace`), and the Vault `oidc` role must
> accept that JWT's issuer/claims. Children that use the default store can `get`, `list`,
> and `watch` every Secret in that namespace, including this JWT.
> For a workload-minted token instead of a static JWT, drop `authSecretConfig` and set
> `jwt.kubernetesServiceAccountToken.serviceAccountRef` in `spec` directly (ESO mints
> the SA token via the TokenRequest API — no static Secret needed).

#### 3. Kubernetes provider + cert auth (generates RBAC)

Authenticate to the remote apiserver with a client certificate. Set
`certAuthRBAC.username` to the cert's CN. `policy-eso-cert-auth-rbac` then creates RBAC
on the cluster where this policy runs (the cluster that holds the store), not on
`remote-apiserver.example.com`. This example is a `ClusterSecretStore` whose `conditions`
name `team-a` and `team-b`, so the policy creates a `ClusterRole` and a `RoleBinding` in
each of those namespaces, bound to `User: eso-remote-cert-cn`. Those bindings grant that
user access only to Secrets in `team-a` and `team-b` on the local cluster. The default
verbs are `get`, `list`, `create`, `update`, and `delete`. `remoteNamespace`
does not change these bindings: for a `ClusterSecretStore` the namespaces come from
`certAuthRBAC.namespaces` or `spec.conditions[].namespaces`. With no namespaces the policy
creates a `ClusterRoleBinding` instead of the per-namespace `RoleBinding`s.

The certificate CN still needs a separate grant on `remote-apiserver.example.com` to read
Secrets in `shared-secrets`. This policy does not create that remote grant.

The cert/key Secret can be provisioned with `authSecretConfig` (`fromRef: kubernetesCert`,
a `sources` entry per component, see [Auth secrets](#auth-secrets-authsecretconfig)) or
supplied out of band. This example supplies it out of band.

```yaml
config:
  eso:
    secretStores:
      - clusterSecretStore:
          name: remote-cert
          certAuthRBAC:
            username: eso-remote-cert-cn           # cert CN -> RBAC subject (kind: User)
            # namespaces: [team-a, team-b]          # optional: override the derived target namespaces
            # verbs: [get, list, create, update, delete] # optional: override the default verb set
          spec:
            conditions:                            # restricts which namespaces may use the store;
              - namespaces:                        # explicit names also scope the generated RBAC
                  - team-a
                  - team-b
            provider:
              kubernetes:
                server:
                  url: https://remote-apiserver.example.com:6443
                  caProvider:
                    type: ConfigMap
                    name: remote-ca
                    key: ca.crt
                    namespace: external-secrets-operator
                remoteNamespace: shared-secrets
                auth:
                  cert:                            # client cert/key Secret, created out of band
                    clientCert:
                      name: eso-remote-cert
                      key: tls.crt
                      namespace: external-secrets-operator   # same namespace as clientKey
                    clientKey:
                      name: eso-remote-cert
                      key: tls.key
                      namespace: external-secrets-operator
```

> Create the `eso-remote-cert` Secret (`tls.crt` and `tls.key`) in the
> `external-secrets-operator` namespace on the cluster where the store runs. `clientCert`
> and `clientKey` both name that namespace. The `remote-ca` ConfigMap in the same namespace
> is also an out-of-band prerequisite. Drop the `conditions` block to make the generated RBAC
> cluster-wide (`ClusterRole` + `ClusterRoleBinding`); use a `secretStore` instead for a
> namespaced `Role` + `RoleBinding`. The local bindings still do not grant the CN access on
> `remote-apiserver.example.com`.

#### 4. End-to-end two-hop — root store on the hub + `external`-sourced spoke stores

The full pattern that lets **one manual secret** on the global hub bootstrap every spoke's
stores. A root `ClusterSecretStore` on the self-managed hub authenticates to Vault with a
manually-placed seed; `policy-eso-hub-secrets` then uses that root store to materialize each
spoke store's credential on the hub, and the mTLS bootstrap store fans them out to the spokes.
Nothing about the root store is special — it is an ordinary store entry whose auth source has
**no `external`** block (native), so its credential is the one thing you provide by hand.

**(a) The one manual seed.** A plain Secret in `eso-shared` on the hub (`sharedNamespace`,
the bootstrap store's `remoteNamespace`). This is the only credential you create by hand;
everything else derives from it. Children that use the default store can `get`, `list`, and
`watch` every Secret in `eso-shared`, including this seed and any Secret another deployment
placed there. Place it there only when every such child may read it. The identity it
represents needs read access in Vault to every path the root store will fetch below.

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: hub-vault-seed              # == the native hubSecretName referenced in (b)
  namespace: eso-shared             # sharedNamespace (the bootstrap store's remoteNamespace)
type: Opaque
stringData:
  token: FAKETOKEN  # or an AppRole secret-id, etc.
```

**(b) The root store — hub only.** Put this in the **self-managed hub's** config
(`clusters/local-cluster.yaml`, or a clusterset only the hub belongs to). Its auth source is
**native** (no `external`): the seed above is pulled into the store's auth Secret through the
hub's *own* bootstrap store — the hub is just another bootstrap consumer, so this needs no
special path.

```yaml
config:
  eso:
    secretStores:
      - clusterSecretStore:
          name: hub-vault                          # referenced by external.storeRef in (c)
          authSecretConfig:
            fromRef: vaultToken
            sources:
              tokenSecretRef:
                hubSecretName: hub-vault-seed       # native — NO external -> you place it (a)
                key: token
          spec:
            provider:
              vault:
                server: https://vault.example.com:8200
                path: secret
                version: v2
                auth:
                  tokenSecretRef:                   # store reads its token from here (hub ESO ns)
                    name: hub-vault-token
                    key: token
                    namespace: external-secrets-operator   # CSS auth ref needs a namespace
```

**(c) The spoke stores — `external`-sourced.** Put this in the spokes' clusterset/cluster
config. Each store's credential is declared with an `external` block pointing at the root
`hub-vault` store; `policy-eso-hub-secrets` (on the hub) fetches it from Vault into
`hubSecretName` in `eso-shared`, and each spoke pulls it via its bootstrap store.

```yaml
config:
  eso:
    secretStores:
      - clusterSecretStore:
          name: app-vault
          authSecretConfig:
            fromRef: vaultToken
            sources:
              tokenSecretRef:
                hubSecretName: app-vault-token      # materialized on the hub by hub-secrets
                key: token
                external:                           # pull it on the hub FROM the root store
                  storeRef: { name: hub-vault, kind: ClusterSecretStore }
                  remoteRef: { key: secret/data/apps/app-vault, property: token }
          spec:
            provider:
              vault:
                server: https://vault.example.com:8200
                path: secret
                version: v2
                auth:
                  tokenSecretRef:
                    name: app-vault-token
                    key: token
                    namespace: external-secrets-operator
```

What happens, in order (each step self-heals until its input exists):

1. You place `hub-vault-seed` in `eso-shared` (a).
2. On the hub, `policy-eso-secret-stores` pulls the seed through the hub's bootstrap store
   into `hub-vault-token` (hub ESO ns); the `hub-vault` `ClusterSecretStore` (b) goes Ready.
3. `policy-eso-hub-secrets` (hub) uses `hub-vault` to fetch each spoke credential from Vault
   into `app-vault-token` in `eso-shared`.
4. On each spoke, `policy-eso-secret-stores` pulls `app-vault-token` through *its* bootstrap
   store into the local `app-vault-token` Secret; the spoke's `app-vault` store goes Ready.

> `hub-vault` must land on the hub (its config lives in the hub's clusterset/cluster config,
> and the hub carries `autoshift.io/external-secrets-operator: 'true'`). The seed is the root
> of trust: scope its Vault policy tightly and rotate it. Same `server` is shown for brevity;
> the root and per-app stores can point at different Vaults or different token scopes.
>
> **Nothing special-cases `hub-vault`.** It is an ordinary store whose auth source has no
> `external`. That is the only thing that makes it a root. Because it is a cluster-scoped
> `ClusterSecretStore`, every deployment's configs on that hub can name it in `external.storeRef`,
> and the single hub-resident `policy-eso-hub-secrets` (which serves all owned clusters, emitting
> into `sharedNamespace`, `eso-shared` by default) will pull through it. One such store and one
> seed can bootstrap **every deployment on the hub**. A separate root store and seed per tenant
> separates their Vault identities, but it does not isolate their credentials: children can list
> every Secret in `sharedNamespace`, so each tenant also needs its own `sharedNamespace`. The
> policy treats that identically, and no code path differs. The tradeoff is the usual one: a shared
> root store means its Vault identity spans every tenant that pulls from it.

### Per-store server-CA delivery (`caSource`)

For a kubernetes-provider store, ESO must **trust the TLS cert the remote apiserver
presents** — via `provider.kubernetes.server.caBundle` (inline PEM) or `…server.caProvider`
(a ConfigMap/Secret ref). That CA is the one that signed the **remote** apiserver's serving
cert; it has nothing to do with the consuming cluster's own apiserver.

Rather than a separate policy and a hand-matched ConfigMap name, this is **a property of the
store**: add an optional `caSource` (sibling of `spec`) naming a hub ConfigMap that holds the
remote serving CA, and `policy-eso-secret-stores` delivers it into the store's
**own** `caProvider` ConfigMap — same `name`, same `key`, in the per-cluster
`<ManagedClusterName>` namespace ACM auto-creates — where ESO reads it. It does **not** touch
the local apiserver.

> This is the **server-trust** half. The client-signing-CA / `APIServer.spec.clientCA` half is
> a hub-role, single-writer concern handled **hub-only** by
> `policy-eso-boot-clientca-self` — the stores policy must never write
> `APIServer/cluster`.

```yaml
config:
  eso:
    secretStores:
      - clusterSecretStore:
          name: remote-cluster
          caSource:                       # ConfigMap on the HUB holding the remote serving CA bundle
            namespace: eso-trust
            name: eso-client-ca
            key: ca-bundle.crt
          spec:
            provider:
              kubernetes:
                server:
                  url: https://remote-apiserver.example.com:6443
                  caProvider:             # the delivered CA lands here; names always match
                    type: ConfigMap
                    name: remote-ca        # dest ConfigMap name in the <ManagedClusterName> ns
                    key: ca.crt            # dest key the bundle is written under
                    # namespace omitted -> defaults to <ManagedClusterName>
                remoteNamespace: shared-secrets
                auth:
                  serviceAccount: { name: eso-remote-reader, namespace: external-secrets-operator }
```

- **Opt-in & intrinsic gate:** delivery happens only for a store that is a kubernetes provider
  **and** carries a `caSource`. No `caSource` → the store is created but you supply the CA
  yourself (inline `caBundle`, or a pre-existing `caProvider` ConfigMap). A partial `caSource`
  (some of namespace/name/key), a `caSource` on a store with no `caProvider`, or a
  non-`ConfigMap` `caProvider` is a **per-store precondition error**: that store is recorded in
  the status ConfigMap and skipped while the others still provision (see
  [Precondition failures](#precondition-failures-where-to-look-status-configmap-gate)).
- **No name mismatch:** the destination is the store's own `caProvider` (`name`/`key`/namespace),
  so there is nothing to keep in sync. ESO's controller already has cluster-wide ConfigMap read,
  so no extra RBAC is needed.
- **Multi-hop topologies:** the source ConfigMap is read by a hub template on the
  **immediate propagator** — the hub whose ACM places this policy on the store's cluster. In
  a global-hub → spoke-hub → leaf tree, a leaf's `caSource` CM must therefore exist on the
  **spoke-hub**, not (only) the global hub.
- **No apiserver change:** it only writes a ConfigMap into the `<ManagedClusterName>` namespace —
  no kube-apiserver rollout. In `dryRun` the parent stores policy is `inform`.
- This is the **server-trust** half; `certAuthRBAC` is the **authorization** half (CN →
  username). The client cert and the remote apiserver's `spec.clientCA` trust are provisioned
  separately (out of band, or via the hub-bootstrap flow).

## Create Secrets (`config.eso.secrets`)

*Key tables: [`config.eso.secrets[]`](config-reference.md#configesosecrets) in config-reference.md.*

> [!IMPORTANT]
> This is an **escape hatch**, not the normal way to consume a secret. A component that needs a
> secret declares it under its **own** config key and renders its own ExternalSecret, the way
> `quay.configSecretRef`, `aws.credentialRef` and `clusterInstall.pullSecretRef` already work.
> That keeps ownership, dependency order and lifecycle with the component that cares, and follows
> the rule in [config and labels](../../../docs/config-and-labels.md) that a policy owning
> configuration reads one top-level key named after its component. Declaring another component's
> secrets here inverts that, and excluding this policy would silently delete them.
>
> Use `config.eso.secrets` for secrets that belong to **no** component, and for the
> hub-to-spoke hop (`storeRef: eso-vault` on the global hub, `storeRef: hub-bootstrap` on
> site and spoke). To publish a Secret that
> already exists on a cluster, use
> [`config.eso.pushSecrets`](#create-a-source-secret-and-push-it-configesopushsecrets).

`secretStores` above provisions stores and the credentials those stores authenticate with. This is
data pulled **through** them. `policy-eso-cluster-secrets` renders each entry into an ExternalSecret
on whichever cluster the config lands on. List the name on **every** cluster type that should hold
a copy. A site hub does not fan Vault keys down on its own.

| Cluster | `storeRef.name` | Namespace (omit = `eso-shared`) | Result |
|---|---|---|---|
| Global hub | a Vault store (`eso-vault`) | Omit so children can `list` it | Secret in `eso-shared` from Vault |
| Site hub | `hub-bootstrap` | Omit so *its* spokes can `list` it | Secret in `eso-shared` from the parent |
| Spoke | `hub-bootstrap` | App namespace, or omit for `eso-shared` | Secret on this cluster from the parent |

Do not point a spoke or site hub at Vault. Do not put install credentials in `eso-shared`.

```mermaid
flowchart LR
  Vault[(Vault)]
  subgraph globalHub[global hub]
    direction TB
    gES["ExternalSecret<br/>config.eso.secrets"]
    gSec["Secret in eso-shared"]
    gES --> gSec
  end
  subgraph siteHub[site hub]
    direction TB
    sES["ExternalSecret<br/>config.eso.secrets"]
    sSec["Secret in eso-shared"]
    sES --> sSec
  end
  subgraph spoke[spoke]
    direction TB
    pES["ExternalSecret<br/>config.eso.secrets"]
    pSec["Secret in the app namespace"]
    pES --> pSec
  end
  Vault -->|"storeRef: eso-vault"| gES
  gSec -->|"storeRef: hub-bootstrap"| sES
  sSec -->|"storeRef: hub-bootstrap"| pES
```

Each hop is an `ExternalSecret` on **that** cluster, from that cluster's `config.eso.secrets`
list. The parent Secret in `eso-shared` is what `hub-bootstrap` reads.

```yaml
# Global hub: pull from Vault into eso-shared (namespace omitted).
config:
  eso:
    secrets:
      - name: demo-app-creds
        storeRef:
          name: eso-vault
          kind: ClusterSecretStore
        refreshInterval: 1h
        dataFrom:
          - extract:
              key: demo-app-creds         # key in the Vault store
```

```yaml
# Site hub: re-create the parent's eso-shared copy.
# Omit data/dataFrom to extract the whole Secret named `name`.
config:
  eso:
    secrets:
      - name: demo-app-creds
        storeRef:
          name: hub-bootstrap
          kind: ClusterSecretStore
```

```yaml
# Spoke: land the Secret where the workload reads it.
config:
  eso:
    hubBootstrap:
      consumerNamespaces:
        - app-secrets                 # list of strings, not maps
    secrets:
      - name: demo-app-creds
        namespace: app-secrets        # where the Secret lands on THIS cluster
        storeRef:
          name: hub-bootstrap
          kind: ClusterSecretStore
```

`data`, `dataFrom` and `target` pass through to ESO verbatim, so anything the installed ESO accepts
works. `target` defaults to the entry's own name with `creationPolicy: Owner`. If both `data` and
`dataFrom` are omitted, a whole-secret extract of `name` is used.

Validation reports rather than fails. A missing `name`, `namespace`, or `storeRef.name`, both
`data` and `dataFrom` set together, or a duplicate namespace and name is collected into the
`eso-cluster-secrets-status` ConfigMap (`data.problems`) and that entry is skipped, so one
malformed entry never stops the others being created. Omitting both `data` and `dataFrom` is
not an error: the policy extracts the whole Secret named by `name`. The
`eso-cluster-secrets-gate` inform policy turns that report into a NonCompliant signal.

Removing an entry deletes its ExternalSecret when the baked `autoshift.io/eso-prune` label says so,
the same mechanism `secretStores` uses.

### Reading through the bootstrap store

The default `hub-bootstrap` store reads `sharedNamespace` (`eso-shared` unless you set another
value). A `config.eso.secrets` entry with `storeRef.name: hub-bootstrap` pulls a Secret of that
name from `eso-shared`. Children have `get`, `list`, and `watch` on that namespace, so a declared
name does not restrict the read. `dataFrom.find` works there because `list` is granted.

The per-cluster Role in the policy namespace is a different grant: `get` on the names collected
from that cluster's `config.eso.secrets` remote keys and `authSecretConfig` hub Secret names, with
no `list`. `hub-bootstrap` does not read the policy namespace, so that Role does not authorize a
`hub-bootstrap` pull. `dataFrom.find` needs `list` and fails against that Role. Name each key
(`data` or `dataFrom.extract`) only on a store whose `remoteNamespace` is the policy namespace.

To read a parent namespace other than `eso-shared`, add an `additionalReadStores` entry and point
`storeRef` at that store's `name`. The grant is `get`, `list`, and `watch` on the whole
`remoteNamespace`, not a name-scoped list of Secrets. Do not set that `remoteNamespace` to the
policy namespace: the client certificates and their keys live there, and this grant would let the
child list them. See [What a child may read](#what-a-child-may-read-sharednamespace).

Removing an `additionalReadStores` entry deletes its store on the child, and the parent drops the
child's access to that namespace. If any entry is invalid (no `name` or `remoteNamespace`, or a
name already used by `hub-bootstrap`, its write-back store or another entry), the child creates
none of the additional stores and the parent grants none of their namespaces.

## Create a source Secret and push it (`config.eso.pushSecrets`)

*Key tables: [`config.eso.pushSecrets[]`](config-reference.md#configesopushsecrets) in
config-reference.md. Mechanism: [push-back](mechanics.md#10-push-back-spoke-to-parent-to-vault)
in mechanics.md. Diagnosis: [troubleshooting R11](troubleshooting.md#r11-a-pushsecret-is-not-syncing).*

`config.eso.secrets` **pulls** a value onto a cluster. `config.eso.pushSecrets`
**publishes** a Secret that already exists on that cluster. The two lists are independent. A
ServiceAccount token, a generated key, or any other Secret you want outside the cluster goes
through `pushSecrets`.

### What `hub-bootstrap-writeback` is

`hub-bootstrap` and `hub-bootstrap-writeback` are two `ClusterSecretStore` objects on the
**child**. Both talk to the parent apiserver over the same mTLS client cert. They are not
two identities.

| Store | Direction | Parent namespace | What a child may do |
|---|---|---|---|
| `hub-bootstrap` | read | `eso-shared` | `get` / `list` / `watch` |
| `hub-bootstrap-writeback` | write | `eso-writeback` | `create`, plus `get` / `update` / `patch` on names from that child's `pushSecrets`. No `list`. |

`policy-eso-boot-store` creates the write-back store when **this cluster** has
`config.eso.pushSecrets` **and** `config.eso.hubBootstrap.writebackNamespace` is set (default
`eso-writeback`). The name is `<storePrefix>-writeback`, so a store named `hub-bootstrap`
gets `hub-bootstrap-writeback`. No `pushSecrets` on this cluster (or empty
`writebackNamespace`) `mustnothave`s the leftover — otherwise ESO marks the store NotReady
(`client is not allowed to get secrets`) because the parent write Role is also gated on that
cluster's `pushSecrets`. Empty `writebackNamespace` also disables the namespace and write RBAC.

```mermaid
flowchart LR
  subgraph child[child cluster]
    HB["ClusterSecretStore<br/>hub-bootstrap"]
    HBW["ClusterSecretStore<br/>hub-bootstrap-writeback"]
  end
  subgraph parent[parent hub]
    Shared["namespace eso-shared<br/>siblings can list"]
    WB["namespace eso-writeback<br/>no list"]
  end
  HB -->|"read"| Shared
  HBW -->|"write"| WB
```

A `PushSecret` with `storeRef: hub-bootstrap` writes `eso-shared` (or is Forbidden). Do not
point a child at Vault; only the global hub has Vault auth. Full RBAC and conditions:
[What a child may write](#what-a-child-may-write-writebacknamespace).

### Create the source Secret

`policy-eso-cluster-push-secrets` never creates the payload. It only emits a `PushSecret` that
selects a Secret by name. Create that Secret first, in the same namespace you will put on the
entry:

- Another AutoShift policy (the usual case for a ServiceAccount token).
- An operator or controller on the cluster.
- A manual `oc create secret` while you prove the hop.

The `PushSecret` `selector.secret.name` is the entry's `name`. If your policy creates
`app-ns/app-sa-token`, the entry must use `name: app-sa-token` and `namespace: app-ns`. A
mismatched name stays `Errored` with `could not get source secret`.

The push-secrets policy creates the **namespace** when it is missing. It still never
creates the Secret. Omit `namespace` and the `PushSecret` lands in `eso-writeback` (or
`config.eso.hubBootstrap.writebackNamespace`). Put the source Secret there too, or set
`namespace` to wherever the Secret already lives.

### Declare the PushSecret (same shape on every cluster)

Every hop uses the same fields. Change `storeRef` and, on the producing cluster, `namespace` /
`remoteKey`.

| Cluster | `storeRef.name` | Source Secret | `remoteKey` |
|---|---|---|---|
| Spoke | `hub-bootstrap-writeback` | The Secret you created | Unique name that lands on the **parent** |
| Site hub | `hub-bootstrap-writeback` | The Secret that arrived in `eso-writeback` | Omit (defaults to `name`) |
| Global hub | a Vault store (`eso-vault`) | The Secret that arrived in `eso-writeback` | Omit; this is the Vault path under the store's `path` |

Do not point a spoke or site hub at Vault. Those clusters have no Vault auth. Do not point a
push at `hub-bootstrap`: that store **reads** `eso-shared`, and children can `list` it.

List every name **explicitly** on each cluster that must re-publish. A site hub does not
fan spoke names up on its own. If the site hub must send `spoke-app-sa-token` to the
global hub, the site hub lists that name. If the global hub must write it to Vault, the
global hub lists it again.

```mermaid
flowchart LR
  subgraph spoke[spoke]
    direction TB
    src["source Secret<br/>already exists"]
    pPS["PushSecret<br/>config.eso.pushSecrets"]
    src --> pPS
  end
  subgraph siteHub[site hub]
    direction TB
    sSec["Secret in eso-writeback"]
    sPS["PushSecret<br/>config.eso.pushSecrets"]
    sSec --> sPS
  end
  subgraph globalHub[global hub]
    direction TB
    gSec["Secret in eso-writeback"]
    gPS["PushSecret<br/>config.eso.pushSecrets"]
    gSec --> gPS
  end
  Vault[(Vault)]
  pPS -->|"storeRef: hub-bootstrap-writeback"| sSec
  sPS -->|"storeRef: hub-bootstrap-writeback"| gSec
  gPS -->|"storeRef: eso-vault"| Vault
```

Each hop is a `PushSecret` on **that** cluster, from that cluster's `config.eso.pushSecrets`
list. The source Secret must already exist before the first hop.

```yaml
# Spoke: publish a Secret this cluster created.
config:
  eso:
    pushSecrets:
      - name: app-sa-token
        namespace: app-ns
        storeRef:
          name: hub-bootstrap-writeback
          kind: ClusterSecretStore
        remoteKey: spoke-app-sa-token   # unique across siblings
        refreshInterval: 1h
        data:                          # required alongside stripServiceAccountTokenType below
          - match:
              secretKey: token
              remoteRef:
                remoteKey: spoke-app-sa-token
                property: token
        stripServiceAccountTokenType: true   # source is a ServiceAccount token; see note below
```

```yaml
# Site hub: re-publish what landed in eso-writeback.
config:
  eso:
    pushSecrets:
      - name: spoke-app-sa-token
        storeRef:
          name: hub-bootstrap-writeback
          kind: ClusterSecretStore
```

```yaml
# Global hub: write Vault. Namespace omitted -> eso-writeback.
config:
  eso:
    pushSecrets:
      - name: spoke-app-sa-token
        storeRef:
          name: eso-vault
          kind: ClusterSecretStore
```

A Vault `ClusterSecretStore` with `spec.conditions` must include `eso-writeback` (or your
`writebackNamespace`). With no conditions, every namespace may use the store.

### Destination name (`remoteKey`) and `data`

`remoteKey` is the destination name in the **remote** store (parent `eso-writeback`, or the
Vault path). It defaults to `name`. The parent collects it for write RBAC, and when `data` is
omitted the policy emits:

```yaml
data:
  - match:
      remoteRef:
        remoteKey: spoke-app-sa-token
```

That pushes every key of the source Secret under that remote name. If you omit `data` and also
omit `remoteKey`, the destination name is the source `name`. Set `remoteKey` on the producing
cluster whenever siblings might otherwise collide (`app-sa-token` on two spokes).

If you set `data` yourself, it is passed through as PushSecret `spec.data` (ESO `match` /
`remoteRef` shape). You own `remoteKey` inside those entries; the top-level `remoteKey` is
still collected for RBAC.

### Pushing a ServiceAccount token (`stripServiceAccountTokenType`)

*Key table: [`config.eso.pushSecrets[]`](config-reference.md#configesopushsecrets).*

A whole-secret push (no `data`, or `data` without `secretKey`/`property`) copies the source
Secret's `type` verbatim. A source of `type: kubernetes.io/service-account-token` therefore
produces a same-typed destination — and Kubernetes' own controller-manager garbage-collects
any `kubernetes.io/service-account-token` Secret whose referenced `ServiceAccount` does not
exist (by UID) in *that Secret's own namespace*, which it never will in `eso-writeback` or any
other cross-cluster write-back target. The Secret disappears seconds after ESO creates it,
repeatedly, with no error surfaced anywhere in this chart's own signals. Full symptom and
confirmation steps: [troubleshooting R11 cause 10](troubleshooting.md#r11-a-pushsecret-is-not-syncing).

Set `stripServiceAccountTokenType: true` on the entry to fix it. The policy stages an
intermediate plain `Opaque` Secret (`<name>-opaque`) in the same namespace, containing only
the key(s) named by `data[].match.secretKey`, and points the `PushSecret` at that staged copy
instead of the original. This requires at least one `data[].match.secretKey` entry — there is
no way to discover key names for a whole-secret staging copy from hub-side config alone — and
is only meant for the ServiceAccount-token case. Leave it unset for TLS, `dockerconfigjson`,
or other sources, where preserving the source `type` is correct and desired.

### What ACM remediates and what ESO refreshes

Red Hat Advanced Cluster Management keeps the `PushSecret` object present. It does not copy
bytes. External Secrets Operator re-reads the source Secret on `refreshInterval` (chart
default `1h`) and replaces the remote copy (`updatePolicy: Replace`). A rotated ServiceAccount token moves on the
next refresh of **each** hop. Three hops at `1h` can take about three hours end to end.
Override `refreshInterval` per entry when that is too slow.

`deletionPolicy` is `None`. Removing a `pushSecrets` entry deletes the `PushSecret` when
`autoshift.io/eso-prune` is true. It does **not** delete the Secret on the parent or the
Vault path. When `stripServiceAccountTokenType` is true, the `<name>-opaque` staging Secret
also remains in the source namespace after the entry is removed. Delete that staging Secret,
the parent Secret, and the Vault path by hand, or with a follow-up process. The staging
Secret carries `autoshift.io/eso-cluster-push-secret-staging: "true"`.

A missing `name` or `storeRef.name` is reported in `eso-cluster-push-secrets-status` and that
entry is skipped. The `eso-cluster-push-secrets-gate` inform policy turns the report into
NonCompliant.

### Parent write RBAC and the second store

`hub-bootstrap-writeback` is defined in
[What `hub-bootstrap-writeback` is](#what-hub-bootstrap-writeback-is) above, and the parent
Role details are in [What a child may write](#what-a-child-may-write-writebacknamespace).
The parent Role grants `create` on Secrets with no `resourceNames`, so a name declared in
git does not limit which Secret the child can create. Declared names constrain only `get`,
`update`, and `patch`. Use unique `remoteKey` values so siblings do not write the same
destination and so each child's update grant stays on its own names.

## Cluster→cluster hub bootstrap (`config.eso.hubBootstrap`)

*Concept walkthrough: [the bootstrap store](mechanics.md#2-the-bootstrap-store-clustercluster-secret-transport); key tables:
[`config.eso.hubBootstrap`](config-reference.md#configesohubbootstrap) in config-reference.md.*

A self-contained way to make hub Secrets reachable from a spoke **through ESO**, before the
spoke has any real `secretStores` configured. It stands the **hub up as a
`kubernetes`-provider `ClusterSecretStore` on the spoke**, so the spoke's ESO can read native
Secrets straight off the hub apiserver. The only cross-cluster Secret copy is the client
cert/key the store authenticates with.

**This policy provisions the store only.** Its job is the bootstrap `ClusterSecretStore` plus
the auth cert/Secret that store needs — it does **not** create application `ExternalSecret`s.
Any policy/component that wants Secrets from the hub is a **consumer**: it creates its own
`ExternalSecret` referencing this store (`kind: ClusterSecretStore`, the store name below). That
keeps each consumer's Secrets owned by the consumer, not funnelled through the bootstrap config.

This is **separate** from `config.eso.secretStores` above: that feature configures arbitrary
user-defined stores; this one is an opinionated, fixed-shape bootstrap store.

**Tenancy:** an AutoShift deployment is a tenancy boundary for the name-scoped `get` Role in its
policy namespace. The client certificates themselves are minted in `cert-manager`, never in a
deployment namespace, so a cluster keeps its certificate when it moves between deployments. With the default `sharedNamespace`, the same identity can `get`,
`list`, and `watch` Secrets in `eso-shared`, including Secrets other deployments placed there.
`eso-shared` is not isolated per deployment. `eso-writeback` is: children do not get `list`
there, and `get`, `update`, and `patch` are limited to that child's declared names.

Three policies cooperate — two run on the hub, one copies to the spokes:

- `policy-eso-boot-clientca-self` runs **on the hub**. cert-manager mints
  **one generic self-signed CA** (its own key, hub-internal), and that CA is wired into the hub
  apiserver `spec.clientCA`. That wiring is **additive** — OpenShift merges a custom `clientCA`
  with the operator-managed client signers (`csr-signer`, admin, kubelet, …), so existing client
  auth keeps working; we just add one more trusted issuer. The CA is long-lived and fully ours
  (no chasing a Red-Hat-managed signer, no OCP-version coupling). It then enumerates every
  **`ManagedCluster`** on the hub and keeps the ones this deployment owns — those whose
  `autoshift.io/owning-namespace` label (set by the `cluster-labels` policy) equals this policy
  namespace (a cluster-scoped lookup, so it works no matter how many AutoShift deployments share the
  hub; a cluster missing the label is skipped). Into the policy namespace it mints, **per eligible
  cluster**, an **auto-rotating** client `Certificate` with CN
  `<certCNPrefix>.<managedClusterName>.<baseDomain>` — the segment is the hub's **OCM name** for
  the cluster (the hub owns the signer, so its own name for each cluster is the identity; unique
  per hub, so two clusters that happen to share a DNS name stay distinct), truncated so the whole
  CN fits 63 chars with the full name carried as a SAN, plus a per-cluster Role in the policy
  namespace (`get` on that cluster's declared Secret names) and `get`, `list`, and `watch` on
  `sharedNamespace` (`eso-shared` by default). Depends on cert-manager being
  installed on the hub (`autoshift.io/cert-manager: 'true'`).
  - **Hub versus runtime split:** hub templates do **only** rendered-config derivation — they load this
    cluster's `<cluster>.rendered-config` and read the `config.eso.hubBootstrap` cert settings
    (`mode`/`certCNPrefix`/`baseDomain`/`certDuration`/`certRenewBefore`), bridging them to runtime
    (chart `values.yaml` supplies the defaults). The **ManagedCluster enumeration and every action**
    (CA, issuers, `clientCA` wiring, per-cluster certs/RBAC) are **runtime** templates.
  - **Least privilege & intermediate-hub safe:** because the ManagedCluster lookup and actions are runtime,
    they run as the *target* cluster's local config-policy-controller (cluster-admin) and resolve
    against the cluster the policy actually landed on — so the propagator needs no privileged service
    account, and it works for a self-managed hub (acts on `local-cluster`) **and** an intermediate
    hub managed by a self-managed hub (acts on the intermediate hub itself). A hub-side lookup would
    wrongly resolve against the top-level propagating hub.
- `policy-eso-boot-serving-ca` runs **on the hub** (client→server
  trust). The store must trust the TLS cert the hub apiserver presents. This policy is **100%
  runtime** — it lands on the hub and the local config-policy-controller (cluster-admin) reads
  `APIServer/cluster spec.servingCerts.namedCertificates` and the `apiserverurl.openshift.io`
  ClusterClaim (`spec.value`) *on the cluster itself*; if a named cert serves the external apiserver host
  it takes that cert's chain (its `openshift-config` Secret, key `tls.crt`), else it falls back to
  the operator-managed serving CA (`openshift-config-managed/kube-apiserver-server-ca`). It writes
  the result into a **ConfigMap in the policy namespace** (`<storePrefix>-hub-ca`).
  - **Why separate + runtime:** the apiserver cert lives in `openshift-config` / the `APIServer`
    object, which the policy propagator may **not** read — so this cannot be a hub template. Running
    it on the hub itself and stashing into the policy namespace means the copy policy below only ever
    reads the policy namespace (which hub templates *are* allowed to read), so the flow composes
    across multiple deployments and the hub → managed-hub → spoke topology (each hub captures its own
    serving CA locally).
- `policy-eso-boot-store` is the **copy policy** — placed on hubs and
  spokes. Both inputs already sit in the policy namespace (the client cert from the trust policy, the
  serving CA from the serving-ca policy), so its hub templates copy **only policy-namespace
  resources** into the ESO namespace — never `openshift-config` or the `APIServer` object. It then
  builds the `ClusterSecretStore` (cert auth) against `hubServer` with `remoteNamespace` set to
  `sharedNamespace` (`eso-shared` by default). It stops there. It creates no `ExternalSecret`s;
  consumers create their own against the store.
  cert-manager rotates the client cert and the serving-ca policy refreshes the serving CA; this
  policy re-copies both each evaluation.

```yaml
config:
  eso:
    hubBootstrap:
      # ---- connection (all modes, flat) ----
      hubServer: https://api.hub:6443        # hub apiserver URL (default: values externalSecretsOperator.hubServer)
      # deriveHubUrl: true                   # OR look it up from the propagating hub's Infrastructure/cluster apiServerURL.
      #                                      # Multi-hop (global hub -> spoke-hub -> leaf): PREFER this over a static
      #                                      # hubServer — it resolves each cluster's IMMEDIATE hub (the one that
      #                                      # minted its cert), while one shared hubServer value would wrongly point
      #                                      # every level at the same apiserver.
      storeName: hub-bootstrap               # ClusterSecretStore name (default: chart hubBootstrap.storePrefix)
      mode: selfSigned                       # selfSigned | externalCA | externalCAReuseServingCert
      # ---- clientIdentity (selfSigned + externalCA; ignored in reuse) ----
      # The cert-spec tunables (certDuration / certRenewBefore / certUsages / privateKey*) are EMITTED ON
      # THE Certificate ONLY WHEN SET. Left unset they fall back to MODE-BASED defaults: selfSigned (our own
      # CA honors them verbatim) -> sensible values INCLUDING the client-auth usage; externalCA / reuse ->
      # LEFT UNSET so the external issuer governs validity + keyUsage and is never fought into a perpetual
      # re-issue loop (see the "external issuers" note below). useDefaultCertValues overrides that mode
      # gate in either direction.
      clientIdentity:
        certCNPrefix: eso-client   # client cert CN = <prefix>.<managedClusterName>.<baseDomain> (default from values)
        # baseDomain: eso.hub.example.com    # CN FQDN tail (selfSigned default: autoshift.io; REQUIRED in externalCA)
        # useDefaultCertValues: true         # '' (default) = mode-based defaults as above; true/false = force the
        #                                    # default set (720h/480h/client-auth usages/RSA-2048) on/off in ANY mode.
        #                                    # false under selfSigned without certUsages -> certs lack client auth.
        # certDuration: 720h                 # unset -> selfSigned: 720h; external: omitted (issuer decides)
        # certRenewBefore: 480h              # unset -> selfSigned: 480h; external: omitted (issuer decides)
        # certUsages: [client auth, digital signature, key encipherment]  # unset -> selfSigned: this set; external: omitted
        # privateKeyAlgorithm: RSA           # unset -> selfSigned: RSA; external: omitted (issuer decides)
        # privateKeySize: 2048               # unset -> selfSigned: 2048; external: omitted (issuer decides)
      # ---- externalCertAuthority (externalCA + reuse; omit entirely in selfSigned) ----
      externalCertAuthority:
        caTrustBundle:                       # the external CA bundle the hub apiserver clientCA trusts (REQUIRED in external modes)
          namespace: openshift-config
          name: external-shared-ca
          key: ca-bundle.crt
        certIssuer:                          # cert-manager issuer the spoke mints its client cert with (externalCA only)
          name: shared-ca-issuer
          kind: Issuer                       #   Issuer in external-secrets-operator (see the warning on ClusterIssuer)
          group: cert-manager.io
        autoshiftProvisioned: true           # true => readiness gate requires the autoshift cert-manager policy Compliant
                                             #   (per-cluster) + introspects the issuer/serving cert. false => cert-manager is
                                             #   out-of-band: only verify it is INSTALLED, trust the rest. Default from values.
      # The hub apiserver serving CA is resolved on the hub by the serving-ca policy (named cert ->
      # operator-managed CA) and stashed in the policy namespace — no per-cluster serving-CA config.
      # ---- diagnostics (per-cluster; each defaults to the chart value of the same name) ----
      diagnostics:
        # readinessOnly: true                # the 5 cert boot policies render an EMPTY object stream on this cluster
        #                                    #   (no-op, Compliant) — only the readiness gates run. Default: values
        #                                    #   externalSecretsOperator.hubBootstrap.diagnostics.readinessOnly.
        # debugRender: true                  # each cert boot policy emits a <configpolicy>-debug-render ConfigMap previewing
        #                                    #   the full object stream it WOULD apply (Secret data redacted to a source
        #                                    #   descriptor) and applies NOTHING live. Default: hubBootstrap.diagnostics.debugRender.
```

> **External issuers (Venafi/TPP, ACME, …) and the cert-spec tunables.** cert-manager compares the
> X.509 it gets back against the `Certificate` spec; **any field the issuer overrides becomes permanent
> drift, so cert-manager re-issues every reconcile (~1/min)** — which, against an issuer that notifies on
> issuance, can blast an org's mailing list. Many enterprise issuers enforce their *own* validity,
> key usage, and key type. That is why in `externalCA` / `externalCAReuseServingCert` modes the bootstrap
> requests a **bare** client cert — `dnsNames` + `issuerRef` only — and emits `duration`/`renewBefore`/
> `usages`/`privateKey` **only if you explicitly set them** under `clientIdentity`. In `selfSigned` mode
> our own CA honors the spec verbatim, so the mode-based defaults (incl. the `client auth` usage hub mTLS
> needs) are applied. Only set these fields for an external issuer if you know it will not override them.

There is **no `secrets` key** — this policy only provisions the store. To consume Secrets
from the hub, a consumer creates its own `ExternalSecret` referencing the store by name (the
`storeName` above, default `hub-bootstrap`):

```yaml
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: app-secrets
  namespace: app-secrets
spec:
  secretStoreRef:
    name: hub-bootstrap            # the bootstrap ClusterSecretStore
    kind: ClusterSecretStore
  refreshInterval: 1h
  target: { name: app-secrets, creationPolicy: Owner }
  data:
    - secretKey: db_password
      remoteRef: { key: app-db, property: password }
```

The cert identity and the namespace it reads are fixed by the deployment, so the spoke block sets
no `certCN`/`remoteNamespace`. `certCNPrefix` is read from `config.eso.hubBootstrap` (default the chart
value `hubBootstrap.clientIdentity.certCNPrefix`). The remaining cert-spec tunables
(`certDuration`/`certRenewBefore`/`certUsages`/`privateKey*`) are **emit-only-when-set** with mode-based
fallbacks — see the external-issuer note above; precedence per field is explicit per-deployment config →
chart `values.yaml` → mode-based default (selfSigned sensible / external bare).
`clientIdentity.useDefaultCertValues: true|false` overrides the mode gate, forcing the default set
on/off in any mode; explicitly-set fields always win.

- **Opt-in / all-or-nothing:** the copy policy is a no-op unless `hubBootstrap` is set (needs
  at least a `hubServer`); the trust policy is a no-op unless at least one owned `ManagedCluster`
  (carrying `autoshift.io/owning-namespace` == this policy namespace) exists.
- **Per-cluster identity:** each spoke authenticates as its own unique
  CN `<certCNPrefix>.<managedClusterName>.<baseDomain>`. In the policy namespace that CN can `get`
  only the Secret names that cluster declares, so one cluster's cert cannot read another
  cluster's client key there. The same CN can `get`, `list`, and `watch` every Secret in
  `eso-shared`, including Secrets other deployments placed there. Distinct CNs mean hub audit
  logs can attribute a read to a specific cluster.
- **Cross-cluster ordering** is not expressible via ACM `dependencies` (same-cluster only).
  The spoke policy simply stays noncompliant and retries until the hub has minted the cert
  and granted RBAC — no manual sequencing needed.
- **One-time apiserver rollout:** wiring the CA into `APIServer/cluster spec.clientCA` triggers a
  kube-apiserver rollout the first time it is set. The wiring is **additive** (operator-managed
  client signers stay trusted, so kubelets/admin kubeconfig keep working), and the CA is ~10y, so
  it is effectively a one-time event — adding/removing clusters or deployments only changes per-cluster
  certs/RBAC, not the CA or `clientCA`. In `dryRun` all three parent policies are `inform`.
- **AutoShift never replaces a `clientCA` it does not own:** `APIServer/cluster spec.clientCA`
  references exactly **one** ConfigMap cluster-wide. AutoShift sets it to `<storePrefix>-client-ca`
  only when it is unset or already points there. When it points at another ConfigMap, AutoShift leaves
  it alone if that bundle already contains the AutoShift CA, and otherwise the wiring policy fails
  with a message naming the ConfigMap. Append the CA to that bundle, or unset `spec.clientCA`.
  Teardown unsets `spec.clientCA` only while it points at the AutoShift ConfigMap.
- **Only cluster administrators can mint a trusted client certificate:** the CA issuer is a
  namespaced `Issuer` in `cert-manager`, and every client `Certificate` lives there too. The hub
  apiserver trusts any certificate this CA signs, including one with `O=system:masters`, so no
  namespace that a non-administrator controls may hold a `Certificate` that references it. The
  policy deletes the `ClusterIssuer` `hub-bootstrap-ca-issuer` that earlier versions created.
  On a hub that ran such a version, list the CertificateRequests it issued
  (`oc get certificaterequests -A -o json | jq -r '.items[] | select(.spec.issuerRef.name=="hub-bootstrap-ca-issuer") | .metadata.namespace + "/" + .metadata.name'`)
  and rotate the CA if any is not an expected `hub-bootstrap-client-<cluster>`.
- **Warning on `ClusterIssuer` in the external modes:** in `externalCA` mode the hub apiserver
  trusts every client certificate the external CA signs, including one with `O=system:masters`.
  Make `externalCertAuthority.certIssuer` a namespaced `Issuer` in `external-secrets-operator`, and
  use a CA dedicated to this purpose. With a `ClusterIssuer` chained to that CA, or a
  general-purpose corporate CA, an administrator of any namespace on any spoke can mint a
  certificate that is cluster-admin on the hub. `policy-eso-boot-issuer-advisory` reports
  NonCompliant on every cluster where `certIssuer.kind` is `ClusterIssuer` and that ClusterIssuer
  exists, and the `eso-boot-issuer-advisory-status` ConfigMap in
  `open-cluster-management-agent-addon` carries the details. Nothing depends on that policy, so the
  bootstrap store keeps working. If an approval policy already restricts who can request
  certificates from the ClusterIssuer, set `certIssuer.allowClusterIssuer: true` to acknowledge the
  advisory. A future release changes the default `certIssuer.kind` to `Issuer`.
- **Rotating the bootstrap CA:** the CA `Certificate` uses `rotationPolicy: Never`, so its routine
  renewal keeps the key and existing client certificates keep verifying. To replace the key, delete
  the Secret `cert-manager/hub-bootstrap-ca`. cert-manager reissues the CA with a new key, and the
  wiring policy updates `clientCA` (a kube-apiserver rollout). cert-manager does not reissue a
  certificate because its issuer's CA changed, so also delete the client certificate Secrets
  (`oc delete secret -n cert-manager -l autoshift.io/hub-bootstrap-client-cert=<storePrefix>`).
  cert-manager reissues them from the new CA, and each spoke copies its new certificate. Spoke
  stores fail from the `clientCA` change until that copy lands. When `APIServer.spec.clientCA`
  points at a bundle AutoShift does not manage, the wiring policy does not update it: replace the
  old bootstrap CA in that bundle with `ca.crt` from the new `cert-manager/hub-bootstrap-ca`
  Secret yourself.
- **Upgrading from a release that minted through the `ClusterIssuer`:** with versioned clustersets,
  the hub mint runs under whichever release owns the hub's clusterset, and it mints for every
  cluster. Move the spokes first and the hub last for no interruption: while the old release still
  controls the hub, it mints each moved spoke's certificate into the new release's namespace, and the
  new release copies it from there until the hub moves. Moving the hub first closes the
  `ClusterIssuer` exposure immediately, but spokes still on the old release then keep only their
  last copied certificate, which with the default `certDuration` and `certRenewBefore` has at least
  20 days left if its last copy succeeded. Check the expiry of each spoke's copied certificate
  before you move the hub, and move the spokes within that window. Never move the hub back to a release that predates the
  namespaced `Issuer`; it recreates the `ClusterIssuer`.
- **Owning-namespace label is a hard invariant:** the trust policy mints a client cert only for
  `ManagedCluster`s whose `autoshift.io/owning-namespace` label equals this policy namespace. A spoke
  whose `ManagedCluster` is missing that label (or carries a different value) never gets a cert
  minted, so the copy policy never finds `<storePrefix>-client-<cluster>` and the spoke store stays
  noncompliant indefinitely. The `cluster-labels` policy sets the label; the copy policy's failure
  message calls this out explicitly.
- **Serving CA is resolved on the hub** by the serving-ca policy (custom named cert for the external
  apiserver host → operator-managed serving-CA bundle), stashed in the policy namespace, then copied
  to spokes. The fallback is the operator-managed bundle
  `openshift-config-managed/kube-apiserver-server-ca` (key `ca-bundle.crt`). **Named-cert
  caveat:** that path pins the serving leaf chain (not a CA), so on serving-cert rotation there is a
  one-`evalInterval` window where the spoke trusts the stale leaf and reads fail closed; the
  operator-managed fallback is rotation-clean. The window closes on the next evaluation; no setting
  substitutes a CA bundle for a named cert.

### What a child may read (`sharedNamespace`)

The bootstrap store reads one namespace on the propagating hub. The chart default is `eso-shared`.
`policy-eso-boot-prereqs` creates that namespace. Children get `get`/`list`/`watch` on it, so bulk
pull needs no declarations. Publish into it only what is meant for children.

The policy namespace stays off `hub-bootstrap`. Each child still has a Role there: `get` only,
on the Secret names that child's config declares (`authSecretConfig` hub Secret names and
`config.eso.secrets` remote keys). A cluster that declares nothing gets `rules: []` in the
policy namespace. That Role is not what `hub-bootstrap` uses, and it does not grant `list`.

To retrieve a Secret with the default store, create it in `eso-shared` and reference it from
`config.eso.secrets` with `storeRef.name: hub-bootstrap`. Every child that uses the default
store can `get`, `list`, and `watch` every Secret in `eso-shared`, including Secrets other
deployments placed there.

To read some other parent namespace, declare `additionalReadStores` (the following section)
and point the consumer at that store. The grant on that namespace is `get`, `list`, and
`watch` for each child that declares the store. It is not limited to declared Secret names.
Do not point `additionalReadStores` at the policy namespace.

```yaml
config:
  eso:
    hubBootstrap:
      sharedNamespace: eso-shared   # chart default; an empty value stays eso-shared
```

The store also carries `spec.conditions`. By default only the operand namespace, `eso-shared`, and
`config.defaultSecretsNamespace` may create ExternalSecrets against hub-bootstrap. Add more with
`consumerNamespaces` or `consumerNamespaceSelector`.

An empty `sharedNamespace` does not select the policy namespace. The store and the client CA
policies both treat `""` as `eso-shared`, so the reader grant matches the namespace the store
reads. A broad reader Role and RoleBinding that an earlier release created in the policy
namespace are swept on the next evaluation, but only while the client CA policy reports no
precondition errors. Resolve any errors in its status ConfigMap, then confirm both are gone:

```bash
oc get role,rolebinding hub-bootstrap-reader -n <policy-namespace>
```

### Additional parent-read stores (`additionalReadStores`)

`hub-bootstrap` always reads `sharedNamespace` (`eso-shared` by default). When Secrets must live
in a different parent namespace, declare another store under `additionalReadStores`. Each entry
reuses the same client cert and hub URL as `hub-bootstrap` and sets its own `remoteNamespace`.
Boot-prereqs creates that namespace; hub reader RBAC covers it for children that declare the same
list. Empty disables.

```yaml
config:
  eso:
    hubBootstrap:
      additionalReadStores:
        - name: hub-bootstrap-bmc
          remoteNamespace: openshift-workload-availability
```

Consumers (for example Fence Agents Remediation `secretsMode: eso`) point
`secretStoreRef` at the store `name` you choose.

### What a child may write (`writebackNamespace`)

*How-to: [Create a source Secret and push it](#create-a-source-secret-and-push-it-configesopushsecrets).*

Pull stays on `hub-bootstrap` / `eso-shared`. Write-back uses a **second** `ClusterSecretStore`
named `<storePrefix>-writeback` (`hub-bootstrap-writeback` by default) whose
`remoteNamespace` is `eso-writeback`. `policy-eso-boot-prereqs` creates that namespace.
`policy-eso-boot-store` creates the store (same client cert, same hub URL, same serving CA as
the read store) only when **this cluster** lists `config.eso.pushSecrets`. Empty
`writebackNamespace` disables the store, the namespace, and write RBAC.

Children do not get `list` on `eso-writeback`. The parent Role for each child is:

- `create` on Secrets (Kubernetes cannot name-scope `create`)
- `get` / `update` / `patch` on the `remoteKey` (or `name`) values collected from that
  child's `config.eso.pushSecrets`

The identity is the same client cert as the read store (`api.<cluster>.<baseDomain>` in
`externalCAReuseServingCert`). Isolation is RBAC and namespace, not a second credential. A
`PushSecret` with `storeRef: hub-bootstrap` writes `eso-shared` (or is Forbidden). Do not
grant write on `eso-shared`.

```yaml
config:
  eso:
    hubBootstrap:
      writebackNamespace: eso-writeback   # chart default; set '' to disable write-back
```

`spec.conditions` on the write-back store allow the operand namespace, `writebackNamespace`,
and every entry in `consumerNamespaces` — the same list that widens the read store also widens
the write-back store, so a namespace granted read access to `eso-shared` is granted write access
to `eso-writeback` too. It is a list of namespace **name strings** (`- app-ns`), not maps
(`- name: app-ns`). A map list makes `policy-eso-boot-store` fail hub templating with
`failed to resolve the template`.

Standing copies: the payload is a Secret on the producing cluster, then in each parent's
`eso-writeback`, then in Vault on the global hub. Cluster-admin on a site hub can read spoke
tokens. `deletionPolicy: None` leaves parent Secrets and Vault paths after you drop the
`PushSecret`.

### Trust modes (`config.eso.hubBootstrap.mode`)

*Concept walkthrough: [mTLS trust modes](mechanics.md#3-mtls-trust-modes) in mechanics.md.*

The bootstrap supports three ways to establish the **client identity** the spoke presents to the
hub. The mode selects *who mints the client cert* and *what the hub `APIServer.spec.clientCA`
trusts*; the serving-CA / server-trust half is identical across modes. Pick **one mode per hub** —
`spec.clientCA` is a single field, so deployments sharing a hub must agree.

| Mode | Client cert | Hub `clientCA` trusts | RBAC subject | Hub policy |
|---|---|---|---|---|
| `selfSigned` *(default)* | hub mints per-cluster cert, copies to spoke | hub-minted self-signed CA | derived CN `<prefix>.<cluster>.<baseDomain>` | `…-boot-clientca-self` |
| `externalCA` | **spoke** mints its own cert via a user-provided issuer (key never leaves the spoke) | a shared **external** CA bundle | same CN shape, segment = apiserver host minus the leading `api.` label (`api.ocp.zone-a.example.com` → `ocp.zone-a.example.com`; both sides derive it from the `apiserverurl.openshift.io` ClusterClaim — the full remainder, so same-named clusters in different DNS zones stay distinct; a trailing `.<baseDomain>` is stripped from the segment so the base domain never appears twice) | `…-boot-clientca-ext` |
| `externalCAReuseServingCert` | **spoke reuses its apiserver serving cert** (no cert minted) | the same external CA bundle | the cluster's registered apiserver **host** (discovered from `ManagedCluster.spec.managedClusterClientConfigs[].url`) | `…-boot-clientca-ext` |

Owned ManagedClusters that are not registered yet are **skipped** for that evaluation and
listed in ConfigMap `eso-boot-clientca-ext-pending`. In `externalCA` mode a cluster is pending
when it has no `apiserverurl.openshift.io` ClusterClaim, whether or not
`managedClusterClientConfigs` is set. In `externalCAReuseServingCert` mode a cluster is pending
when its first `managedClusterClientConfigs` entry has no URL. A URL that is present but not
usable is pending as well. They do not fail
`policy-eso-boot-clientca-ext` or block reader RBAC for clusters that already have an identity.
Hard config errors still fail the policy. An empty external CA bundle key, an identity collision
and an exhausted CN budget are listed in `eso-boot-clientca-ext-status`. A missing bundle
ConfigMap fails template resolution instead, and the policy status names it. The bundle is checked
only once at least one cluster is eligible.

The three cert-creation paths — what mints the client cert, what the hub `clientCA` trusts, and
what the per-cluster RBAC binds to:

```mermaid
flowchart TB
  classDef mint fill:#e3f2fd,stroke:#1565c0,color:#0d2c54;
  classDef ext  fill:#e8f5e9,stroke:#2e7d32,color:#14361b;
  classDef wire fill:#fff3e0,stroke:#e65100,color:#4a2500;
  classDef rbac fill:#f3e5f5,stroke:#6a1b9a,color:#2e0a3d;
  classDef dec  fill:#fffde7,stroke:#f9a825,color:#4a3b00;

  MODE{"config.eso.hubBootstrap.mode"}:::dec

  subgraph M1["1 · selfSigned — hub-internal CA · policy-eso-boot-clientca-self"]
    direction TB
    A1["ClusterIssuer hub-bootstrap-selfsigned"]:::mint
    A2["Certificate hub-bootstrap-ca (isCA)<br/>the bootstrap root — long-lived, hub-internal key"]:::mint
    A3["Issuer hub-bootstrap-ca-issuer @ cert-manager"]:::mint
    A4["HUB mints per-cluster Certificate<br/>CN = prefix.cluster.baseDomain · in policy ns"]:::mint
    A5["COPY cert+key → spoke ESO ns (hub-bootstrap-client)"]:::mint
    AW["hub APIServer.spec.clientCA ← hub-minted CA ca.crt"]:::wire
    AR["per-cluster RBAC subject = derived CN"]:::rbac
    A1 -->|signs| A2 -->|backs| A3 -->|issues| A4 -->|copied| A5
    A2 -->|ca.crt| AW
    A4 --> AR
  end

  subgraph M2["2 · externalCA — dedicated certs from a shared external CA · policy-eso-boot-clientca-ext"]
    direction TB
    B0["EXTERNAL CA (out of band)"]:::ext
    B1["user-provided spoke Issuer<br/>externalCertAuthority.certIssuer, chained to the external CA"]:::ext
    B2["SPOKE mints its OWN Certificate<br/>CN = prefix.cluster.baseDomain · key never leaves the spoke"]:::mint
    BW["hub APIServer.spec.clientCA ← external CA bundle (static CM)"]:::wire
    BR["HUB per-cluster RBAC subject = derived CN<br/>(matches the spoke-minted cert automatically)"]:::rbac
    B0 -->|chains to| B1 -->|issues on spoke| B2
    B0 -->|ca-bundle.crt| BW
    B2 -. identical derivation .-> BR
  end

  subgraph M3["3 · externalCAReuseServingCert — reuse spoke apiserver serving cert · policy-eso-boot-clientca-ext"]
    direction TB
    C0["EXTERNAL CA (out of band)<br/>already signed the spoke's apiserver serving cert"]:::ext
    C1["spoke apiserver SERVING cert+key @ openshift-config<br/>discovered via APIServer namedCertificates"]:::mint
    C2["COPY serving cert+key → spoke ESO ns (hub-bootstrap-client)<br/>WARNING replicates the apiserver private key"]:::mint
    CW["hub APIServer.spec.clientCA ← external CA bundle (static CM)"]:::wire
    CR["HUB per-cluster RBAC subject = discovered apiserver host<br/>MUST equal the serving cert Subject CN · serving cert MUST carry clientAuth EKU"]:::rbac
    C0 -->|signs| C1 -->|reused as client cert, copied| C2
    C0 -->|ca-bundle.crt| CW
    C1 -. host from ManagedCluster clientConfig url .-> CR
  end

  MODE -->|selfSigned| M1
  MODE -->|externalCA| M2
  MODE -->|externalCAReuseServingCert| M3
```

In both external modes the hub mints **no CA and no client certs** — it only materializes the
configured external CA bundle into the `openshift-config` clientCA ConfigMap and creates the
per-cluster RBAC. Config (per-deployment, under `config.eso.hubBootstrap`):

```yaml
# externalCA — spoke mints its own cert; chart values supply the defaults.
mode: externalCA
clientIdentity:
  baseDomain: eso.hub.example.com   # REQUIRED: spoke-derived CN + hub RBAC both use it
externalCertAuthority:
  certIssuer:                       # REQUIRED: user-provisioned issuer chained to the external CA
    name: shared-ca-issuer
    kind: Issuer                    # Issuer in external-secrets-operator (see the warning on ClusterIssuer)
    group: cert-manager.io
  caTrustBundle:                    # REQUIRED: the external CA bundle the hub apiserver trusts
    namespace: openshift-config
    name: external-shared-ca
    key: ca-bundle.crt
  # autoshiftProvisioned: true      # default; false if cert-manager + issuer are managed out-of-band
```

> **`externalCAReuseServingCert` is a last-resort mode with a real security blast radius.** It
> copies the spoke's apiserver serving cert **including its private key** into the ESO namespace to
> reuse as the client cert. Only enable it when a customer categorically cannot mint or be issued a
> dedicated client cert. Two **preconditions the policy cannot verify** (if unmet, auth fails
> silently — at the TLS handshake or because RBAC never matches):
> 1. **EKU** — the serving cert must carry `clientAuth` (or `anyExtendedKeyUsage`) in addition to
>    `serverAuth`. A `serverAuth`-only cert is rejected by the hub apiserver's mTLS handshake.
> 2. **Identity** — the hub binds RBAC to the cluster's registered apiserver host, and the
>    kube-apiserver maps a client cert to its Subject CN, so the serving cert's **Subject CN must
>    equal that host**. A cert that carries the host only in SANs (generic/empty CN) will not match.
>
> It needs only `mode` + `externalCertAuthority.caTrustBundle` (no `clientIdentity`/`certIssuer` — the identity is the
> discovered host).

### Mode switches — what gets cleaned up automatically

Switching `mode` on a live hub converges without manual steps. The spoke sweeps the certificate
that would fight the new mode. The hub keeps its self-signed CA, so removal stays explicit:

- **Leaving `externalCA`** (spoke side, `policy-eso-boot-store`): the spoke-minted `Certificate`
  `<prefix>-client` is deleted — otherwise cert-manager would keep renewing it and **rewriting the
  client secret the new mode's copy enforces**, flapping auth on every renewal. The secret itself
  is kept: it is the copy target the new mode overwrites.
- **Leaving `selfSigned`** (hub side, `policy-eso-boot-clientca-self`): nothing is deleted. The
  `ClusterIssuer` `hub-bootstrap-selfsigned`, the `Issuer` `hub-bootstrap-ca-issuer`, the CA
  `Certificate` and its CA `Secret`, and every per-cluster client `Certificate` stay in place, so a
  switch back to `selfSigned` reuses the same CA and every spoke keeps its client certificate. When
  `spec.clientCA` points at the AutoShift ConfigMap, the new mode's wiring policy overwrites that
  ConfigMap in place. When it points at a ConfigMap that AutoShift does not own, AutoShift never
  edits that bundle, so the old CA stays trusted there until you remove it. Do not use
  `teardown: true` for this: teardown removes the whole bootstrap, including the new mode's
  stores and credentials. To remove the unused self-signed estate, delete it by hand once the new
  mode is healthy and no deployment on the hub still runs `selfSigned` (the CA is shared by the
  whole hub):

  ```bash
  oc delete certificate -n cert-manager -l autoshift.io/hub-bootstrap-client-cert=<storePrefix>
  oc delete secret -n cert-manager -l autoshift.io/hub-bootstrap-client-cert=<storePrefix>
  oc delete certificate hub-bootstrap-ca -n cert-manager
  oc delete secret hub-bootstrap-ca -n cert-manager
  oc delete issuer hub-bootstrap-ca-issuer -n cert-manager
  oc delete clusterissuer hub-bootstrap-selfsigned
  ```

  If `spec.clientCA` points at a ConfigMap that AutoShift does not own, also remove the old
  self-signed CA certificate from that bundle, and keep every other CA in it. Until then, an
  unexpired client certificate signed by the old CA can still authenticate to the hub.
- **A departed cluster** (owning-namespace label removed / cluster deleted) has its client
  `Certificate` + `Secret` swept in `selfSigned` even without a mode switch (its RoleBinding
  subject was already dropped by `mustonlyhave`; this removes the renewing cert too).
- **An orphaned owning namespace** (no clusters left in it this evaluation) has its labeled reader
  `Role` (`autoshift.io/secret-reader-role`) and `RoleBinding` (`…-rolebinding`) swept by the
  active mode's clientca policy — each kind independently by its own label, diffed against the
  namespaces the current render wants, so a half-deleted pair still converges.

All cert-manager sweeps are guarded by a CRD-existence lookup, so a cluster that never had
cert-manager installed (e.g. a `selfSigned`-mode spoke) renders cleanly. One consequence: if
cert-manager is **uninstalled before** teardown, the orphaned client certificate `Secret`s can no
longer be discovered through their `Certificate`s. Delete them by hand, scoped to the
`cert-manager` namespace and to this deployment's `storePrefix`, so another deployment on the
same hub keeps its credentials. Run this only after teardown reports Compliant:

```bash
oc delete secret -n cert-manager -l autoshift.io/hub-bootstrap-client-cert=<storePrefix>
oc get crd certificates.cert-manager.io && oc delete certificate -n cert-manager -l autoshift.io/hub-bootstrap-client-cert=<storePrefix>
```

Sweeps are also
skipped while the policy's status ConfigMap reports precondition errors, so a transient derivation
failure can never revoke a live cluster's cert.

### Decommissioning — `teardown: true`

Simply **removing** `config.eso.hubBootstrap` (or unlabeling the last cluster) is deliberately a
no-op: unsetting `APIServer.spec.clientCA` is a disruptive apiserver rollout, and a transient
rendered-config read miss must never dismantle a working fleet. To actually decommission, set the
explicit flag below. That flag clears the shared `APIServer.spec.clientCA` (one field for the
whole hub) and sweeps every labeled reader Role and RoleBinding in every namespace. Other
deployments on the same hub use that field and those labels. Migrate every deployment that
shares the hub off the bootstrap before you run the procedure. Running it while another
deployment still depends on the bootstrap disrupts that deployment.

```yaml
config:
  eso:
    hubBootstrap:
      teardown: true   # (or values-level externalSecretsOperator.hubBootstrap.teardown)
```

Every boot policy then switches from provisioning to removal:

- **spoke** (`boot-store`): the `ClusterSecretStore`, the `<prefix>-client` Secret, the
  `<prefix>-hub-ca` ConfigMap, and (CRD-guarded) the spoke-minted Certificate.
- **hub mint** (`clientca-self`): the full estate — CA Certificate + Secret, the selfSigned ClusterIssuer and the CA Issuer,
  every labeled client Certificate + Secret, and all labeled reader Roles/RoleBindings.
- **hub wiring** (`clientca-self-wire` + `clientca-ext`, both — idempotent): `APIServer.spec.clientCA`
  is set back to `""` (only while it points at that ConfigMap) **before** the `<prefix>-client-ca` ConfigMap is deleted (no dangling
  reference). The clientCA unset is the same disruptive kube-apiserver rollout as first enablement.
- **hub capture** (`serving-ca`): the stashed `<prefix>-hub-ca` ConfigMap in the policy namespace.

Teardown is mode-independent (it even works with a mistyped `mode`). Sequence: migrate or remove the
consumers' ExternalSecrets first (they go NotReady the moment the store is deleted); in the external
modes run teardown **before** dismantling the external PKI (the spoke readiness gate still checks
the issuer/serving cert, and a NonCompliant gate holds `boot-store` Pending — including its
teardown). Once everything reports Compliant, delete the `hubBootstrap` block (and the ESO label if
retiring the cluster from the feature).

### Cleanup reference — every automatic removal in one place

*Concept walkthrough: [cleanup mechanics](mechanics.md#8-cleanup-baked-prune-labels-label-driven-sweeps-explicit-teardown) in mechanics.md.*

The chart never relies on ACM `pruneObjectBehavior`; every removal is an explicit, label-driven
`mustnothave` sweep in the policy that created the object. This table consolidates them — each row
links to the section with the full mechanics:

| Trigger | Removed automatically | Policy |
|---|---|---|
| store entry removed from `config.eso.secretStores` (its `eso-prune` label says `"true"`) | the `ClusterSecretStore`/`SecretStore` itself; its spoke auth `ExternalSecret`s **and their target Secrets** (`creationPolicy: Owner` garbage-collects them); its delivered-CA ConfigMap | `policy-eso-secret-stores` — [pruning](#removing-a-store-pruning-pruneremovedstores-per-store-prune) |
| *(same trigger)* | its hub-side credential `ExternalSecret`s — prune is ANDed across declaring stores, so any store wanting retention wins | `policy-eso-hub-secrets` |
| *(same trigger)* | its cert-auth RBAC (`ClusterRole`/`ClusterRoleBinding`/`Role`/`RoleBinding`) | `policy-eso-cert-auth-rbac` |
| mode switch **leaving `externalCA`** | the spoke-minted `Certificate` `<prefix>-client` (its Secret is kept — the new mode's copy target) | `policy-eso-boot-store` — [mode switches](#mode-switches-what-gets-cleaned-up-automatically) |
| a cluster **departs the deployment** (`selfSigned`) | that cluster's client `Certificate` + generated `Secret` | `policy-eso-boot-clientca-self` |
| an owning namespace has **no clusters left** this evaluation | its labeled reader `Role` + `RoleBinding` (each kind swept independently, so half-deleted pairs converge) | the active mode's clientca policy |
| `diagnostics.debugRender` switched **off** | that policy's `<configpolicy>-debug-render` preview ConfigMap | every cert boot policy — [diagnostics](#diagnostics-readinessonly-debugrender-per-cluster) |
| all preconditions healthy | the policy's `<name>-status` ConfigMap (self-clearing) | every policy with preconditions — [status ConfigMap](#precondition-failures-where-to-look-status-configmap-gate) |
| `hubBootstrap.teardown: true` | the full bootstrap estate, incl. `APIServer.spec.clientCA` set back to `""` | all five cert boot policies — [decommissioning](#decommissioning-teardown-true) |

Deliberate **non-removals** (all safety-motivated):

- **Removing `config.eso.hubBootstrap` is a no-op** — decommission requires the explicit
  `teardown: true` flag, so a transient rendered-config read miss can never dismantle a fleet.
- **Flipping `pruneRemovedStores` after a store is already gone does nothing** — the decision was
  baked into the live objects' `eso-prune` label at emission. Relabel or delete manually.
- **Leaving `selfSigned` removes nothing on the hub.** The self-signed CA, its issuers and the
  client certificates stay, and the new mode's wiring overwrites the clientCA ConfigMap in place
  (no apiserver rollout). Only `teardown` removes the estate and unsets the field.
- **Unlabeled objects are never sweep candidates** — anything created manually or by another tool is
  invisible to every sweep.

Safety gates common to all sweeps: a sweep is skipped while its policy reports **any** precondition
/ store error (a transient derivation failure or a store being fixed must never lose live objects
or revoke a live cert), and when the per-cluster rendered config could not be read at all.

#### Chart-managed labels

Every object the chart may later need to find again is labeled at creation. Useful for auditing
what the chart owns, and for manual cleanup when automation cannot run (e.g. cert-manager
uninstalled before teardown):

| Label | Value | On |
|---|---|---|
| `autoshift.io/eso-store` | `"true"` | `ClusterSecretStore` / `SecretStore` objects from `config.eso.secretStores` |
| `autoshift.io/eso-store-auth` | `"true"` | spoke auth `ExternalSecret`s (`authSecretConfig`) |
| `autoshift.io/eso-store-ca` | `"true"` | delivered-CA ConfigMaps (`caSource`) |
| `autoshift.io/eso-hub-secret` | `"true"` | hub-side credential `ExternalSecret`s (`policy-eso-hub-secrets`) |
| `autoshift.io/eso-cert-auth-rbac` | `"true"` | RBAC from `certAuthRBAC` (all four kinds) |
| `autoshift.io/eso-prune` | `"true"` / `"false"` | all of the above — the prune decision, baked at emission |
| `autoshift.io/hub-bootstrap-client-cert` | `<storePrefix>` | hub-minted client `Certificate`s **and** their generated `Secret`s |
| `autoshift.io/secret-reader-role` | `<storePrefix>` | the shared reader `Role` per owning namespace |
| `autoshift.io/secret-reader-rolebinding` | `<storePrefix>` | the per-cluster reader `RoleBinding`s |
| `autoshift.io/eso-debug-render` | `"true"` | debug-preview ConfigMaps (`diagnostics.debugRender`) |
| `autoshift.io/eso-boot-status` | `"true"` | per-policy status ConfigMaps (+ `autoshift.io/eso-boot-policy: <policy>`) |

```bash
# audit everything the store policies own on a cluster (and each object's baked prune decision)
oc get clustersecretstore,secretstore,externalsecret,configmap -A \
  -l autoshift.io/eso-prune -o custom-columns='KIND:.kind,NS:.metadata.namespace,NAME:.metadata.name,PRUNE:.metadata.labels.autoshift\.io/eso-prune'
oc get clusterrole,clusterrolebinding,role,rolebinding -A -l autoshift.io/eso-cert-auth-rbac

# hub bootstrap estate (hub)
oc get certificate,secret -A -l autoshift.io/hub-bootstrap-client-cert
oc get role -A -l autoshift.io/secret-reader-role
oc get rolebinding -A -l autoshift.io/secret-reader-rolebinding

# change a removed store's baked prune decision (the sweep honors the new value next evaluation)
oc label clustersecretstore <name> autoshift.io/eso-prune=true --overwrite

# manual fallback when cert-manager was uninstalled before teardown; run only after teardown
# reports Compliant (the sweep cannot discover these Secrets once the Certificate CRD is gone)
oc delete secret -n cert-manager -l autoshift.io/hub-bootstrap-client-cert=<storePrefix>
oc get crd certificates.cert-manager.io && oc delete certificate -n cert-manager -l autoshift.io/hub-bootstrap-client-cert=<storePrefix>
```

### Values-file examples — what to put in the AutoShift application (all three modes)

Drop these under a cluster's per-cluster file (`autoshift/values/clusters/<name>.yaml`) as
`clusters.<cluster-name>.config.eso.hubBootstrap`, or — more commonly — under a clusterset
(`hubClusterSets.*.config.eso.hubBootstrap` / `managedClusterSets.*.config.eso.hubBootstrap`),
same keys. The `config.eso.hubBootstrap` block is read on **both** the hub (trust policy) and the
spokes (copy policy), and `mode` selects `APIServer.spec.clientCA` — a single hub-wide field — so
**every deployment sharing a hub must agree on the mode**; setting it at clusterset scope keeps hub
and spokes in lockstep. The per-cluster form below is shown because that is what was asked for.

`hubServer` is mode-independent (the copy policy uses it in every mode); only the
**client-identity** keys differ between modes, so the three examples are otherwise identical. None
of them lists `secrets` — this policy provisions the store only; consumers create their own
`ExternalSecret` against it (see [above](#clustercluster-hub-bootstrap-configesohubbootstrap)).

#### 1. `selfSigned` (default) — hub mints the CA and a per-cluster client cert

No external PKI. Omitting `mode` selects this. `baseDomain` defaults to `autoshift.io`. The cert-spec
tunables are optional and shown only to make the knobs explicit; left unset, selfSigned applies its
mode-based defaults (720h / 480h / `[client auth, digital signature, key encipherment]` / RSA 2048).
Set `clientIdentity.useDefaultCertValues: false` to suppress that default set (cert-manager/issuer
defaults apply instead — but then set `certUsages` yourself: hub mTLS needs `client auth`, which
cert-manager's own default usages omit).

```yaml
clusters:
  my-spoke:                                # must match the cluster name in ACM
    config:
      eso:
        hubBootstrap:
          hubServer: https://api.hub.example.com:6443   # hub apiserver URL (required)
          mode: selfSigned                              # default; may be omitted
          # ---- client identity (all optional in selfSigned) ----
          clientIdentity:
            certCNPrefix: eso-client          # CN = <prefix>.<cluster>.<baseDomain>
            baseDomain: autoshift.io                    # default; origin marker, never leaves the trust domain
            # certDuration: 720h                        # optional; selfSigned default if unset
            # certRenewBefore: 480h                     # optional; selfSigned default if unset
```

#### 2. `externalCA` — spoke mints its own cert from a shared external CA

The spoke mints its client cert via a user-provided `externalCertAuthority.certIssuer` (the key never
leaves the spoke); the hub trusts the shared `externalCertAuthority.caTrustBundle`. `clientIdentity.baseDomain`,
`certIssuer`, and `caTrustBundle` are **all required** — both sides derive the same CN
`<certCNPrefix>.<cluster>.<baseDomain>`, so the hub RBAC matches the spoke-minted cert automatically.

```yaml
clusters:
  my-spoke:
    config:
      eso:
        hubBootstrap:
          hubServer: https://api.hub.example.com:6443
          mode: externalCA
          clientIdentity:
            baseDomain: eso.hub.example.com             # REQUIRED: spoke-derived CN + hub RBAC both use it
            # certCNPrefix: eso-client        # optional; defaults to the chart value
          externalCertAuthority:
            certIssuer:                                 # REQUIRED: user-provisioned, chained to the external CA
              name: shared-ca-issuer
              kind: Issuer                              # Issuer in external-secrets-operator (see the warning on ClusterIssuer)
              group: cert-manager.io
            caTrustBundle:                              # REQUIRED: the external CA bundle the hub clientCA trusts
              namespace: openshift-config
              name: external-shared-ca
              key: ca-bundle.crt
            # autoshiftProvisioned: true                # default; set false if cert-manager + the issuer are out-of-band
```

#### 3. `externalCAReuseServingCert` — spoke reuses its apiserver serving cert

Last-resort mode for when the spoke cannot mint a dedicated client cert: it reuses the apiserver
**serving cert (and its private key)** as the client cert. Needs only `mode` +
`externalCertAuthority.caTrustBundle` — **no** `clientIdentity`/`certIssuer`, because the identity is
the discovered apiserver host, not a derived CN. Read the security blast-radius and the two
unverifiable preconditions (EKU, Subject CN == host) in the callout above before enabling.

```yaml
clusters:
  my-spoke:
    config:
      eso:
        hubBootstrap:
          hubServer: https://api.hub.example.com:6443
          mode: externalCAReuseServingCert
          externalCertAuthority:
            caTrustBundle:                              # REQUIRED: the external CA that signed the serving cert
              namespace: openshift-config
              name: external-shared-ca
              key: ca-bundle.crt
            # autoshiftProvisioned: true                # default; set false if cert-manager is out-of-band
```

### Diagnostics — `readinessOnly` / `debugRender` (per-cluster)

*Concept: [diagnostics run modes](mechanics.md#7-diagnostics-run-modes); using them as instruments:
[troubleshooting.md R9](troubleshooting.md#r9-using-the-diagnostics-toggles-as-instruments).*

Two **separate, composable** switches for bringing up or debugging the cert bootstrap without letting
the active (cluster-mutating) boot policies fire. Both are read **per-cluster** from
`config.eso.hubBootstrap` by a hub template, so one cluster can dry-render or sit readiness-only while
others apply live — they are *not* hub-wide like `mode`. Each defaults to the chart value of the same
name (`externalSecretsOperator.hubBootstrap{ReadinessOnly,DebugRender}`), so you can also flip the
default for a whole deployment and override per cluster/clusterset. They affect only the five cert
boot policies (`clientca-self`, `clientca-self-wire`, `clientca-ext`, `serving-ca`, `boot-store`); the
readiness gates and the non-cert policies (`install`, `secret-stores`, `cert-auth-rbac`,
`secret-reader`) are never touched.

| `debugRender` | `readinessOnly` | what each cert boot policy does on that cluster |
|:---:|:---:|---|
| – | – | applies its objects **live** (normal) |
| ✓ | – | emits its `<configpolicy>-debug-render` preview ConfigMap; **nothing live** |
| – | ✓ | applies nothing (only the preview-CM clear renders — no-op, Compliant); **nothing live** |
| ✓ | ✓ | preview ConfigMap renders (debug wins for output); nothing live → only the readiness gates run |

- **`debugRender`** previews the *full* object stream the policy would apply, resolved on the target
  cluster (real `lookup`/`fromConfigMap` values), **except** Secret-sourced data — that is replaced by
  a `DEBUG would-read/would-copy` source descriptor (namespace/name/key), never the value. The preview
  lands as ConfigMap `eso-boot-<name>-debug-render` (label `autoshift.io/eso-debug-render: "true"`) in
  the policy namespace. Switching `debugRender` back **off** clears the preview ConfigMap
  automatically (the policy `mustnothave`s it whenever debug is inactive).
- **`readinessOnly`** makes the policy a no-op (it stays Compliant, so its dependents still proceed).
  The Policy object still exists — it is *not* absent — which is what lets the per-cluster override work.

#### 4. Debug / test deployment — readiness-only + dry-render

`readinessOnly` and `debugRender` limit live changes from the five cert boot policies only
(`clientca-self`, `clientca-self-wire`, `clientca-ext`, `serving-ca`, `boot-store`). Non-cert
policies still apply live. `debugRender` writes an `eso-boot-<name>-debug-render` ConfigMap
to each cluster's policy namespace and applies no other objects from those five policies.
`readinessOnly` makes those five policies render an empty object stream (Compliant). The
readiness gates still run. Set both flags at clusterset scope only when every cluster in
that set should stay dry. `hubBootstrap` still needs its normal keys (`hubServer`, `mode`,
and the rest) so the previews resolve against real config.

```yaml
# autoshift/values/clustersets/test-eso.yaml  (or hubClusterSets.* / managedClusterSets.*)
managedClusterSets:
  test-eso:
    config:
      eso:
        hubBootstrap:
          hubServer: https://api.hub.example.com:6443   # still required — previews resolve against it
          mode: selfSigned                              # the mode whose object stream you want to preview
          # ---- diagnostics: cert boot policies only; non-cert policies still apply ----
          diagnostics:
            readinessOnly: true                         # those policies render an empty object stream
            debugRender: true                           # each writes eso-boot-<name>-debug-render in the policy namespace
```

Inspect a preview on a target cluster:

```bash
# every boot policy's dry-render, in the policy namespace
oc get cm -n open-cluster-policies -l autoshift.io/eso-debug-render=true

# the full object stream a given policy would have applied (Secret data shown as a descriptor)
oc get cm -n open-cluster-policies eso-boot-store-debug-render -o jsonpath='{.data.rendered\.yaml}'
```

To apply live on one cluster while others stay dry, do not set `readinessOnly` or `debugRender`
on the clusterset. A per-cluster `false` does not override a clusterset `true`: sprig `merge`
treats `false` as empty and keeps the clusterset value. Set both to `true` only in the
per-cluster config of clusters that should stay dry, and leave them unset on the cluster that
should apply live.

## Boot prerequisites — hub-side RBAC (`bootPrereqs`)

The boot machinery resolves its hub templates as the `autoshift-policy-service-account` ServiceAccount,
which must be able to read certain hub objects for those templates to succeed. The concrete driver is
the readiness gates' per-cluster cert-manager-policy compliance check (a hub lookup of
`policies.policy.open-cluster-management.io` in the policy namespace) — without read access there it
fails closed and the gate cannot go Compliant. `policy-eso-boot-prereqs` centralizes that RBAC and is
driven entirely by config, so grants are declared in one place rather than scattered across policies.

The grant list is read **per hub** from that hub's rendered config (`config.eso.bootPrereqs.rbac`),
falling back to the shipped grant list, a literal in the policy manifest. A hub template expands the
grants at policy evaluation time, so a rendered-config override takes effect without re-rendering
the policy. `bootPrereqs.rbac` is a list of grants; each expands to a `Role`+`RoleBinding`
(namespaced) or `ClusterRole`+`ClusterRoleBinding` (cluster), bound to the grant's ServiceAccount.
With an empty list the policy creates no RBAC and stays Compliant, so dependents can always rely on
it (see below). Nothing validates the grants: a grant missing `name` or `serviceAccount.name`, or
naming an unknown `scope`, is skipped, and the gap surfaces as the readiness-hub gate's lookups
failing closed. A namespaced grant is skipped in any namespace that does not exist on the hub.

The shipped list holds one grant, `eso-boot-policy-reader`. An override replaces the whole
list, so include that grant when the override should keep it. The example is that grant:

```yaml
# values file, under config.eso:
bootPrereqs:
  rbac:
    - name: eso-boot-policy-reader            # base name for the generated Role/RoleBinding
      serviceAccount:
        name: autoshift-policy-service-account # subject; namespace defaults to the policy namespace
      scope: namespaced                        # namespaced (default) | cluster
      # namespaces: [open-cluster-policies]     # namespaced scope only; defaults to [ policy namespace ]
      rules:                                   # standard RBAC policyRules, passed through verbatim
        - apiGroups: ["policy.open-cluster-management.io"]
          resources: ["policies"]
          verbs: ["get", "list", "watch"]
```

Placement is hub-only (`placement-eso-boot-hub`, clusters with `autoshift.io/cluster-type: hub`);
these grants back hub-side template resolution. Because the policy **always renders** (empty `rbac`
is a Compliant no-op), `policy-eso-boot-readiness-hub` declares an **unconditional**
`spec.dependencies` on `policy-eso-boot-prereqs` (both are hub-placed, so the same-cluster
dependency is valid), keeping the hub gate Pending until the RBAC is in place. The consumer gate
(`policy-eso-boot-readiness-spoke`) and `policy-eso-boot-store` are placed on managed clusters too,
where this policy is absent, so they carry no such dependency: a dependency on a policy that is not
placed on the same cluster never resolves. Their hub lookups resolve on the hub where the grant
exists, and fail until it does.

The full precursor chain — RBAC backs the gates, the gates hold the active boot policies `Pending`
(via `spec.dependencies`) until their preconditions are `Compliant`:

```mermaid
flowchart TB
  classDef gate fill:#fffde7,stroke:#f9a825,color:#4a3b00;
  classDef rbac fill:#f3e5f5,stroke:#6a1b9a,color:#2e0a3d;
  classDef boot fill:#e3f2fd,stroke:#1565c0,color:#0d2c54;
  classDef ext  fill:#e8f5e9,stroke:#2e7d32,color:#14361b;

  subgraph HUBSET["HUB · cluster-type hub"]
    direction TB
    PRE["policy-eso-boot-prereqs<br/>hub-side RBAC (bootPrereqs.rbac)<br/>SA can read Policies in policy ns"]:::rbac
    CMP["policy-cert-manager (autoshift)<br/>checked per-cluster only when<br/>autoshiftProvisioned=true"]:::ext
    RH["policy-eso-boot-readiness-hub<br/>selfSigned: cert-manager CSV Succeeded (+ cert-manager Policy Compliant)<br/>externalCA / reuse: hub mints nothing → Compliant"]:::gate
    BCS["policy-eso-boot-clientca-self"]:::boot
    BCW["policy-eso-boot-clientca-self-wire"]:::boot
    BCE["policy-eso-boot-clientca-ext"]:::boot
    BSV["policy-eso-boot-serving-ca"]:::boot
    PRE -->|"spec.dependencies (unconditional — prereqs always renders)"| RH
    CMP -. hub lookup of per-cluster status .-> RH
    RH ==>|spec.dependencies| BCS
    RH ==>|spec.dependencies| BCE
    RH ==>|spec.dependencies| BSV
    BCS ==>|spec.dependencies| BCW
  end

  subgraph SPOKESET["SPOKE · every ESO cluster"]
    direction TB
    RS["policy-eso-boot-readiness-spoke<br/>externalCA / reuse: spoke issuer + serving-cert + cert-manager ready<br/>(+ cert-manager Policy Compliant when autoshiftProvisioned)<br/>selfSigned: nothing to assert → Compliant"]:::gate
    INST["policy-eso-install"]:::boot
    BST["policy-eso-boot-store<br/>copies cert + serving CA, builds the ClusterSecretStore"]:::boot
    RS ==>|spec.dependencies| BST
    INST ==>|spec.dependencies| BST
  end

  CMP -.->|"spoke gate runs the SAME Policy lookup on the hub via the prereqs RBAC — ACM deps are same-cluster, so there is no cross-cluster edge between the gates"| RS
```

> Note: `policy-foundation` binds `autoshift-policy-service-account` to `cluster-reader` plus a
> Secret reader. `policy-eso-boot-store` reads the hub URL from `Infrastructure/cluster`, which
> `cluster-reader` covers, so it needs no extra grant.

### Precondition failures — where to look (status ConfigMap + gate)

*Concept: [failure surfacing](mechanics.md#6-failure-surfacing-status-configmap-inform-gate); reading the signals in practice:
[troubleshooting.md §2](troubleshooting.md#2-signal-sources-where-truth-lives-in-the-order-to-consult-it).*

The boot policies never call the template `fail` built-in. `fail` aborts template **processing**, so the
config-policy-controller reports a `template error` whose envelope embeds the **entire** hub-resolved
policy (hundreds of lines, twice — in `status` *and* `spec`) with the real reason truncated off the end:
effectively unreadable in the ACM/OCP console. Instead, every policy that has preconditions is split into
**two ConfigurationPolicies** that surface problems as **data**:

- the **report CP** (`remediationAction: enforce`) — the policy's action CP itself (e.g. `eso-boot-store`;
  only the readiness policies, which have no other action, name theirs `<name>-report`) — does the real
  work, collects every problem into a
  list, and writes a per-policy **status ConfigMap `<name>-status`** in the
  **`open-cluster-management-agent-addon`** namespace (which always exists on a managed cluster) holding
  `policy`, `errorCount`, and the full `errors` list. When everything is healthy it **deletes** that
  ConfigMap (self-clearing). This CP stays Compliant — it just reconciles its objects.
- **`<name>-gate`** (`remediationAction: inform`) asserts (`mustnothave`) that the status ConfigMap is
  **absent**. Present (the report found problems) → **NonCompliant** with a short message naming the
  ConfigMap; absent → Compliant. This gate is the Policy's compliance signal, so anything depending on
  the Policy via `spec.dependencies` keeps gating exactly as before.

No custom Event is emitted — ACM already fires Events on every policy compliance transition. To read the
detail:

```bash
# the Policy shows NonCompliant; the gate's message names the status ConfigMap. Read the full list:
oc get cm eso-boot-store-status -n open-cluster-management-agent-addon -o yaml
oc get cm -n open-cluster-management-agent-addon -l autoshift.io/eso-boot-status=true   # all of them
```

Each message in a flat `errors` list carries a `[hub]`/`[spoke]` prefix naming the **templating layer**
that produced it — hub-template resolution versus runtime resolution on the managed cluster — **not** which
cluster it ran on. A hub-placed all-runtime policy like `policy-eso-hub-secrets` therefore tags its
errors `[spoke]` even though they evaluate on the hub (the hub is the managed cluster there).

Applies to every policy with preconditions: the readiness gates (`policy-eso-boot-readiness-hub`,
`…-readiness-spoke`), the action boot policies (`policy-eso-boot-store`, `…-clientca-self`,
`…-clientca-ext`), and the store policies (`policy-eso-cert-auth-rbac`, `policy-eso-secret-stores`,
`policy-eso-hub-secrets`).
For an action policy the live objects (cert mint, secret copy, the `ClusterSecretStore`) are additionally
gated on **no** precondition errors, so a bad precondition skips the action instead of half-applying it.

Two failure semantics, matched to what the policy provisions:

- **All-or-nothing** for policies that mint a **single shared object** — `policy-eso-boot-store` (one
  store), `…-clientca-self`/`…-clientca-ext` (one CA / clientCA). One bad input blocks the whole mint (a
  half-built shared object is incoherent), exactly as the old `fail`-aborts-everything did.
- **Per-store skip** for policies whose resources are **independent per store** —
  `policy-eso-secret-stores`, `policy-eso-cert-auth-rbac`, and `policy-eso-hub-secrets` (per *credential*).
  A misconfigured store/credential is recorded and **skipped**; every other one still provisions. The
  Policy goes NonCompliant (its status ConfigMap exists) even though most objects are healthy — so
  "NonCompliant" here means *some* store is broken, not that nothing provisioned. Read the status
  ConfigMap to see which. This is deliberate: in a shared dev/test/prod hub, one team breaking their
  store must not stop the workloads pulling from the others.

#### Per-store status format (`policy-eso-secret-stores`)

`policy-eso-secret-stores` provisions many independent stores, so its status ConfigMap keys the problems
**by store then by templating layer** — `errors.<storename>.[hub|spoke]` — instead of the flat list the
other policies use. The store name and the side that produced the error are top-level structural keys, so
you can see at a glance *which* store failed and *which* layer (hub-side hub-template resolution versus
spoke-side runtime resolution) surfaced it. `storeCount` replaces `errorCount` (number of errored stores):

```yaml
# oc get cm eso-secret-stores-status -n open-cluster-management-agent-addon -o yaml
data:
  policy: eso-secret-stores
  storeCount: "2"
  errors: |
    vault-backend:
      hub:
        - caProvider.name is required to deliver caSource
    remote-cluster:
      hub:
        - unsupported authSecretConfig.fromRef "foo"
```

```bash
# just the structured error map:
oc get cm eso-secret-stores-status -n open-cluster-management-agent-addon -o jsonpath='{.data.errors}'
```

## Reading provisioned Secrets (`secret-reader`)

*Concept walkthrough: [consuming what ESO provisions](mechanics.md#9-consuming-what-eso-provisions) in mechanics.md.*

The Secrets ESO provisions are consumed by other AutoShift components. Rather than each
reaching for ESO internals, `policy-eso-secret-reader` creates a
single read-only identity — the **`secret-reader` ServiceAccount** (in the ESO operator
namespace) — and grants it `get`/`list`/`watch` on `secrets` in a configured set of
namespaces (one `ClusterRole` named `eso-secret-reader` + a `RoleBinding` per namespace).

The namespace set is read from the per-cluster rendered config and de-duplicated:

| Config key | Shape | Role |
|---|---|---|
| `config.externalSecretsOperator.secretReaderNamespaces` | list | namespaces to grant read on |
| `config.defaultSecretsNamespace` | string (top-level) | the cluster's default Secrets namespace; **appended** to the list above. `config.externalSecretsOperator.defaultSecretsNamespace` is read when the top-level key is unset |

```yaml
config:
  defaultSecretsNamespace: app-secrets        # top-level; appended to the reader namespaces
  externalSecretsOperator:
    secretReaderNamespaces:
      - team-a
      - team-b
# -> ServiceAccount secret-reader (ns: external-secrets-operator)
#    ClusterRole eso-secret-reader (get/list/watch secrets)
#    RoleBinding eso-secret-reader in team-a, team-b, app-secrets -> the SA
```

The ServiceAccount name defaults to `secret-reader` (`externalSecretsOperator.secretReaderName`
in `values.yaml`) and is created in `externalSecretsOperator.namespace`. With no namespaces
configured, the SA + ClusterRole are still created (no bindings).

### Verify

```bash
oc get clustersecretstores                       # Status / Capabilities / Ready
oc get secretstores -A
oc describe clustersecretstore <name>             # check Ready condition + reason

# cert-auth RBAC generated by policy-eso-cert-auth-rbac:
oc get clusterrole,clusterrolebinding | grep eso-cert-
oc get role,rolebinding -A | grep eso-cert-

# secret-reader identity + RBAC (policy-eso-secret-reader):
oc get serviceaccount secret-reader -n external-secrets-operator
oc get clusterrole eso-secret-reader
oc get rolebinding -A | grep eso-secret-reader

# per-store server-CA delivery (policy-eso-secret-stores, when a store sets caSource):
# the remote serving CA lands in the store's caProvider ConfigMap, in the per-cluster namespace
# named after the managed cluster (the same namespace ACM replicates policies into on the spoke)
oc get configmap remote-ca -n <ManagedClusterName>   # e.g. local-cluster (= the store's caProvider.name)

# hub bootstrap (policy-eso-boot-clientca-self), on the hub:
oc get clusterissuer hub-bootstrap-selfsigned
oc get issuer hub-bootstrap-ca-issuer -n cert-manager
oc get certificate hub-bootstrap-ca -n cert-manager          # the self-signed bootstrap CA
oc get configmap hub-bootstrap-client-ca -n openshift-config # CA wired into apiserver clientCA
oc get apiserver cluster -o jsonpath='{.spec.clientCA.name}'
oc get certificate -A | grep hub-bootstrap-client            # one client cert per owned managed cluster (selfSigned)
oc get role,rolebinding -A | grep hub-bootstrap-reader       # shared reader Role + one RoleBinding per cluster

# hub serving-CA capture (policy-eso-boot-serving-ca), on the hub:
oc get configmap hub-bootstrap-hub-ca -n <policy-namespace>  # serving CA stashed for the copy policy

# hub bootstrap copy (policy-eso-boot-store), on each spoke:
oc get configmap hub-bootstrap-hub-ca -n external-secrets-operator   # serving CA copied in
oc get secret hub-bootstrap-client -n external-secrets-operator      # client cert copied in
oc get clustersecretstore hub-bootstrap                              # the bootstrap store

# everything the store policies own, with each object's baked prune decision — see
# "Cleanup reference — chart-managed labels" for the full label table:
oc get clustersecretstore,secretstore,externalsecret,configmap -A -l autoshift.io/eso-prune
```

## Next Steps: Configuration

### 1. Explore Installed CRDs
After operator installation, check what Custom Resources are available:
```bash
# Wait for operator to install
oc get pods -n external-secrets-operator

# Check available CRDs
oc get crds | grep external-secrets-operator

# Explore CRD specifications
oc explain <CustomResourceName>
```

### 2. Create Configuration Policies
Add a bare manifest under `manifests/`. PolicyGenerator wraps it into a ConfigurationPolicy.
Register the manifest on a `policies` entry in `policy-generator-config.yaml`, and add that
policy name to the matching `policySets` entry. Manifests carry no Placement. Placement for
an existing group stays on that PolicySet's `placementPath`.

```yaml
# manifests/eso-config.yaml
apiVersion: external-secrets.io/v1
kind: ClusterSecretStore
metadata:
  name: eso-config
spec: {}
```

```yaml
# policy-generator-config.yaml
policies:
  - name: policy-eso-config
    description: One line. What this policy provisions and where.
    manifests:
      - path: manifests/eso-config.yaml
    remediationAction: ${REMEDIATION}
    dependencies:
      - name: policy-eso-install
        namespace: ${POLICY_NAMESPACE}
        apiVersion: policy.open-cluster-management.io/v1
        compliance: Compliant
        kind: Policy
policySets:
  - name: policyset-eso-secret-stores
    policies:
      - policy-eso-secret-stores
      - policy-eso-cert-auth-rbac
      - policy-eso-cluster-secrets
      - policy-eso-cluster-push-secrets
      - policy-eso-config
    placement:
      placementPath: placement-eso-secret-stores.yaml
```

For a new group, add a `policySets` entry whose `placementPath` names a new Placement file
at the directory root (`placement-eso-config.yaml`), next to the existing `placement-eso-*.yaml`
files.

### 3. Reference Examples
**Study similar complexity policies:**
- **Simple**: `policies/openshift-gitops/` - Basic operator + ArgoCD config
- **Medium**: `policies/advanced-cluster-security/` - Multiple related policies
- **Complex**: `policies/metallb/` - Multiple configuration types (L2, BGP, etc.)
- **Advanced**: `policies/openshift-data-foundation/` - Storage cluster configuration

### 4. AutoShift Labels
Add configuration labels to `values.yaml` and use in templates:

```yaml
# Add to values.yaml AutoShift Labels Documentation:
# external-secrets-operator-setting<string>: Configuration option (default: 'value')
# external-secrets-operator-feature-enabled<bool>: Enable optional feature (default: 'false')
# external-secrets-operator-provider<string>: Provider-specific config (default: 'generic')

# Use in templates:
setting: '{{ "{{hub" }} index .ManagedClusterLabels "autoshift.io/external-secrets-operator-setting" | default "default-value" {{ "hub}}" }}'
```

## Common Patterns

### CSV Status Checking (Optional)
For operators that need installation verification:
```yaml
- objectDefinition:
    apiVersion: policy.open-cluster-management.io/v1
    kind: ConfigurationPolicy
    metadata:
      name: external-secrets-operator-csv-status
    spec:
      remediationAction: inform
      severity: high
      evaluationInterval:
        compliant: {{ ((($.Values.autoshift).evaluationInterval).compliant) | default "10m" }}
        noncompliant: {{ ((($.Values.autoshift).evaluationInterval).noncompliant) | default "30s" }}
      object-templates:
        - complianceType: musthave
          objectDefinition:
            apiVersion: operators.coreos.com/v1alpha1
            kind: ClusterServiceVersion
            metadata:
              namespace: {{ .Values.externalSecretsOperator.namespace }}
            status:
              phase: Succeeded
```

## Troubleshooting

The full diagnosis manual — system invariants, symptom→cause runbooks with expected outputs,
the end-to-end mTLS probe, and a staged validation pipeline (human- and agent-executable) —
is [troubleshooting.md](troubleshooting.md). The quick checks below cover the basics.

### Policy Not Applied
1. Check cluster labels: `oc get managedcluster <cluster> --show-labels`
2. Verify placement: `oc get placement -n open-cluster-policies`
3. Check policy status: `oc describe policy policy-eso-install`

### Operator Installation Issues
1. Check subscription: `oc get subscription -n external-secrets-operator`
2. Check install plan: `oc get installplan -n external-secrets-operator`
3. Verify operator source exists: `oc get catalogsource -n openshift-marketplace`

### Template Rendering Issues
1. Validate rendering: `cd tools && go test -tags integration ./internal/resolver/...`
2. Check hub escaping: Look for `{{ "{{hub" }} ... {{ "hub}}" }}` patterns
3. Read the failure: the suite names the chart and the stage that failed (render, hub resolution, spoke resolution, YAML validation, label contract)

### PushSecret is not Synced
The source Secret is missing, `storeRef` points at the read store, `consumerNamespaces`
is a list of maps, or a hop was not re-listed on the parent. Full runbook:
[troubleshooting R11](troubleshooting.md#r11-a-pushsecret-is-not-syncing).

### Boot/readiness policy NonCompliant
A boot or readiness Policy showing NonCompliant has hit a precondition — the detail is in its **status
ConfigMap**, not in the policy controller logs (the boot policies no longer use `fail`, so there is no
`template error` to chase). The gate's compliance message names the ConfigMap; read the full list with:
```bash
oc get cm -n open-cluster-management-agent-addon -l autoshift.io/eso-boot-status=true
oc get cm <policy>-status -n open-cluster-management-agent-addon -o jsonpath='{.data.errors}'
oc get cm eso-cluster-secrets-status -n open-cluster-management-agent-addon -o jsonpath='{.data.problems}'
```
Most policies write a flat `errors` list in `data.errors`. `policy-eso-secret-stores` keys that
list as `errors.<storename>.[hub|spoke]` and goes NonCompliant when any store is broken while
still provisioning the healthy ones. Invalid `config.eso.secrets` entries are different:
`eso-cluster-secrets-status` reports them in `data.problems`. `policy-eso-cluster-push-secrets`
uses `data.problems` for its own entries. Keep using `data.errors` for the policies that write
it. See [Precondition failures — where to look](#precondition-failures-where-to-look-status-configmap-gate).

## Resources
- [Operator Documentation](https://operatorhub.io/operator/external-secrets-operator) - Find your operator details
- [AutoShift Developer Guide](../../../docs/developer-guide.md) - Comprehensive policy development guide
- [ACM Policy Documentation](https://access.redhat.com/documentation/en-us/red_hat_advanced_cluster_management_for_kubernetes) - Policy syntax reference in Governence Section
- [Similar Policies](../../README.md) - Browse other policies for patterns and examples