# `ztwim`

Deploys the Red Hat **Zero Trust Workload Identity Manager** operator and its SPIRE control plane,
giving every workload on the cluster a short-lived, cryptographically verifiable SPIFFE identity
(an SVID) instead of a long-lived secret.

The operator is the productized build of upstream SPIRE, the reference implementation of the SPIFFE
standard. AutoShift installs the operator and configures its operands; SPIRE itself then handles
attestation, issuance and rotation.

For a deployment that is misbehaving, see [TROUBLESHOOTING.md](TROUBLESHOOTING.md). Several
failure modes in this component report success, so start with the inform policies listed there.

## What it deploys

| Policy | Creates | Placement |
|---|---|---|
| `policy-ztwim-operator-install` | Operator subscription and namespace | `autoshift.io/ztwim: 'true'` |
| `policy-ztwim-instance` | `ZeroTrustWorkloadIdentityManager` (trust domain, cluster name) | same |
| `policy-ztwim-cnpg` | `Cluster` for the SPIRE datastore, and its credentials | `+ autoshift.io/cloudnative-pg: 'true'` |
| `policy-ztwim-datastore-creds` | inform barrier: holds the operands back until the database password exists | same as install |
| `policy-ztwim-config` | `SpireServer`, `SpireAgent`, `SpiffeCSIDriver`, `SpireOIDCDiscoveryProvider` | same |
| `policy-ztwim-federation` | `ClusterFederatedTrustDomain` per foreign trust domain | `autoshift.io/ztwim-federation: 'true'` |
| `policy-ztwim-federation-endpoint` | Route publishing the bundle endpoint under the `*.apps` wildcard | `autoshift.io/ztwim-federation-mesh` set |
| `policy-ztwim-federation-bundle` | CronJob republishing this cluster's bundle as JWKS | same |
| `policy-ztwim-federation-views` | `ManagedClusterView` per mesh member, publishing its bundle and endpoint | `autoshift.io/cluster-type: 'hub'` |
| `policy-ztwim-federation-mesh` | `ClusterFederatedTrustDomain` per peer, bundle included | `autoshift.io/ztwim-federation-mesh` set |
| `policy-ztwim-federation-mesh-effective` | inform only: the mesh produced a resource per peer domain | same |
| `policy-ztwim-ready` | inform only: SPIRE server readiness | same as install |
| `policy-ztwim-datastore-effective` | inform only: the server runs on the datastore that was asked for | same as install |
| `policy-ztwim-nested-hub` | gRPC Route, per-spoke kubeconfig, `k8s_psat` patch, downstream entries | `ztwim-nested-role: 'hub'` or `'both'` |
| `policy-ztwim-nested-spoke` | trust bundle, upstream agent, upstream CSI, upstream authority | `ztwim-nested-role: 'spoke'` or `'both'` |
| `policy-ztwim-nested-auto-reset` | scales the spoke's SPIRE server to 0 and **deletes its datastore volume claim** so a changed chain takes effect | `+ ztwim-nested-auto-reset: 'true'` |
| `policy-ztwim-nested-auto-resume` | scales the SPIRE server back to 1 after the reset | same |
| `policy-ztwim-nested-hub-effective` | inform only: hub-side policies actually produced something | `ztwim-nested-role: 'hub'` or `'both'` |
| `policy-ztwim-nested-spoke-effective` | inform only: spoke-side policies actually produced something | `ztwim-nested-role: 'spoke'` or `'both'` |
| `policy-ztwim-nested-spoke-chained` | inform only: the CA chain actually formed | `ztwim-nested-role: 'spoke'` or `'both'` |
| `policy-ztwim-operand-drift` | inform only: operands still on the previous release's images | same as install |
| `policy-ztwim-operand-reconcile` | deletes a stale operand so the operator recreates it | `autoshift.io/ztwim-operand-reconcile: 'true'` |

The policies are chained with `dependencies`, because the operand controllers read the trust domain
and cluster name from the `ZeroTrustWorkloadIdentityManager` singleton.

## Enable it

```yaml
hubClusterSets:
  hub:
    labels:
      ztwim: 'true'
```

Everything else has a working default. The trust domain becomes the cluster base domain and the
SPIRE CA is self-signed, which is enough to start issuing SVIDs on a single cluster.

## Configuration

All settings are data, so they live in `config.ztwim` rather than in labels. The full shape is in
[`autoshift/values/clustersets/_example.yaml`](../../../autoshift/values/clustersets/_example.yaml).
Every key is optional. In nested SPIRE a `spoke` inherits `trustDomain` from the hub, and the policy
fails if it cannot read it. Set `trustDomain` explicitly on a `both` cluster, which does not inherit it.
`nested.hubEndpoint` is derived from the hub's Route.

| Key | Default | Notes |
|---|---|---|
| `trustDomain` | cluster base domain | The SPIFFE identity namespace. See the warning below. |
| `clusterName` | ManagedCluster name | Stamped into every agent SPIFFE ID by the node attestor. |
| `jwtIssuer` | `https://spire-oidc.<ingress domain>` | Must resolve under the `*.apps` wildcard. |
| `caSubject` | `autoshift` / `US` / `AutoShift` | Subject of the SPIRE CA certificate. |
| `persistence` | `5Gi`, `ReadWriteOnce` | Datastore volume. `storageClass` is omitted unless set. |
| `datastore` | `sqlite3` | See the database note below. |
| `datastore.external` | omitted | Points SPIRE at a database AutoShift does not run. Suppresses the CloudNativePG cluster. |
| `datastore.tlsSecretName` | omitted | Client certificate authentication instead of a password. PostgreSQL rejects it today, because the Operator mounts the key world-readable. |
| `upstreamAuthority` | omitted | Chains the SPIRE CA under an external authority. |
| `federatedTrustDomains` | empty | One `ClusterFederatedTrustDomain` per foreign domain. Requires the `ztwim-federation` label. |
| `federation` | omitted | `SpireServer.spec.federation`: this server's own bundle endpoint and peers. Distinct from the row above. |
| `federation.bundleEndpoint.profile` | `https_spiffe` | How peers authenticate this endpoint. Immutable once set. |
| `federation.publishEndpointRoute` | `'true'` | Publishes the bundle endpoint under the `*.apps` wildcard. |
| `federation.bundleEndpointHost` | derived from the Route | The name peers fetch from when the Route is off. |
| `federation.publishBundleJwks` | `'true'` | Runs the CronJob that republishes this bundle as JWKS. Required on every member of a federation mesh. |
| `federation.bundleJwksSchedule` | `'*/10 * * * *'` | Schedule for that conversion. |
| `bundleConfigMap` | `spire-bundle` | ConfigMap the server publishes its trust bundle into. |
| `subscriptionName` | operator package name | Override only for a mirrored or renamed package. |
| `caKeyType` | `rsa-2048` | CRD restricts this to FIPS-approved algorithms. |
| `caValidity` / `defaultX509Validity` / `defaultJWTValidity` | `24h` / `1h` / `5m` | CA and SVID lifetimes. |
| `agent` | inherits `logLevel` | `logLevel`, `workloadAttestorVerification`. |
| `csiDriver` | `csi.spiffe.io` | `pluginName`, `agentSocketPath`. |
| `oidcDiscoveryProvider` | 1 replica, managed Route | `logLevel`, `replicaCount`, `managedRoute`. |
| `nested.hubEndpoint` | derived from the hub's Route | Override only for an external load balancer in front of the hub. |

> **Changing the trust domain is destructive.** SPIRE caches its CA and every issued identity
> against the trust domain in its datastore. Changing it after the fact orphans that state, and
> recovery means clearing the datastore volume. Decide it before the first deployment.

### Rooting the SPIRE CA in an upstream authority

By default the SPIRE server mints its own self-signed root. To chain it under an existing authority,
set `config.ztwim.upstreamAuthority`. The CRD supports exactly two plugins:

```yaml
config:
  ztwim:
    upstreamAuthority:
      certManager:
        issuerName: 'autoshift-ca'
        issuerKind: 'ClusterIssuer'
        namespace: 'cert-manager'
```

`autoshift-ca` is the built-in cert-manager issuer from the
[`cert-manager`](../cert-manager/README.md) policy, so this needs `cert-manager: 'true'` and
`cert-manager-ca: 'true'` on the same cluster.

> **This alone does not give you a shared fleet root.** `autoshift-ca` is self-signed **per
> cluster**, so each cluster gets its own root and chaining to it only adds a layer. For one root
> across the fleet, also point `config.certManager.ca.issuer` at a signer common to every cluster,
> which makes `autoshift-ca` an intermediate rather than a root.

The `vault` plugin is the other option, taking a Vault address, PKI mount point and Kubernetes auth
role.

### Backing the datastore with an external database

SQLite is the default and is a file on the SPIRE server's own volume. For a database instead, there
are three ways to name one, tried in this order.

**1. An explicit connection string.** `config.ztwim.datastore.connectionString` is used verbatim and
works for any `databaseType`. It is the escape hatch, and the one option that carries no
credential handling: whatever you put in it is what SPIRE gets, so put no password in it. This file
is committed to git.

**2. An external database you name, with credentials in a Secret.** This is the option that does not
depend on CloudNativePG. The location is configuration and the credentials are not:

```yaml
config:
  ztwim:
    datastore:
      databaseType: 'postgres'
      external:
        host: 'postgres.example.com'
        port: 5432
        databaseName: 'spire'
        sslMode: 'require'
        configSecretRef:
          name: 'spire-db-credentials'
          namespace: 'zero-trust-workload-identity-manager'
          usernameKey: 'username'
          passwordKey: 'password'
```

Create that Secret **on the managed cluster**, not on the hub. The lookup that reads it is a spoke
template, so the password is never written to a values file and never passes through git. Only
`name` is required; every other key of `configSecretRef` defaults to what is shown. A `user` under
`external` supplies the username when the Secret does not carry one.

Setting `external` **suppresses** the CloudNativePG cluster rather than adding to it. Standing one up
beside a database AutoShift does not manage would leave an unused database consuming storage and a
second set of credentials to rotate.

**3. Nothing, which derives the database AutoShift runs.** With `databaseType: 'postgres'` and
`autoshift.io/cloudnative-pg: 'true'`, the connection string is built from the CloudNativePG cluster
in `manifests/cnpg` and the password read from the Secret it generates.

> **The password lands in the `SpireServer` resource on all three paths.** `connectionString` is a
> plain string and the CRD has no secret reference for it, so options 2 and 3 keep the credential out
> of git but not off the cluster. `datastore.tlsSecretName` is the CRD's own answer: client
> certificate authentication, with no password in the string at all. It does not work with PostgreSQL
> today; see [Fields the API refuses to change](#fields-the-api-refuses-to-change). It is passed through when set
> and is the right choice for production, but the certificate has to be trusted by the database,
> which is work on the database rather than here.

**`policy-ztwim-datastore-creds` holds the operands back until the password exists.** SPIRE cannot be
handed a connection string with an empty password, and SQLite is not a safe placeholder: the server
would mint the trust domain's certificate authority against it, and swapping the datastore later
discards that authority and makes every agent re-attest. On a running cluster the same substitution
is destructive outright, putting SQLite over a live database under `musthave` and enforce.

The barrier is inform only and Compliant on every cluster that did not ask for PostgreSQL, so it stalls
nothing else. It shares a placement with `policy-ztwim-config` because a policy dependency resolves
against the depending cluster's own copy of a policy. While it is NonCompliant the operand policy is
Pending, so a new cluster waits and a running `SpireServer` keeps its datastore. The template carries
the same protection independently: it omits the `datastore` key rather than write SQLite over a live
database, and `musthave` never removes a field it is not given.

A cluster that asks for PostgreSQL and supplies no credentials therefore does not deploy SPIRE at all.
That is deliberate. The alternative builds a certificate authority on the wrong datastore and
destroys it later.

`policy-ztwim-datastore-effective` reports the other half, a datastore that is not what was asked for,
by reading the generated `server.conf` rather than the resource. It also catches the quieter mistake
of configuring `external` or `tlsSecretName` while leaving `databaseType` at `sqlite3`, where every
policy involved correctly has nothing to do and reports Compliant.

> **Changing the datastore is destructive.** A different datastore is an empty datastore, so SPIRE
> mints a new certificate authority and the previous trust domain root is gone. Decide this before
> the first deployment, alongside the trust domain.

### Federating with another trust domain

Federation joins **independent** trust domains: each keeps its own CA and they exchange trust
bundles over a federation endpoint.

```yaml
hubClusterSets:
  hub:
    labels:
      ztwim: 'true'
      ztwim-federation: 'true'
    config:
      ztwim:
        federatedTrustDomains:
          - trustDomain: 'other.example.com'
            bundleEndpointURL: 'https://spire-federation.apps.other.example.com'
            bundleEndpointProfile:
              type: 'https_spiffe'
              endpointSPIFFEID: 'spiffe://other.example.com/spire/server'
```

Federation is not transitive, and it does not propagate along an upstream authority chain. Every
cluster that must authenticate a foreign domain needs its own entry.

## Known limits

**Nested SPIRE works, but it is expensive.** See the section below before enabling it. The cost is
real: the `SpireServer` CRD exposes only the `certManager` and `vault` upstream authority plugins,
so the `spire` plugin that nesting needs is reached by patching the `server.conf` the operator
generates, held in place by `CREATE_ONLY_MODE`. That flag is read from a single environment
variable by **every** ZTWIM controller, so once it is on, no operand change reconciles on that
cluster until the resource is deleted and recreated.

**High availability is a SPIRE feature that this Operator does not expose.** Upstream SPIRE
documents it as a first-class mode: configure every server in the trust domain against one shared
datastore, and each server maintains its own certificate authority, either self-signed or an
intermediate beneath a shared root. No shared key manager is needed, so the `disk` key manager this
Operator offers is sufficient. Scaling the StatefulSet by hand does produce a working pair, with
each server signing under its own authority, both authorities in the shared trust bundle, and agents
accepting an identity issued by either.

Do not rely on it. Red Hat lists high availability for the SPIRE server and the OpenID Connect
Discovery Provider as an unsupported configuration, which is why the `SpireServer` custom resource
has no `replicas` field and no `PodDisruptionBudget` field at v1.1.1. The Operator also restores the
replica count on any cluster not held in `CREATE_ONLY_MODE`. The gap is in the productization rather
than in SPIRE, so exposing a replica count is a reasonable request to make of Red Hat. Red Hat's own documentation for the `SpireServer` custom
resource, from OpenShift Container Platform 4.19 through 4.22, lists no such field and shows
`spire-server 1/1` with a single `spire-server-0` pod as the expected result. The operator CSV
declares `capabilities: Basic Install`, the lowest level. This is a limit of the operator, not of
AutoShift: no setting in this policy changes it. When the pod is down, agents keep serving cached SVIDs until
`config.ztwim.defaultX509Validity` expires, one hour by default, after which the trust domain stops
issuing. Plan maintenance inside that window.

**Changing persistence recreates the `SpireServer`.** The custom resource definition rejects any change
to `persistence.size`, `accessMode` or `storageClass`, so when you edit `config.ztwim.persistence` the
policy deletes the `SpireServer` and creates it again. The certificate authority survives in the
datastore, because the existing volume claim is kept. For the same reason the new size does not resize
that volume, so choose the size at install time.

**Federation cannot be turned off once enabled.** A validation rule states that federation
configuration cannot be removed once set, so even editing the resource directly will not clear it.
Removing `config.ztwim.federation` from values does not attempt the removal at all, it simply stops
AutoShift managing the field while federation carries on. Treat enabling federation as a one-way
decision.

**The SPIRE server is a singleton.** A validation rule requires `metadata.name` to be `cluster`, so
a second `SpireServer` resource is rejected at admission. Running more than one SPIRE server is
therefore not reachable by creating extra resources either. All five operand resources are
singletons in the same way.

### Fields the API refuses to change

Every rule below is enforced by the custom resource definitions. **Changing** `trustDomain`,
`clusterName` or `bundleConfigMap` after the first deployment is rejected and the policy reports
NonCompliant. The other fields belong to the `SpireServer`, which the policy deletes and recreates to
apply the change.

**Removing** a key behaves differently, and quietly. These manifests use `complianceType: musthave`,
which merges: when a key disappears from values the template stops emitting the field, and nothing
removes it from the resource. The setting stays in effect and the policy stays Compliant. Deleting
`config.ztwim.federation` does not turn federation off, it only stops AutoShift managing it. To
actually remove a setting, edit the resource directly, and expect the validation rules above to
refuse if the field is one of the immutable ones.

| Setting | Rule |
|---|---|
| `config.ztwim.trustDomain` | immutable |
| `config.ztwim.clusterName` | immutable |
| `config.ztwim.bundleConfigMap` | immutable |
| `config.ztwim.persistence.size`, `.accessMode`, `.storageClass` | immutable; the policy recreates the `SpireServer` |
| `config.ztwim.federation` | cannot be removed once set |
| `config.ztwim.federation.bundleEndpoint.profile` | immutable once set; the policy recreates the `SpireServer` |
| `config.ztwim.federation.bundleEndpoint.httpsWeb` | cannot switch between `acme` and `servingCert` |

Three further rules reject a resource outright rather than on change: `upstreamAuthority` accepts
exactly one of `certManager` or `vault`; a `federatesWith` entry that sets the `https_spiffe` profile
requires `endpointSpiffeId`; and `agent.workloadAttestorVerification: hostCert` requires both
`hostCertBasePath` and `hostCertFileName`.

**PostgreSQL is the supported production datastore.** Red Hat added it in 1.0.0 for production
persistence, so `config.ztwim.datastore.databaseType: postgres` is on supported ground, unlike
multiple replicas. Note the connection string is a plain field with no secret reference, so the
password is readable on the resource; client certificate authentication would avoid that but the
operator mounts `tlsSecretName` world-readable at mode 0644, which the PostgreSQL driver rejects.

**The datastore defaults to SQLite.** That is a single replica backed by one volume, which is
appropriate for most clusters but is not highly available. The CRD also accepts `postgres` and
`mysql`. Note that `connectionString` is a literal string with no secret reference, so a connection
string carrying a password must not be committed to a values file. For PostgreSQL, keep the
password in a Secret and let the policy assemble the string. The policy does not assemble one for
`mysql`: without an explicit `connectionString`, `policy-ztwim-datastore-creds` reports NonCompliant and
SPIRE is not deployed.

## Scheduling and resources

Every operand accepts `resources`, `tolerations` and `nodeSelector`. Top-level `config.ztwim` keys
apply to the SPIRE server; each operand sub-map (`agent`, `csiDriver`, `oidcDiscoveryProvider`)
overrides for itself.

Two defaults are deliberate and worth knowing about.

**The agent and CSI driver DaemonSets tolerate every taint.** A workload can be scheduled onto any
node that admits workloads, and if the agent and the CSI driver are not on that node the workload
cannot obtain an SVID. There is no error in that case: the Workload API socket is simply absent.
Because AutoShift's own `infra-nodes` and `storage-nodes` policies taint most nodes, anything
narrower leaves SPIRE covering a fraction of the cluster. This is the same posture the container
network interface and CSI DaemonSets take. To narrow it, set an explicit list; setting an explicit
empty list clears the default rather than restoring it.

**Requests are set, limits are not.** Requests are what lift the pods out of `BestEffort`, where
the kubelet evicts the trust domain's CA ahead of almost anything else. A CPU limit on a signing
service only buys throttling. Add limits through `config.ztwim.resources` if a quota requires them.

## Upgrades

On an ordinary cluster an upgrade is a channel or version change and needs nothing from this
section. On a **nested** cluster it does, because `CREATE_ONLY_MODE` changes what an upgrade means.

**Nested clusters pin themselves.** `upgradeApproval` is derived: any cluster with
`ztwim-nested-role` set resolves to `None`, so no InstallPlan is approved and the operator stays
where it is. Every other cluster keeps `Automatic`. Override with
`autoshift.io/ztwim-upgrade-approval`.

The reason is that in create-only mode the operator creates absent objects but never updates
existing ones. After an operator upgrade the SPIRE workloads keep running the previous release's
images indefinitely, and nothing reports it: the CSV is `Succeeded`, and the operand CRs still
report `Ready=True` with `All components are ready`. That status tracks readiness, not conformance.
AutoShift also owns hand-patched content inside the generated `server.conf`, written against a
particular release's shape.

**`policy-ztwim-operand-drift` is the check.** It compares each running container against the
`RELATED_IMAGE_*` environment on the installed operator, which is the source of truth for what each
operand should run. The violation message names each stale workload and container, for example
`Stale SPIRE operands: DaemonSet spire-agent (container spire-agent)`.

**Applying an operand change under create-only means deleting the workload.** That is the only
lever: the create path still runs. Clearing `CREATE_ONLY_MODE` instead does not work on a
GitOps-managed cluster, because `policy-ztwim-operator-install` restores it within seconds and
Argo CD reverts an attempt to inform that policy. A window would also hand `server.conf` back to the
operator while the enforcing policies re-apply their patches, with no defined end to the fight.

Set `autoshift.io/ztwim-operand-reconcile: 'true'` to have AutoShift delete drifted operands so the
operator recreates them, or delete them by hand:

```bash
oc delete daemonset spire-agent -n zero-trust-workload-identity-manager
```

On a nested **hub**, recreating the `spire-server` StatefulSet costs two restarts: the recreated
StatefulSet lacks the per-spoke kubeconfig volumes that `psat-clusters.yaml` owns, and that policy
re-applies them on its next evaluation. SPIRE is down across both. This is why the reconcile is
opt-in.

### Upgrade sequence for a nested cluster

1. Confirm `policy-ztwim-operand-drift` is Compliant, so you start from a known state.
2. Move `autoshift.io/ztwim-version` and `ztwim-channel` to the target release in the values file.
3. Set `autoshift.io/ztwim-upgrade-approval: 'Automatic'` for the upgrade, and let the operator roll.
4. `policy-ztwim-operand-drift` goes NonCompliant, naming each stale operand. Expected.
5. Set `autoshift.io/ztwim-operand-reconcile: 'true'`. The operands are recreated at the new images.
6. Confirm `policy-ztwim-nested-spoke-chained` returns to Compliant, then set both labels back.

Step 6 matters: a `server.conf` shape change between releases breaks the nested patches, and the
chained check is what catches it.

## Nested SPIRE

A hub SPIRE server signs the spoke's intermediate CA, so both clusters chain to one root. Enable it
with `autoshift.io/ztwim-nested-role` set to `hub` on the signing cluster and `spoke` on each signed
cluster, and, if you do not use the default trust domain, set it on the hub:

```yaml
config:
  ztwim:
    trustDomain: 'spire.example.com'
```

A spoke inherits the hub's `trustDomain`. If you set it on the spoke as well, it must be the **same
literal**. The spoke's upstream-authority plugin derives the expected upstream server ID from its own
trust domain, so a mismatch fails the TLS handshake with `unexpected ID`. It is a fleet-wide choice, and
changing it later is destructive.

The hub endpoint needs no configuration. The spoke-side policy runs hub templates, which resolve
against the hub, so it reads the `spire-server-grpc` Route directly off the hub cluster and follows
it if the host ever changes. Set `nested.hubEndpoint` only to override that, for an external load
balancer in front of the hub. Both the upstream agent and the upstream-authority plugin use it, and
the plugin dials it on port 443.

No external secret store is involved. The spoke's TokenReview credential comes from the hub's
`ManagedServiceAccount` add-on, and the hub assembles the kubeconfig from state it already holds.
The hub trust bundle is public CA material, delivered by a hub template.

### Federating a mesh instead of nesting

Nesting puts every cluster in one trust domain beneath a single certificate authority, and each tier
adds an intermediate that every mutual TLS handshake verifies. Federation keeps each cluster's own
authority and exchanges trust bundles instead, so chains stay one certificate deep everywhere and
none of the create-only machinery is needed.

The step that usually makes federation awkward is knowing who the peers are and where their bundle
endpoints live, which is normally a manual exchange between cluster owners. Setting
`autoshift.io/ztwim-federation-mesh` to the same value on a set of clusters has AutoShift do it: the
cluster running Red Hat Advanced Cluster Management publishes each member's bundle, trust domain and
federation endpoint as `ManagedClusterView` resources, and each member reads its peers' views and
writes a `ClusterFederatedTrustDomain` for each peer domain. SPIRE then fetches the bundle from the
endpoint and keeps it current on its own.

AutoShift seeds `trustDomainBundle`, because the default profile needs it. Under `https_spiffe` a
member authenticates its peer by the SPIFFE SVID that peer presents, so it must already hold the
peer's bundle before it can complete the first fetch. The field takes a SPIFFE bundle in JWKS form
rather than the PEM held in the `spire-bundle` ConfigMap that SPIRE itself maintains, and nothing in a policy
template can convert between them, so each member runs a small CronJob that republishes its own
bundle as JWKS into a `ztwim-bundle-jwks` ConfigMap. The mesh policy reads that through a
`ManagedClusterView` and writes it into each peer's resource.

Setting the field to PEM is worse than leaving it off: the API server accepts it, the resource keeps
an empty status, the policy reports Compliant, and the controller manager silently drops the
relationship with `Ignoring invalid ClusterFederatedTrustDomain` in its log.

The mesh supports only `https_spiffe`, and it creates a relationship only for a peer whose JWKS exists.
Do not turn off the CronJob on a mesh member with `config.ztwim.federation.publishBundleJwks: 'false'`
unless you maintain that ConfigMap by hand. To federate over `https_web`, which needs no seed, define
the peers yourself in `config.ztwim.federatedTrustDomains`. See
[Workload identity topology](../../../docs/workload-identity-topology.md) for why the conversion runs
locally rather than fetching the endpoint.

Members federate only within their group, so the number of relationships follows the group rather
than the fleet. Federation is not transitive, which makes that the right shape: a mesh is exactly
the set of clusters that must authenticate one another.

A member holds one `ClusterFederatedTrustDomain` per peer **trust domain**, not per peer cluster,
named for the domain. Clusters and domains are not one to one: a nested hub and its spokes are a
single domain across several clusters, so a mesh containing such a pair would otherwise produce two
resources naming the same domain and differing only in whose endpoint they point at. The first peer
to report a domain supplies the endpoint for it. Peers sharing the member's own domain are left out
altogether, which is why a nested pair inside a mesh federates outward and not with itself.

Which peer supplies the endpoint follows the cluster list order, and AutoShift cannot tell a serving
endpoint from a dead one: the endpoint is a Route, and the Route exists whether or not the server
behind it has a federation block. Any healthy endpoint in a domain serves the same bundle, so the
choice only matters when one of them is not serving. Enable federation on every cluster in a shared
trust domain rather than on one of them.

Every member needs `config.ztwim.federation.bundleEndpoint` set, which is what makes the Operator
publish the endpoint peers fetch from. Note that enabling federation on a cluster already running
in create-only mode for nesting does not take effect until its operands are recreated, because the
Operator cannot rewrite the generated configuration while that mode is on.

**Under `https_web`, which the mesh does not manage, each peer's ingress wildcard certificate has to be one its peers trust.**
AutoShift publishes the bundle endpoint on a Route under `*.apps.<baseDomain>`, and `https_web`
authenticates that endpoint with ordinary web public key infrastructure. A stock Red Hat OpenShift
cluster signs its ingress wildcard with a per-cluster self-signed authority, which a peer rejects.
Set `config.certManager.ingressCert` with a real issuer on every peer, or federate
clusters whose ingress already carries a publicly issued wildcard. The backend certificate is not
part of this: the Route re-encrypts, so only what the router presents has to be trusted.

The default profile avoids that requirement entirely. `https_spiffe` authenticates the endpoint by
its SVID rather than by a web certificate, so the Route is passthrough and no certificate authority
outside SPIFFE is involved on either side. That is what makes the mesh work on a stock cluster and
in a disconnected environment with its own authority.

**No policy can tell you the bundle actually transferred.** `ClusterFederatedTrustDomain` carries no
status, so a relationship that SPIRE accepted but cannot fetch looks identical to a working one from
Kubernetes. The inform policy checks that the resource exists, which is as far as it can see. Verify
the transfer in the server log:

```bash
oc logs -n zero-trust-workload-identity-manager spire-server-0 -c spire-server | grep bundle_client
# "Trust domain is now managed"  -> the relationship was accepted
# "Bundle refreshed"             -> the fetch itself succeeded; wait for a SECOND one, which
#                                   confirms the client is on its normal cycle
# "certificate contains no URI SAN"          -> https_spiffe against a terminating Route
# "certificate signed by unknown authority"  -> https_web, peer's ingress certificate not trusted

oc logs -n zero-trust-workload-identity-manager spire-server-0 -c spire-controller-manager \
  | grep "Ignoring invalid"
# any output here means a trust domain was dropped before SPIRE ever saw it
```

### How many spokes a hub carries

Every spoke costs the hub one `ManagedServiceAccount`, one key in the `spoke-kubeconfigs` Secret,
and two `ClusterStaticEntry` resources. The pod specification does not grow: all spoke kubeconfigs
share one Secret, mounted once at `/run/spire/spoke-kubeconfigs`, where each key becomes a file.

The limit is therefore the Secret, not the pod. Kubernetes caps a Secret at 1048576 bytes of
decoded data, so:

```
spokes per hub  =  1048576 / bytes per kubeconfig
```

**Do not treat that as a fixed number.** A kubeconfig is dominated by the spoke's API server CA
bundle, which varies widely between environments. On a default Red Hat OpenShift cluster the
measured split is 15356 bytes of certificate authority data against 1335 bytes of token and 351
bytes of everything else, giving 17042 bytes and around 60 spokes. Append a corporate certificate
chain and the same hub carries closer to 35. Replace the per-cluster bundles with one shared root
referenced by path instead of inlined, and it rises into the hundreds.

**The largest lever is `config.ztwim.nested.apiCaSecret`.** Certificate authority data is about
15KB of the 17KB a kubeconfig costs. Naming a Secret on the hub that holds the authority signing the
fleet's API server certificates lets every kubeconfig reference that one mounted file by path
instead of carrying a copy, which drops the per-spoke cost to a measured 1710 bytes and takes a hub
from about sixty spokes to roughly 600.

It requires the fleet to share that authority. Stock Red Hat OpenShift does not: each cluster signs
its own API certificate with a per-cluster signer. Replacing the API serving certificate from one
common issuer makes it true, which the `cert-manager` policy in this repository can do.

**That shared signer is a shared liability**, and the trade is worth making deliberately. The hub
validates every spoke's `k8s_psat` token against this one authority, so whoever holds it can present
a certificate for any cluster's API endpoint and pass `TokenReview` as that cluster. With
per-cluster signers the same compromise reaches exactly one spoke. The blast radius moves from one
cluster to the fleet, in exchange for the ceiling moving from 60 spokes to 600.

Two things make the trade smaller than it first sounds. The option exists only under nesting, where
the fleet has already accepted a single authority for workload identity, so it adds a second shared
authority rather than the first. And an API serving certificate is a narrower grant than the SPIRE
root: it lets an attacker impersonate an API server, not mint workload identities directly.

Two operational costs come with it. The hub reads one mounted file, so a wrong or stale copy fails
every spoke at once rather than one. And rotating that authority becomes a coordinated fleet-wide
event, where per-cluster signers rotate independently.

Worth knowing even without it: of the seven certificates in a default bundle, only the one that
signed the API endpoint takes part in verification. The rest cover localhost, the service network,
recovery and ingress, and travel in every kubeconfig for nothing.

Measure it for a real fleet rather than assuming:

```bash
oc get secret spoke-kubeconfigs -n zero-trust-workload-identity-manager \
  -o jsonpath='{.data}' | wc -c
```

The output counts base64 text, and the 1048576 byte limit applies to the decoded data. Multiply the
result by 3/4, divide it by the number of spokes, then divide 1048576 by that per-spoke share.

Two further limits arrive before any hardware does:

* The SPIRE server reads `server.conf` only at startup, so onboarding a spoke restarts it. The pod
  template carries the ConfigMap resource version to make that restart happen exactly when the
  configuration changes, and not on a token rotation. During the restart no spoke can renew its
  intermediate CA.
* The datastore defaults to SQLite, a single writer, and the server cannot run more than one replica.

For a fleet larger than one hub can carry, shard into regional hubs rather than widening a single
one. Nesting is a tree and nothing requires it to be two levels deep.

Set `autoshift.io/ztwim-nested-role` to `both` on the middle tier. A regional hub is then a nested
spoke of the hub-of-hubs and a nested hub to its own spokes, squaring whatever one hub carries.

> [!IMPORTANT]
> The root does not enroll a `both` cluster automatically. Its hub-side templates select only clusters
> whose `ztwim-nested-role` is `spoke`, so the root creates no kubeconfig, `k8s_psat` entry or downstream
> entry for the middle tier.

Both manifest sets are placed by the **hub-of-hubs** instance, because a regional hub is not managed
by its own Red Hat Advanced Cluster Management and cannot place policies on itself. One label has to
select both, which is what `both` is for.

The templates need no change for this, and the reason is worth understanding before altering them:

* The **spoke-side** manifests use hub templates. Those resolve against whichever cluster placed the
  policy, so on a regional hub they read the hub-of-hubs and it correctly dials the root.
* The **hub-side** manifests enumerate clusters with spoke templates, evaluated locally on the
  regional hub, where its own Red Hat Advanced Cluster Management can see its spokes. The
  hub-of-hubs cannot see those spokes at all, so a hub template would find nothing and, because an
  empty render is compliant, would report success while doing nothing.

### The one manual step

SPIRE caches its CA in the datastore. A spoke that has already minted a self-signed root keeps it
even after the upstream authority is configured, so the volume must be cleared once, by an
operator, on the spoke:

```bash
oc scale sts spire-server -n zero-trust-workload-identity-manager --replicas=0
oc delete pvc spire-data-spire-server-0 -n zero-trust-workload-identity-manager
oc scale sts spire-server -n zero-trust-workload-identity-manager --replicas=1
```

Do this only after `policy-ztwim-nested-hub`, `policy-ztwim-nested-spoke` and
`policy-ztwim-nested-spoke-effective` report Compliant. `policy-ztwim-nested-spoke-chained` stays
NonCompliant until the datastore is cleared. Setting
`autoshift.io/ztwim-nested-auto-reset` to `'true'` has a policy do it instead, once the spoke's
configuration is correct and its server is ready. If the chain can never form, that policy clears the
datastore again after every restart, so leave it off unless the fleet is too large to do this by hand.

### Why there are three inform checks

An enforcing policy that renders **no** object templates reports **Compliant**; the governance framework's own status message says it
*"contains no object templates to check, and thus has no violations"*. The nested manifests guard
their output on inputs being present, so an unresolved image makes a
policy render nothing and report Compliant while doing nothing at all.

The three inform policies exist because an enforcing policy's own status is therefore not evidence
that it did anything:

| Check | Catches |
|---|---|
| `nested-hub-effective` | hub-side policies rendered nothing |
| `nested-spoke-effective` | spoke-side policies rendered nothing |
| `nested-spoke-chained` | everything rendered and the chain still did not form |

The third is the important one. A trust domain that differs between hub and spoke, an upstream
authority patch that did not apply, or a datastore PVC that was never cleared all produce a spoke
that looks entirely healthy and is not chained to anything.

They detect; they do not gate. None is a dependency of an enforcing policy, because the effect they
assert cannot exist until the enforcer has run.

> **Hub-of-hubs caveat.** `nested-spoke-chained` compares the spoke against the hub that
> **propagates the policy**. In a stacked topology where the nested hub is not the propagating hub,
> its hub template resolves against the wrong cluster and the result is misleading. The trust bundle
> delivery has the same constraint, so this is not new, but do not rely on the check there.

### Confirming the chain

The spoke's trust bundle becomes byte-identical to the hub's root once nesting takes effect:

```bash
# on the hub
oc get cm spire-bundle -n zero-trust-workload-identity-manager -o jsonpath='{.data.bundle\.crt}' | sha256sum
# on the spoke; same digest means the spoke trusts the hub root
```

On the hub, the spoke's agent is listed in `spire-server agent list` as
`spiffe://<trust-domain>/spire/agent/k8s_psat/<spoke>/<uid>`, and
`spire-server entry show -downstream` lists the spoke's server entry with `Downstream: true`.

## Supportability

Red Hat publishes capability annotations on the operator bundle. These are the values on
`zero-trust-workload-identity-manager.v1.1.1`.

| Capability | Declared | What it means here |
|---|---|---|
| `fips-compliant` | **true** | Supported on a FIPS-enabled cluster. |
| `proxy-aware` | true | Honours the cluster egress proxy. |
| `csi` | true | Ships the SPIFFE CSI driver. |
| `disconnected` | **false** | Not declared air-gap capable. See below. |
| `tls-profiles` | **false** | Does **not** honour the cluster `TLSSecurityProfile`. |

### FIPS

The operator is built with the Red Hat FIPS Go toolchain
(`GOEXPERIMENT=strictfipsruntime`, `-tags=strictfipsruntime,openssl`), so crypto runs through the
RHEL OpenSSL FIPS module rather than the Go standard library, and the container base is RHEL 9.

The CRD also constrains key selection to FIPS-approved algorithms. Both `caKeyType` and
`jwtKeyType` accept only `rsa-2048`, `rsa-4096`, `ec-p256` and `ec-p384`. Upstream SPIRE also
offers `ed25519`, which is not FIPS-approved and is deliberately absent, so no value of
`config.ztwim` can select a non-approved algorithm. The `autoshift-ca` issuer uses ECDSA P-384, so
chaining SPIRE under it stays consistent.

### Disconnected

The `disconnected: false` annotation means Red Hat has not declared or tested air-gapped support.
It does **not** indicate missing image metadata: every image this operator runs is digest-pinned
under `registry.redhat.io`, and the full set is discoverable for mirroring: seven CSV
`relatedImages` entries plus the operator's own image from the CSV deployment specification, which
together cover every image the operator runs.

This policy still applies the standard AutoShift disconnected source rule: with
`autoshift.io/disconnected-mirror: 'true'` the catalog source becomes
`<source>-<mirror-catalog-suffix>`. Mirroring works mechanically, but treat a disconnected
deployment as unsupported by Red Hat until that annotation changes.

### TLS profiles

Because `tls-profiles` is false, the cluster-wide `TLSSecurityProfile` does not propagate to SPIRE
endpoints. A hardened deployment cannot centrally enforce cipher suites on them, so do not assume
cluster TLS policy covers this component.

## Remove it

AutoShift has no uninstall path for SPIRE: setting `autoshift.io/ztwim` to `'false'` stops the
policies but leaves everything they created. To remove SPIRE from a cluster, do it in this order:

1. Set `autoshift.io/ztwim` to `'false'` in the values files, so no policy recreates what you delete.
2. Delete the `ZeroTrustWorkloadIdentityManager` named `cluster`. Every operand resource is owned by
   it, so the server, agents, CSI driver and OIDC discovery provider go with it.
3. Wait until no pods remain in `zero-trust-workload-identity-manager`.
4. Delete the `Subscription` and the `ClusterServiceVersion`, then the namespace.

Order matters at step 3. Deleting the namespace while the operands are still running removes the
SPIFFE CSI driver before the pods that mount its volumes. Those pods cannot unmount, and the
namespace stays in `Terminating` until they are force-deleted.

On a nested spoke, also delete what the nested policies created outside the namespace: the
`spire-agent-upstream` `SecurityContextConstraints`, `ClusterRole` and `ClusterRoleBinding`, the
`ztwim-tokenreview-*` `ClusterRole` and `ClusterRoleBindings`, and the `upstream.csi.spiffe.io`
`CSIDriver`. On a nested hub, delete the `ztwim-tokenreview` `ManagedServiceAccount` in each spoke's
namespace.

The CRDs stay, as do the `ClusterRoles` OLM generated for them.

## Verify

```bash
oc get zerotrustworkloadidentitymanager,spireserver,spireagent cluster
oc get pods -n zero-trust-workload-identity-manager

# Confirm how the CA is rooted
oc logs spire-server-0 -c spire-server -n zero-trust-workload-identity-manager \
  | grep "X509 CA activated"
# self_signed=true          -> no upstreamAuthority configured
# self_signed=false + id    -> chained under cert-manager or Vault

# Registered agents, one per node
oc exec spire-server-0 -c spire-server -n zero-trust-workload-identity-manager \
  -- /spire-server agent list
```

To hand an identity to a workload, mount the CSI volume:

```yaml
volumes:
  - name: spiffe-workload-api
    csi:
      driver: csi.spiffe.io
      readOnly: true
```

## Validate changes

```bash
cd tools && go test -tags integration -count=1 ./internal/resolver/...
```
