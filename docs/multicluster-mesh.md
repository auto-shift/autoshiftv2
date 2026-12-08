# Multi-cluster service mesh across a hub tree

This page describes the design for a zero-trust, multi-cluster Red Hat OpenShift Service Mesh that
spans an AutoShift hub tree: one root hub, any number of hubs under it, and the clusters each of them
manages. It covers how clusters join a mesh, how membership travels through the tree, how the
certificate authorities are arranged, and how traffic is balanced inside and across the fleet.

The design is in progress on the `feature/mesh-multicluster` branch. The
[status](#status-and-test-plan) section lists which parts are verified on live clusters and which
are not.

## Design rules

The design follows a small set of rules. Each choice later on this page traces back to one of them.

| Rule | What it means in practice |
|---|---|
| No Jobs | Every moving part is a controller that reconciles: cert-manager, the External Secrets Operator, Red Hat Advanced Cluster Management, and the mesh control plane. Nothing runs once and leaves state behind. |
| No service account tokens across clusters | Clusters authenticate to each other with short-lived client certificates. No long-lived token leaves the cluster that issued it. |
| Keys rotate themselves | Every certificate has an issuer that renews it before expiry, and every consumer reloads it without a restart. |
| Nothing is shared by default | A service is visible to other clusters only when it is exported, and a workload is reachable only when an authorization policy allows its caller. |
| Hubs are never in the data path | A hub carries membership and certificates. Requests travel directly between clusters, so a hub outage never stops traffic. |

## Topology

[![Multi-cluster mesh across a hub tree](diagrams/autoshift-mesh-tree.drawio.svg)](diagrams/autoshift-mesh-tree.drawio.svg)

The mesh is ambient, multi-primary and multi-network. Every member cluster runs its own istiod and
`ztunnel`, and an east-west gateway that accepts HBONE mutual TLS from the other members. Each istiod
watches the API server of every other member, so it knows their endpoints, and issues workload
certificates locally.

Two planes have different shapes:

- **The control plane follows the tree.** Membership, certificates and policy move between a cluster
  and its parent hub, one level at a time. The same policy runs at every level.
- **The data plane is flat.** A call from `spoke-b` to `spoke-c` goes straight from one east-west
  gateway to the other, even though the two clusters sit under different hubs. Depth adds no hops
  and no latency.

### Roles in the tree

The policy behaves according to the role of the cluster it lands on.

| Role | Description | What the policy does there |
|---|---|---|
| Leaf | A mesh member with no mesh children | Joins the mesh, and receives its certificates and the full roster from its parent |
| Middle hub | A hub with a parent and with children | Builds the roster of its subtree, publishes it for its parent, and passes the full roster down |
| Root | The hub with no parent | Holds the trust roots, merges every subtree roster into the full roster, and starts it down the tree |

The role defaults from the existing `cluster-type` label, which AutoShift sets from values when it
renders: a `hub` is a root and a `spoke` is a leaf. A middle hub sets
`servicemesh-multicluster-role: 'both'`, following the `ztwim-nested-role` precedent of `hub`,
`spoke` and `both`. The role never depends on whether a parent happens to be visible at runtime,
because a transient read miss would then turn a middle hub into a root.

## Single hub

[![Multi-cluster mesh with a single hub](diagrams/autoshift-mesh-single-hub.drawio.svg)](diagrams/autoshift-mesh-single-hub.drawio.svg)

A single hub with its spokes is the same design as a tree of depth one. The hub is the root, every
spoke is a leaf, and the hub can join the mesh as a member itself, because it manages itself. No
setting differs: a cluster joins by carrying the mesh label, and the role comes from `cluster-type`.

Several parts of the design reduce to a single step:

| Part | In a hub tree | With a single hub |
|---|---|---|
| Roster | Each middle hub publishes a subtree roster, and its parent reads it through a `ManagedClusterView` | The hub builds the full roster directly from each member's `ManagedCluster` and rendered config, with no views |
| Roster delivery | One Secret per member, pulled down one level at a time by the External Secrets Operator | One Secret per member on the hub, pulled by each spoke in one hop |
| Workload certificate authority | Root, then an intermediate per cluster, relayed through the hubs or issued by Vault directly, or no cluster CA at all with istio-csr | Root, then an intermediate per cluster, or no cluster CA at all with istio-csr |
| Reader certificates | Relayed hop by hop by the External Secrets Operator | Delivered in one hop over the `hub-bootstrap` store |
| Issuing mode | `vault`, or `istioCSR` to keep every CA key off the clusters | `hubIssued` is reasonable, because only one hub holds a key in either case. `istioCSR` still removes the key from every spoke |
| DNS | One delegated subdomain per branch, each with its own primaries | One zone. The hub is a primary, and a spoke can be the second, because a primary needs only the DNS operator, CoreDNS and the provider credentials |

A single hub is also the shape the AutoShift validation suite renders, so it is the first target
for the policy, and the tree builds on it.

## Membership through labels and config

Membership uses the same path as every other AutoShift feature: values files, the `cluster-labels`
policy, and the per-cluster rendered config. Nothing is labeled by hand.

```yaml
managedClusterSets:
  prod:
    labels:
      servicemesh-multicluster: 'fleet-a'
    config:
      servicemesh-multicluster:
        network: ''
        trustDomain: 'fleet-a.mesh'
```

- **One label joins a cluster.** The role label is needed only on a middle hub.
- **The label value names the mesh.** Clusters that carry the same value form one mesh, and a cluster
  joins nothing when the label is absent. The Red Hat Zero Trust Workload Identity Manager (ZTWIM)
  federation label `ztwim-federation-mesh` works the same way.
- **Settings live in config.** `network` defaults to the cluster name when it is empty.
  `trustDomain` is one value for the whole mesh: every member must carry the same one, and the policy
  fails and names the cluster when a roster entry disagrees. See
  [one trust domain per mesh](#one-trust-domain-and-one-root-per-mesh) for why.
- **Each AutoShift instance labels its own children.** The root hub's values describe the hubs it
  manages, and each hub's values describe its own clusters, which is how values already flow in a
  [hub-of-hubs topology](hub-of-hubs.md).

## The roster

Every member needs four facts about every other member to build a remote secret: the cluster name,
its network, its API server URL, and the CA that signs that API server's certificate. All four are
already on the hub that manages the cluster, in its `ManagedCluster` and its rendered config. The
east-west gateway address is not part of the roster, because each istiod discovers its peers'
gateways through the API watch.

Each entry is its own object. An API server CA can be around 15 KB with a corporate chain, so a
roster held in one object, or carried in a policy, would reach Kubernetes object size limits at a
few dozen members. One object per member keeps every object small at any mesh size.

A hub can see only the clusters it manages directly, so the root hub cannot see a cluster two
levels down. The roster therefore moves through the tree:

1. **Up.** Each hub publishes one entry per member of its subtree: its own members, plus the entries
   its child hubs publish. The parent reads each entry through a `ManagedClusterView`, over the
   connection Red Hat Advanced Cluster Management already has to that child. The ZTWIM federation
   policy uses views the same way.
2. **Merge.** The root's entries are the full roster.
3. **Down.** Each hub holds the full roster as one Secret per member, and each child pulls them with
   the External Secrets Operator over its `hub-bootstrap` store. On a member, one `ExternalSecret`
   per peer combines that peer's entry with the member's own reader certificate into the remote
   secret. The policy names the peers and carries no CA data.

Properties that follow from this shape:

- **No new credential and no write access.** A child never writes to its parent. The parent reads,
  through a channel that already exists.
- **No loops.** The subtree roster going up and the full roster coming down are separate objects.
- **Containment.** A child's views live in that child's cluster namespace on the parent. A
  compromised hub can misreport its own subtree, but cannot change a sibling's entries. The parent
  rejects an entry whose trust domain or mesh name differs from the mesh, and fails loudly.
- **Fail loud, keep the last state.** When a child's view is missing or stale, the policy fails and
  reports the child by name instead of emitting a shorter roster. Remote secrets are `musthave`, and
  a peer is removed only through an explicit setting, never because an entry disappeared.
- **Convergence.** A new member reaches every cluster in about twice the tree depth multiplied by the
  view refresh interval.

## Certificate authorities

[![Mesh PKI across a hub tree](diagrams/autoshift-mesh-pki.drawio.svg)](diagrams/autoshift-mesh-pki.drawio.svg)

The mesh public key infrastructure (PKI) uses two separate trust roots. They protect different things, and they have opposite shapes.

### One trust domain and one root per mesh

The workload root signs one intermediate for each member cluster. A cluster receives its
intermediate in the `cacerts` Secret that istiod reads, and istiod issues workload certificates from
it. All members chain to one root, so a workload under `hub1` accepts a workload under `hub2`.

In `istioCSR` mode no cluster holds a CA. The cert-manager Operator for Red Hat OpenShift runs the
istio-csr agent on each member, istiod forwards every certificate signing request to it, and a
cert-manager Vault issuer has Vault sign the certificate. The root and every signing key stay in
Vault. Workloads authenticate to istio-csr exactly as they do to istiod, so nothing changes for
them.

Ambient mode fixes two properties of this chain, both confirmed in the upstream `ztunnel` source:

- **One trust domain.** `ztunnel` accepts an inbound connection only when the caller's SPIFFE ID is
  in the same trust domain as its own certificate. A trust domain per cluster would break every
  call between clusters, so a mesh has exactly one.
- **No URI name constraints.** `ztunnel` verifies certificates with the `rustls` WebPKI library,
  which rejects any chain carrying URI name constraints. An intermediate cannot be limited to part
  of the identity space.

The consequence is that **every member's intermediate can sign any identity in the mesh.** A
cluster whose intermediate key is stolen can impersonate any workload on any member. Every member of
a mesh is therefore as trusted as the least protected one. The design limits this rather than
removing it:

- **Separate meshes for separate trust.** Clusters with different security postures, or different
  owners, belong in different meshes, each with its own root. Meshes connect at the edge through
  Red Hat Connectivity Link, where each call is authenticated again.
- **No cluster holds a workload CA key in `istioCSR` mode.** Vault signs each workload
  certificate, so a compromised member can request certificates only while it stays compromised,
  and carries no key away. Every issuance is in the Vault audit log, and the Vault role limits URI
  subject alternative names (SANs) to `spiffe://<trustDomain>/`. The cost is a runtime
  dependency: new pods and renewals need istio-csr, cert-manager and Vault to be reachable.
- **No hub holds a workload key in `vault` mode.** Each cluster obtains its intermediate from Vault
  directly, authenticated by its own client certificate, so a compromised hub gains no workload
  identity. In `hubIssued` mode the hubs relay intermediates and see their keys.
- **Short-lived intermediates.** Cluster intermediates last days, not years. istiod runs with
  `AUTO_RELOAD_PLUGIN_CERTS=true`, so a renewed intermediate is picked up in place, and nothing
  checks revocation, so expiry is what ends a stolen key.
- **Sidecar mode for the most sensitive services.** Red Hat OpenShift Service Mesh 3.5 supports
  SPIRE with federation in sidecar mode, which gives each cluster its own trust domain. That is a
  later phase of this design.

### API client identity: flat

Each istiod reads its peers' API servers with a client certificate, the reader certificate. The CA
that signs reader certificates is trusted by the API server of every member, and the API server
accepts any certificate that CA signs, under whatever user and groups the certificate names. A
certificate with the organization `system:masters` is cluster-admin.

> [!WARNING]
> This is how Kubernetes client certificate authentication works, not a property of this design.
> Every CA in `APIServer.spec.clientCA`, and every CA OpenShift itself trusts for clients, can
> authenticate any user and any group, and members of `system:masters` bypass RBAC entirely. The
> kubeconfig the installation program writes is such a certificate: `system:admin` in `system:masters`, valid
> for ten years, and invalidated only by removing its signing CA, as described in
> [Red Hat Knowledgebase 7144361](https://access.redhat.com/kb/7144361). Adding a client CA adds
> one more key of that strength to every member, so the design treats the API client issuer as a
> cluster-admin credential for the whole fleet:
>
> - The issuer is Vault, with a role that cannot sign `system:masters`, or a cert-manager CA whose
>   key Secret is readable only by cluster administrators.
> - The issuer is used for nothing else, so no workload or serving certificate can authenticate to
>   an API server.
> - Reader certificates are short-lived, because the API server cannot revoke a client certificate.
> - API server audit logs are monitored for any request in the `system:masters` group from a user
>   other than the expected administrators.

This CA therefore stays flat: one issuer, held at the root, never delegated to a hub. An intermediate
on a hub would let that hub mint cluster-admin certificates for the whole fleet, and X.509 name
constraints cannot restrict the organization field.

- **Vault is the preferred issuer.** A Vault PKI role pins the common name and leaves the
  organization empty, so even a caller with access to the role cannot request `system:masters`. The
  Vault policy denies `sign-verbatim`.
- **Delivery is hop by hop.** The External Secrets Operator relays each reader certificate down the
  tree, using the `hub-bootstrap` store between each cluster and its parent.
- **Readers read discovery data, and Secrets only until a fix ships.** The
  `istio-reader-clusterrole` that Istio ships grants get, list and watch on every Secret and
  ConfigMap in the cluster, and creation of `serviceexports`, `TokenReview` and
  `SubjectAccessReview` objects. The policy binds readers to its own cluster role instead, with only
  the read access remote discovery uses, plus a Role that grants only the `istio` ConfigMap in
  `istio-system`. It drops cluster-wide ConfigMaps and every create verb.
- **Secrets stay in the reader role on Service Mesh 3.5.1.** istiod watches a remote cluster's
  Secrets for gateway credentials, which a multi-primary mesh never uses, because every proxy
  connects to the istiod in its own cluster. Without that permission the remote cluster never
  finishes syncing. In ambient mode, an istiod that starts in that state publishes none of the
  cluster's workloads, so traffic to it stops. `PILOT_ENABLE_REMOTE_CREDENTIALS_CONTROLLER=false`
  turns the watch off. In Istio 1.31.4, the version in Red Hat OpenShift Service Mesh 3.5.1, the
  setting crashes istiod as soon as it reads a remote cluster. The fix is in the upstream
  `release-1.31` branch (upstream pull request 63122). Until a Service Mesh release carries it, the
  reader role includes Secrets, and a reader can read every Secret on its peers.
- **Remote secrets are fleet credentials.** A member's remote secrets hold a reader key for every
  peer, so the policy limits read access to Secrets in `istio-system` to istiod and cluster
  administrators.
- **Peers trust the issuer through one policy.** The
  [API server client CA policy](../policies/stable/apiserver-client-ca/README.md) owns
  `APIServer.spec.clientCA` and merges every labeled source ConfigMap. The API client issuer is one
  source. Because it is flat, the merged bundle does not change as the tree grows.
- **Short lifetimes.** The API server does not check revocation for client certificates. Reader
  certificates are short-lived, and removing a reader's RBAC and letting its certificate expire is
  the revocation path.

### Selecting how certificates are issued

| Mode | Workload root | API client issuer | Fits |
|---|---|---|---|
| `hubIssued` | cert-manager CA on the root hub | cert-manager CA on the root hub | A single hub, or a lab. The issuer key is as sensitive as cluster-admin on every member. |
| `vault` | Vault PKI | Vault PKI role with pinned names | A hub tree. Neither root key leaves Vault, and no hub handles a cluster's keys. |
| `istioCSR` | Vault PKI, signing every workload certificate through istio-csr | Vault PKI role with pinned names | The most exposed fleets. No CA key exists on any cluster. Needs Vault reachable from every member at all times. |
| `externalCA` | An existing enterprise CA | An existing enterprise CA | Organizations that mandate their own PKI. |
| `spire` | Red Hat Zero Trust Workload Identity Manager | Not applicable | A later phase. SPIFFE Runtime Environment (SPIRE) integration in Red Hat OpenShift Service Mesh 3.5 supports sidecar mode only. |

The Zero Trust Workload Identity Manager `upstreamAuthority.vault` plugin authenticates with a
service account token, which the design rules exclude. Where SPIRE needs Vault behind it, the
`certManager` upstream authority with a Vault issuer that authenticates by client certificate
is used instead.

## Global load balancing

[![Global load balancing across a hub tree](diagrams/autoshift-mesh-global-lb.drawio.svg)](diagrams/autoshift-mesh-global-lb.drawio.svg)

Load balancing happens at two layers, and neither puts a hub in the request path.

### Between services inside the mesh

The mesh balances east-west traffic itself. A service exported with `istio.io/global: 'true'` has
endpoints in every cluster that runs it, and `ztunnel` spreads calls across all of them. Setting
`trafficDistribution: PreferClose` on the Service keeps calls in the local cluster while it has
healthy endpoints, and sends them through the east-west gateways only when it does not.

### From users to applications

Red Hat Connectivity Link balances north-south traffic through DNS. Each member's Gateway carries a
`DNSPolicy` that publishes the Gateway's load balancer address with geographic and weighted routing,
and health checks remove an unhealthy cluster from the answers.

Connectivity Link multi-cluster delegation divides clusters into two roles:

- **Secondaries** create delegating `DNSRecord` objects for their Gateways and never contact the DNS
  provider. Spoke clusters are secondaries, so no spoke holds DNS credentials.
- **Primaries** read the delegating records from every secondary, merge them into one authoritative
  record set, and either write it to a cloud DNS provider or serve it from CoreDNS. Hubs are
  primaries. They receive the DNS credentials from Vault through the External Secrets Operator.

Primaries read secondaries through kubeconfig interconnection Secrets. These are rendered by the
External Secrets Operator with client-certificate credentials, the same pattern as the mesh remote
secrets, so the reader identity can read `DNSRecord` objects and nothing else.

Delegation is documented as a single level, so the tree is expressed in DNS itself. The root owns
the public zone and delegates a subdomain to the primaries of each branch with NS records. Each
branch then runs delegation for its own clusters. A failed branch affects only its own subdomain.

Run at least two primaries for any zone. With CoreDNS the primaries answer queries, so a single
primary is a DNS outage when it is down. With a cloud provider the published records survive, but
nothing removes a failed cluster from them until a primary returns.

## Robustness

| Failure | Effect | Mitigation |
|---|---|---|
| A cluster stays offline past its intermediate lifetime | The `cacerts` intermediate has expired when the cluster starts again, and istiod cannot sign workload certificates until cert-manager renews it. | cert-manager renews an expired certificate as soon as it starts, and istiod reloads it in place. `istioCSR` mode has no intermediate on the cluster. |
| A parent hub is down | Joins stop and reader certificates stop renewing. When a reader certificate expires, the cluster's istiod stops refreshing that peer's endpoints. Traffic continues. | Reader certificates last several days and renew at two-thirds of their lifetime. The root hub is protected by the hub backup and restore described in [disaster recovery](disaster-recovery.md). |
| The root hub is down | Joins and rotation stop fleet wide. Traffic continues. | The same, and the workload root and API client issuer stay in Vault rather than on the hub. |
| Vault is unreachable | In `istioCSR` mode new pods cannot get a workload certificate and existing certificates stop renewing, so the mesh degrades within a certificate lifetime. Other modes keep working until an intermediate expires. | Run Vault highly available and close to the members, and alert on istio-csr signing errors. |
| A roster read misses | Without care, a shorter roster deletes remote secrets. | The policy fails and keeps the last state. Peers are removed only through an explicit setting. |
| A hub is compromised | The hub can misreport its own subtree. In `hubIssued` mode it also sees the intermediate keys it relays. | `vault` mode, where no hub handles a key. The parent rejects entries outside the mesh. The hub holds no API client CA, so it cannot mint cluster-admin certificates for any member. |
| A member is compromised | Its intermediate can sign any identity in the mesh, and its remote secrets give read access to every peer's discovery data and, on Service Mesh 3.5.1, every peer's Secrets. | `istioCSR` mode, where the member holds no CA key. Otherwise separate meshes for separate trust and short-lived intermediates. Readers lose Secrets access once a Service Mesh release carries the upstream fix. See [one trust domain per mesh](#one-trust-domain-and-one-root-per-mesh). |
| A cluster restarts | A pod that survives a node restart gets a new network namespace, and on OpenShift its enrollment depends only on the Istio CNI node agent. In Istio 1.31.4 the agent does not enroll the new namespace, so the pod runs without redirection: its traffic leaves without mutual TLS, and calls to it from other clusters fail. | Istio 1.31.5 re-enrolls such pods (upstream pull request 61183). Until a Service Mesh release carries it, restart meshed workloads after a cluster restart, and check that `ztunnel` logs their connections. |
| An east-west gateway is exposed | The gateway's load balancer is reachable from wherever its network allows. | The Service accepts only port 15008 from member networks through `loadBalancerSourceRanges`, set with the Gateway's `spec.infrastructure.parametersRef`, and uses an internal load balancer where networks are peered. |
| The mesh grows large | Every istiod watches every peer, so API watches grow with the square of the member count. | Split the fleet into several meshes with different label values, joined at the edge through Connectivity Link. |
| The API server client CA is rewritten | An interrupted write can leave an empty bundle on a control plane node. | The flat API client issuer keeps the bundle stable. The policy refuses to write an empty bundle. |

## Integration with other components

**Red Hat OpenShift GitOps.** The Argo CD Agent shipped with OpenShift GitOps 1.22 supports mutual
TLS between the principal and the agents. The design uses `principal.auth: mtls:uri:spiffe://...`
with a certificate the spoke requests from its own cert-manager, so the identity is a SPIFFE ID in
the URI SAN and no token is involved. SPIFFE-native agent authentication is not in a released
operator yet. The principal and agents do not reload a renewed certificate, so a rotation
restarts them.

**Red Hat Connectivity Link.** Besides DNS, Connectivity Link enforces authentication at the Gateway.
An `AuthPolicy` validates JWT-SVIDs through `jwt.issuerUrl` pointed at the SPIRE OIDC discovery
provider. Its `x509` method reads one CA per Secret, accepts only the leaf signer, and does not
expose the URI SAN, so it cannot authorize on a SPIFFE ID.

**Red Hat Zero Trust Workload Identity Manager.** ZTWIM federation already pairs clusters by label and
seeds trust bundles through `ManagedClusterView`, within one hub. A shared roster built as this page
describes would let federation span branches of the tree as well.

Workloads read their own secrets from Vault with a SPIFFE identity rather than a service account
token: SPIRE issues a JWT-SVID, and Vault JWT authentication validates it against the SPIRE OIDC
discovery provider. The
[Layered Zero Trust validated pattern](https://validatedpatterns.io/patterns/layered-zero-trust/)
shows this flow on a single cluster, and is the single-cluster identity layer this mesh extends
across clusters. Two of its choices differ from this design: it gives each cluster its own SPIRE
trust domain, which an ambient mesh cannot span, so the mesh keeps a trust domain of its own, and
its External Secrets Operator store authenticates to Vault with a service account token. Back
SPIRE with cert-manager or Vault as its upstream authority. Its default self-signed CA lasts a
day, and a cluster that stays offline longer comes back with agents that cannot attest.

**External Secrets Operator.** The External Secrets Operator has no SPIFFE support. It authenticates
to a parent hub's API server and to Vault with client certificates, and reads the certificate again
at each login, so rotation needs no restart. A `ClusterSecretStore` restricts which namespaces can
use it through `spec.conditions`, which is how the mesh store is limited to `istio-system`.

## Status and test plan

The [`servicemesh-multicluster` policy](../policies/stable/servicemesh-multicluster/README.md)
implements the single-hub design in `hubIssued` mode. The tree, the `vault` and `istioCSR` modes and
Connectivity Link are design only.

Verified on two live Red Hat OpenShift 4.22 clusters with Red Hat OpenShift Service Mesh 3.5:

- Ambient multi-primary, multi-network traffic between the clusters through east-west gateways.
- A shared root from cert-manager, with an intermediate per cluster delivered by the External
  Secrets Operator under per-cluster RBAC.
- Remote secrets with no service account token: reader certificates from a dedicated API client CA,
  rendered into kubeconfig files by the External Secrets Operator.
- The API server client CA policy merging several sources on both clusters, with no new
  kube-apiserver revision.
- Rotation of reader certificates and of the cluster intermediate, with istiod reloading the
  intermediate in place and traffic continuing.

Confirmed in upstream source, release 1.28:

- `ztunnel` rejects an inbound caller from another trust domain.
- The `rustls` WebPKI verifier that `ztunnel` uses rejects chains with URI name constraints.
- `istio-reader-clusterrole` grants read access to every Secret and ConfigMap in the cluster.

Verified on live clusters with Red Hat OpenShift Service Mesh 3.5.1:

- The `servicemesh-multicluster` policy builds a single-hub mesh of two clusters from values
  alone: the hub issues one root, an intermediate and reader certificate per member, and the
  roster; each member brings them through the External Secrets Operator; both istiods report
  their peer synced; and traffic flows both ways. A member can read only its own keys on the
  hub, and istiod loads a new intermediate without restarting.
- A `ManagedClusterView` from a middle hub returns a ConfigMap from its managed cluster, with its
  data, in `status.result`.
- A reader without Secrets access leaves the cluster in `timeout`. After istiod restarts, the
  ambient index holds none of that cluster's workloads, and every call stays local.
- A reader role without cluster-wide ConfigMaps, `TokenReview`, `SubjectAccessReview` or
  `serviceexports` creation, with Secrets, keeps both clusters `synced` and traffic flowing both
  ways.
- Traffic between clusters through an east-west gateway with port 15021 removed.
- After a cluster restart, ambient pods that started again with the node kept the
  `ambient.istio.io/redirection: enabled` annotation without redirection. Their traffic bypassed
  `ztunnel` with no error, and the remote side rejected calls to them. The Istio CNI agent logged
  `can't find netns for pod` at startup and did not retry. Restarting the workloads restored
  redirection.
- A Role limited by `resourceNames` to the `istio` ConfigMap satisfies the mesh watcher in istiod.
- `PILOT_ENABLE_REMOTE_CREDENTIALS_CONTROLLER=false` crashes istiod 1.31.4 when a remote cluster is
  added.
- A Gateway `parametersRef` ConfigMap sets `loadBalancerSourceRanges` and removes port 15021 from
  the east-west gateway Service.
- The API server client CA policy merges a newly labeled source on a live cluster.

Not yet tested:

- A third level: a cluster under a middle hub, with its certificates relayed two hops and its roster
  entries read through `ManagedClusterView` objects.
- `PILOT_ENABLE_REMOTE_CREDENTIALS_CONTROLLER=false` on a Service Mesh release that carries the fix.
- A cluster obtaining its intermediate from Vault directly.
- `trafficDistribution: PreferClose` in ambient mode.
- Connectivity Link delegation with client-certificate interconnection Secrets.
- The `vault` mode end to end.
- The `istioCSR` mode: istio-csr in ambient mode across clusters, with a cert-manager Vault issuer
  that authenticates by client certificate.

The next test adds a cluster under a middle hub as a third member, then calls it directly from a
cluster on another branch.
