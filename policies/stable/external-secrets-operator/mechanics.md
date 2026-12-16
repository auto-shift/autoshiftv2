# Mechanics

The recurring mechanisms this policy set is built from — *how* things work, independent of any
one configuration. Operational how-tos live in the [README](README.md); the full key-by-key
variable tables live in [config-reference.md](config-reference.md); the per-PolicySet /
per-policy / per-ConfigurationPolicy ownership map is
[responsibilities.md](responsibilities.md); diagnosis is
[troubleshooting.md](troubleshooting.md); first-time setup is
[quickstart.md](quickstart.md).

## Policy inventory

*One-line view. The full map — per ConfigurationPolicy, with render gates and placement
detail — is [responsibilities.md](responsibilities.md#per-file-breakdown).*

| Policy | PolicySet | Runs on | Job |
|---|---|---|---|
| `policy-eso-install` | `policyset-eso-install` | all placed clusters | Operator Subscription/OperatorGroup + the `ExternalSecretsConfig` CR (the operator deploys no pods until that CR exists). CR spec = chart defaults ← chart overlay ← per-cluster `config.eso.externalSecretsConfig` overlay (deep merge, later wins) — e.g. the `controllerConfig.networkPolicies` egress allows required for non-:6443 providers. |
| `policy-eso-secret-stores` | `policyset-eso-secret-stores` | all placed clusters | User-defined `SecretStore`/`ClusterSecretStore` objects from `config.eso.secretStores`, plus the spoke-side auth `ExternalSecret`s and delivered-CA ConfigMaps. |
| `policy-eso-hub-secrets` | `policyset-eso-hub-secrets` | hubs only | Materializes external-origin store credentials **onto the hub** (hop 1 of the two-hop transport). |
| `policy-eso-cert-auth-rbac` | `policyset-eso-secret-stores` | all placed clusters | RBAC granting a store's client-cert CN Secret access (`certAuthRBAC`). |
| `policy-eso-secret-reader` | `policyset-eso-secret-reader` | all placed clusters | Read-only ServiceAccount other AutoShift components use to consume ESO-provisioned Secrets. |
| `policy-eso-boot-prereqs` | `policyset-eso-boot-hub` | hubs | Hub-side RBAC the hub-template ServiceAccount needs (config-driven grant list). |
| `policy-eso-boot-readiness-hub` / `-spoke` | `policyset-eso-boot-hub` / `-spoke` | hubs / spokes | Precursor gates — assert cert-manager/issuer/serving-cert health before the active boot policies may run. |
| `policy-eso-boot-clientca-self` (+ `-self-wire`) | `policyset-eso-boot-hub` | hubs | selfSigned mode: mint the bootstrap CA, per-cluster client certs, reader RBAC; wire `APIServer.spec.clientCA`. |
| `policy-eso-boot-clientca-ext` | `policyset-eso-boot-hub` | hubs | External modes: materialize the external CA bundle into the clientCA ConfigMap + reader RBAC (no minting). |
| `policy-eso-boot-serving-ca` | `policyset-eso-boot-hub` | hubs | Discover the hub apiserver's serving CA and stash it in owning-namespaces and `sharedNamespace` (`eso-shared` by default). |
| `policy-eso-boot-store` | `policyset-eso-boot-spoke` | hubs + spokes | Copy the client cert + serving CA to the cluster and build the bootstrap `ClusterSecretStore`, plus `<storePrefix>-writeback` when this cluster has `config.eso.pushSecrets` and `writebackNamespace` is set. |
| `policy-eso-boot-issuer-advisory` | `policyset-eso-boot-spoke` | hubs + spokes | Advisory only: NonCompliant when `externalCA` mode mints the client cert through a `ClusterIssuer`. No policy depends on it. |
| `policy-eso-cluster-secrets` | `policyset-eso-secret-stores` | all placed clusters | `config.eso.secrets` on the landing cluster. |
| `policy-eso-cluster-push-secrets` | `policyset-eso-secret-stores` | all placed clusters | `config.eso.pushSecrets` on the landing cluster. Children and site hubs target `hub-bootstrap-writeback`; the global hub targets Vault. |

Placement is defined once per PolicySet in `policy-generator-config.yaml`. Each `policySets`
entry lists its policies and a `placement.placementPath` that names a Placement file at the
directory root. Policies that share intent and placement belong to the same entry. Hub-only
groups use a Placement that requires `autoshift.io/cluster-type: hub`. Manifests under
`manifests/` carry no Placement or PlacementBinding.
Every Policy also carries a `policy.open-cluster-management.io/description` annotation, and
each PolicySet a `spec.description`, so both surfaces are self-describing in the ACM console.

---

## 1. Two-layer templating: derive on the hub, act at runtime

ACM policies pass through **two** template evaluations:

1. **Hub templates** (`{{hub … hub}}`) — resolved by the policy propagator **on the hub, once
   per target cluster**, as a ServiceAccount (`autoshift-policy-service-account`).
2. **Runtime templates** (`{{ … }}`) — resolved by the config-policy-controller **on the
   cluster the policy landed on**, as cluster-admin.

This chart follows one hard rule: **hub templates only derive configuration; every lookup and
action is runtime.** Each cluster's merged AutoShift values are delivered as a
`<cluster>.rendered-config` ConfigMap in the policy namespace; hub templates read it, compute
per-cluster decisions (mode, toggles, store lists, names), and bridge them into the runtime
layer as literals. The runtime layer then does all `lookup`s and object emission on the target
cluster.

```mermaid
flowchart LR
  V[values files<br/>clusterset + cluster] -->|AutoShift resolver| RC["&lt;cluster&gt;.rendered-config<br/>ConfigMap (policy ns)"]
  RC -->|"hub templates: dig config,<br/>derive decisions only"| P[per-cluster resolved Policy]
  P -->|propagated to cluster| R["runtime templates:<br/>lookups + object emission<br/>(local config-policy-controller)"]
  R --> O[applied objects]
```

Why it matters here:

- **Least privilege** — the propagator SA never needs to read `openshift-config`, the
  `APIServer` object, or Secrets; only the policy namespace (plus whatever
  `policy-eso-boot-prereqs` explicitly grants, e.g. Policy status for the readiness gates).
- **Intermediate-hub correctness** — a runtime `lookup` resolves against the cluster the
  policy actually landed on. A hub-side lookup would always resolve against the top-level
  propagating hub, which is wrong for a managed hub in a hub→managed-hub→spoke topology.
- **Per-cluster branching** — because decisions are hub-derived per cluster, one cluster can
  sit in `debugRender` while its neighbors apply live, from the same chart render.

Corollary: **templates never render Secret data.** A hub-template Secret lookup would
serialize plain text into the resolved policy envelope (visible in the hub console/etcd).
Secret material moves only via ACM's `fromSecret`/`copySecretData` (encrypted in the
envelope) or — for everything in this chart's store machinery — via ESO itself (§4). The one
sanctioned exception: a **runtime** lookup used purely for existence/key checks (the native
seed verification in `policy-eso-hub-secrets`), which renders booleans and names, never
values.

### Multi-hop topology contract (global hub → spoke-hub → leaf)

"Hub templates" resolve on the **immediate propagator** — whichever hub's ACM holds the root
Policy — not on some fixed global hub. The AutoShift `cluster-labels` /
`cluster-config-maps` policies are themselves hub-placed runtime policies that materialize,
**on every hub**, the ManagedCluster labels and `<cluster>.rendered-config` ConfigMaps for
that hub's own clusters. That yields the general architecture rule this chart follows:

> **Anything that must materialize hub objects consumed by other policies does RUNTIME
> lookups for its materialization inputs.** Then every resource a policy's naive hub-template
> lookup expects is created locally by another policy, regardless of whether the hub is
> self-managed or itself managed by another hub — the policy contract is identical at every
> level of the tree.

Locality of every hub-template input in this chart, on an arbitrary propagating hub:

| Hub-layer input | Read by | Guaranteed local by |
|---|---|---|
| `<cluster>.rendered-config` CM | all store/boot policies | `policy-cluster-configs` (runtime, hub-placed) |
| `$PREFIX-hub-ca` CM | boot-store | `policy-eso-boot-serving-ca` (runtime, lands on each hub) |
| `$PREFIX-client-<cluster>` Secret | boot-store | `policy-eso-boot-clientca-self` (runtime — each hub mints for **its own** ManagedClusters) |
| cert-manager Policy status | readiness gates | each hub carrying the root policy set |
| `apiserverurl` ClusterClaim (`deriveHubUrl`) | boot-store | intrinsic — resolves the **immediate** hub, which is exactly the hub that minted this cluster's cert; prefer it over a static `hubServer` in multi-hop |
| `caSource` CA bundle CM | secret-stores | **operator-provided** — must exist on the immediate propagator of that store's cluster |

Credential materialization (`policy-eso-hub-secrets`, §4) is likewise hub-placed + runtime:
each hub sweeps **its own** clusters' rendered-configs and materializes their credentials in
its own owning namespaces — self-managed hubs and spoke-hubs behave identically.

---

## 2. The bootstrap store — cluster→cluster secret transport

The foundational transport: make hub Secrets reachable from every spoke **through ESO**,
before any user store exists. The hub is stood up as a `kubernetes`-provider
`ClusterSecretStore` on each spoke, so the spoke's ESO reads native Secrets straight off the
hub apiserver over mTLS. The only Secret ever *copied* across clusters is the client cert the
store authenticates with.

Three policies cooperate (selfSigned mode shown):

```mermaid
sequenceDiagram
    participant CM as cert-manager (hub)
    participant CA as clientca-self (hub)
    participant SCA as serving-ca (hub)
    participant NS as policy namespace (hub)
    participant BS as boot-store (spoke)
    participant ESO as spoke ESO

    CA->>CM: mint bootstrap CA + issuers
    CA->>NS: per-ManagedCluster client Certificate<br/>CN prefix.cluster.baseDomain
    CA->>NS: reader Role + per-cluster RoleBinding (CN → read Secrets)
    CA->>CA: wire CA into APIServer.spec.clientCA (additive)
    SCA->>SCA: discover serving CA<br/>(named cert for apiserver host, else operator CA)
    SCA->>NS: stash serving CA ConfigMap (prefix-hub-ca)
    BS->>NS: copy own client cert + serving CA (hub templates,<br/>policy-namespace reads only)
    BS->>ESO: create ClusterSecretStore (cert auth → hubServer,<br/>remoteNamespace = policy ns)
    ESO->>NS: consumer ExternalSecrets read hub Secrets over mTLS
```

Key mechanics:

- **Store-only contract.** The bootstrap provisions the store and its auth — never
  application `ExternalSecret`s. Every consumer creates its own `ExternalSecret` against the
  store (`storeName`, default `hub-bootstrap`), so consumers own their Secrets.
- **Per-cluster identity, shared fan-out.** One client cert per owned `ManagedCluster`
  (unique CN, so hub audit logs attribute reads to a cluster). Children share a broad Role
  on `eso-shared`. Policy-namespace grants are per-cluster `resourceNames` and only when
  names are declared.
- **Ownership by label.** The mint loop keeps only `ManagedCluster`s whose
  `autoshift.io/owning-namespace` label equals this policy namespace (set by the
  cluster-labels policy). Multiple AutoShift deployments share a hub safely.
- **Serving-CA discovery runs on the hub itself** because `openshift-config` and `APIServer`
  are not hub-template-readable. It stashes the result in the policy namespace, so the copy
  policy's hub templates only ever read the policy namespace.
- **Cross-cluster ordering by retry.** ACM `dependencies` are same-cluster only, so the spoke
  store policy simply stays NonCompliant until the hub has minted its cert and RBAC — no
  manual sequencing.
- **Rotation is continuous.** cert-manager rotates the client cert, the serving-ca policy
  re-resolves the serving CA, and the copy policy re-copies both every evaluation.
- **Write-back is a second store, not a second identity.** When **this cluster** has
  `config.eso.pushSecrets` and `writebackNamespace` is set (default `eso-writeback`), the
  same client cert and hub URL back `<storePrefix>-writeback` with `remoteNamespace` equal
  to that namespace. Pull stays on `hub-bootstrap` / `eso-shared`. Push uses the write-back
  store. No `pushSecrets` on this cluster, or empty `writebackNamespace`, disables the extra
  store (empty `writebackNamespace` also drops the namespace and write RBAC). See
  [§10](#10-push-back-spoke-to-parent-to-vault).

---

## 3. mTLS trust modes

Two independent trust chains meet at the spoke's store: **client identity** (spoke proves
itself to the hub) and **server trust** (spoke trusts the hub's serving cert). Server trust is
always the discovered serving CA (§2). The `mode` selects who mints the client cert and what
the hub `APIServer.spec.clientCA` trusts:

```mermaid
flowchart TB
  M{"config.eso.hubBootstrap.mode"}
  M -->|selfSigned| S["Hub mints self-signed CA (cert-manager)<br/>+ one client cert per cluster,<br/>copies cert to spoke.<br/>clientCA ← minted CA"]
  M -->|externalCA| E["SPOKE mints its own client cert via a<br/>user-provided (Cluster)Issuer chained to a<br/>shared external CA — key never leaves the spoke.<br/>clientCA ← external CA bundle"]
  M -->|externalCAReuseServingCert| R["Spoke REUSES its apiserver serving cert+key<br/>as the client cert (no minting).<br/>clientCA ← external CA bundle.<br/>⚠ replicates the apiserver private key<br/>into the ESO namespace"]
  S --> CNS["CN = &lt;certCNPrefix&gt;.&lt;managedClusterName&gt;.&lt;baseDomain&gt;<br/>segment = the hub's OCM name for the cluster<br/>(hub owns the signer → its name IS the identity;<br/>unique per hub, so two clusters DNS-named alike stay distinct)"]
  E --> CNE["CN = &lt;certCNPrefix&gt;.&lt;dnsName&gt;.&lt;baseDomain&gt;<br/>segment = apiserver host minus the leading api. label<br/>(api.ocp.zone-a.example.com → ocp.zone-a.example.com;<br/>a trailing .&lt;baseDomain&gt; is stripped from the segment<br/>so the base domain never appears twice) —<br/>must satisfy the outside PKI and stay unambiguous<br/>under a CA shared across hubs"]
  CNS --> TR["cluster segment truncated to fit 63 chars<br/>(trailing . / - trimmed after the cut — never a double dot);<br/>collisions detected → loud failure"]
  CNE --> TR
  R --> ID["identity = the cluster's registered apiserver host<br/>(serving cert Subject CN must equal it;<br/>cert must carry clientAuth EKU)"]
```

- **Additive clientCA, single writer.** OpenShift *merges* a custom `clientCA` with the
  operator-managed client signers, so existing client auth keeps working — the cost is one
  kube-apiserver rollout when first set. But `APIServer.spec.clientCA` names exactly **one**
  ConfigMap cluster-wide: this feature claims it (stable name `<storePrefix>-client-ca`,
  idempotent across deployments), and one hub must agree on one mode.
- **Same CN derivation on hub and spoke.** In `externalCA` mode the spoke derives the CN
  segment from its own apiserver URL — the full host minus the leading `api.` label
  (`api.ocp.zone-a.example.com` → `ocp.zone-a.example.com`, via the
  `apiserverurl.openshift.io` ClusterClaim; the full remainder rather than just the first
  label, so clusters installed under the same DNS cluster name in different zones stay
  distinct; a trailing `.<baseDomain>` is stripped from the segment so the base domain never
  appears twice in the CN) — exactly as the hub derives the RBAC subject from the same claim
  on the ManagedCluster, so identity and authorization match without any cert crossing clusters.
  The segment is truncated to whatever CN budget remains after the prefix and `baseDomain`
  (trailing `.`/`-` trimmed after a mid-label cut); the untruncated name rides as a SAN. In
  `selfSigned` mode the segment is instead the **OCM ManagedCluster name** — the hub owns the
  signer, so the name it registered the cluster under is the identity; the spoke needs no
  derivation at all (its cert is minted on the hub and copied).
- **Emit-only-when-set cert fields.** cert-manager re-issues whenever the returned X.509
  drifts from the `Certificate` spec. External issuers (Venafi/TPP, ACME…) often override
  validity/usages/key type — a spec that insists on them causes a permanent re-issue loop
  (~1/min, and issuance-notification storms). So in the external modes the chart requests a
  *bare* cert (`dnsNames` + `issuerRef` only) and emits `duration`/`renewBefore`/`usages`/
  `privateKey` **only if explicitly configured**; in selfSigned mode (our own CA honors the
  spec) sensible defaults including the required `client auth` usage are applied.
  `clientIdentity.useDefaultCertValues: true|false` overrides that mode split, forcing the
  default set (720h / 480h / client-auth usages / RSA-2048) on or off in any mode;
  explicitly-set fields always win.

---

## 4. `authSecretConfig` — the two-hop credential transport

User stores usually authenticate with a static credential (Vault token, AppRole secret-id,
client cert…). That credential must exist on the spoke — but Secrets are never template-copied
(§1 corollary). Instead the credential rides ESO end-to-end, in two hops through the
bootstrap store:

```mermaid
sequenceDiagram
    participant EXT as external store (hub-reachable,<br/>e.g. root Vault store)
    participant HS as policy-eso-hub-secrets (hub)
    participant PNS as hub policy namespace
    participant SS as policy-eso-secret-stores (spoke)
    participant BOOT as bootstrap store
    participant TGT as target Secret (spoke)

    Note over HS: HOP 1 — only when sources.*.external is set
    HS->>EXT: ExternalSecret via external.storeRef<br/>(remoteRef key/property/version)
    EXT-->>PNS: hub Secret "hubSecretName"
    Note over PNS: native/seeded credentials just<br/>already sit here (no hop 1)
    Note over SS: HOP 2 — always
    SS->>BOOT: ExternalSecret (remoteRef.key = hubSecretName,<br/>refreshInterval)
    BOOT-->>TGT: target Secret — name/key/namespace read<br/>from the ref in the store's own spec
    TGT->>TGT: store authenticates with it<br/>(creationPolicy: Owner)
```

Mechanics that make it hands-off:

- **`spec` stays authoritative.** You write the store's `spec` exactly as ESO documents it,
  auth refs included. `authSecretConfig` never repeats the target Secret's name/key/namespace
  — the policy *introspects the ref in `spec`* and provisions what it points at.
- **`fromRef` tokens.** The chart-internal `internal.authRefPaths` table maps a token
  (`vaultToken`, `vaultAppRole`, `kubernetesCert`, …) to where that auth method keeps its
  `SecretKeySelector`s relative to `spec.provider.<provider>`. Adding a new auth method is a
  table edit, not a template change.
- **Keyed versus whole-Secret.** A source entry with `key:` maps one hub-Secret property to the
  ref's key; entries naming the same `hubSecretName` merge into one pull. An entry *without*
  `key` pulls the **whole** hub Secret (`dataFrom.extract`) — then every ref the token covers
  must target the same Secret.
- **Hub-side dedup across declarers.** `policy-eso-hub-secrets` collects every
  `external`-sourced credential across all clusters/stores that declare it, merges identical
  declarations into one hub ExternalSecret, and errors on conflicting ones (same hub Secret,
  different remoteRefs).
- **Deadlock guard.** The bootstrap store itself authenticates with the cert flow (§2), never
  through `authSecretConfig` — a store cannot be the transport for its own credential. The
  same rule applies to any root store: its own credential must be native (a manually seeded
  hub Secret), which is exactly the "root store" pattern — one seeded store on the hub feeds
  every other store's credentials.
- **Native seeds are verified — missing means *pending*, not error.** For sources without
  `external`, `policy-eso-hub-secrets` checks the declared Secret exists in the owning
  namespace (and carries the declared `key`) — existence and key names only, never values —
  and reports gaps under a separate `pending` key in its status ConfigMap. Pending keeps the
  gate NonCompliant (visibility) but has **no blast radius**: other credentials still
  materialize, stores are still created, the sweep still runs. That is the chaining contract:
  a store whose auth Secret is produced by *another store's* flow starts pending and clears
  once the upstream syncs, so successive evaluations start successive layers of stores.
  Names this policy itself materializes are exempt (their ExternalSecret Ready condition is
  the signal).
- **GC on prune.** Auth ExternalSecrets use `creationPolicy: Owner`, so pruning the
  ExternalSecret garbage-collects the credential Secret it created.

---

## 5. Readiness gates and ordering

The cert bootstrap can lock itself out: if the PKI is broken at the moment client certs
expire, every retry path needs cert auth that no longer works. The gates prevent that by
being **pure precursors** — they assert the plumbing is healthy and hold the active policies
back until it is:

- `policy-eso-boot-readiness-hub` / `-spoke` check (per mode) cert-manager operator health,
  issuer existence, serving-cert health. The five **active** cert boot policies
  (clientca-self, clientca-self-wire, clientca-ext, serving-ca, boot-store) list the gate in
  `spec.dependencies`, so they sit **Pending** — never half-run against dead infrastructure —
  and self-heal when the gate recovers.
- **Two trust levels** via `externalCertAuthority.autoshiftProvisioned`: `true` → the gate
  requires the AutoShift cert-manager Policy Compliant *for this cluster* and introspects the
  issuer/serving cert; `false` → the PKI is managed out-of-band, so the gate only verifies
  cert-manager is installed (CSV Succeeded) and trusts the rest.
- The gates need to read Policy status on the hub — that read permission is exactly what
  `policy-eso-boot-prereqs` grants (a generic, config-driven grant list for the hub-template
  ServiceAccount; the gates depend on it).
- Gates and non-cert policies are **never** suppressed by the diagnostics toggles (§7) — they
  are the part that must always tell the truth.

---

## 6. Failure surfacing — status ConfigMap + inform gate

*Reading these signals in practice: [troubleshooting.md §2](troubleshooting.md#2-signal-sources-where-truth-lives-in-the-order-to-consult-it).*

Template `fail` is never used: it aborts template processing and buries the real reason in a
truncated, hundreds-of-lines `template error` envelope. Instead every policy with
preconditions is split into two ConfigurationPolicies that surface problems **as data**:

```mermaid
flowchart LR
  W["report CP (enforce)<br/>does the real work,<br/>collects problems into a list"] -->|problems found| CMap["status ConfigMap &lt;name&gt;-status<br/>(open-cluster-management-agent-addon ns)<br/>policy / errorCount / errors"]
  W -->|healthy| DEL[deletes the ConfigMap<br/>self-clearing]
  CMap --> G["&lt;name&gt;-gate CP (inform)<br/>mustnothave the ConfigMap"]
  G -->|CM present| NC[Policy NonCompliant —<br/>message names the ConfigMap]
  G -->|CM absent| C[Compliant]
```

- The **gate** is the Policy's compliance signal, so `spec.dependencies` chains keep working
  unchanged. No custom Events — ACM already fires them on every compliance transition.
- The status CM can carry a second severity: **`pending`** (with `pendingCount`) — declared
  inputs that do not exist *yet* but are expected to converge (currently: native seeds,
  hub-secrets). Pending keeps the gate NonCompliant for visibility but callers never treat it
  as an error — no action skip, no sweep suspension.
- Error messages carry a `[hub]`/`[spoke]` prefix naming the **templating layer** that
  produced them (hub-template versus runtime resolution), not the cluster.
- **Two failure semantics**, matched to what the policy provisions:
  - *All-or-nothing* — policies minting one shared object (boot-store's store, the clientca
    policies' CA/clientCA): any precondition error blocks the whole action; a half-built
    shared object is incoherent.
  - *Per-store skip* — policies whose resources are independent per store/credential
    (secret-stores, cert-auth-rbac, hub-secrets): a broken entry is recorded and skipped,
    every other entry still provisions. NonCompliant then means "*some* store is broken",
    deliberately — one team's misconfiguration must not stop the others' workloads.
- `policy-eso-secret-stores` structures its status map by store then layer
  (`errors.<store>.[hub|spoke]`) so the broken store is a top-level key.

---

## 7. Diagnostics run modes

Two composable, per-cluster escape valves for the five active cert boot policies (gates and
non-cert policies always run). Each is decided at ACM propagation time from that cluster's
rendered config, so one cluster can dry-run while the fleet applies live:

- **`readinessOnly`** — the active policies render an empty object stream (Compliant no-op);
  only the readiness gates do real work. Use to prove preconditions green before standing the
  bootstrap up.
- **`debugRender`** — the policy applies nothing live and instead writes one
  `<configpolicy>-debug-render` ConfigMap containing the full object stream it *would* have
  applied — resolved on the target cluster (real lookups), with Secret-sourced data replaced
  by a source descriptor. Switching it off `mustnothave`-clears the preview.
- Both set → debug wins for output. Branch order inside every active policy:
  `if debug → preview` / `else → clear preview; if not readinessOnly → live objects`.

---

## 8. Cleanup — baked prune labels, label-driven sweeps, explicit teardown

The chart never relies on ACM `pruneObjectBehavior`; every removal is an explicit,
label-driven `mustnothave` sweep. The core problem: when a store entry is removed from
config, the sweep runs *after* the entry is gone — the config can no longer say whether that
store wanted pruning. So the decision is **baked onto the objects at emission time**:

```mermaid
flowchart TB
  subgraph EMIT["at emission (store still in config)"]
    PS["per-store prune:"] -->|set| L
    PS -->|unset| PD["config.eso.pruneRemovedStores<br/>(default: chart value, default true)"]
    PD --> L["every emitted object stamped<br/>autoshift.io/eso-prune: true|false<br/>+ an ownership label"]
  end
  subgraph SWEEP["at sweep (entry removed from config)"]
    LIVE[live objects with ownership label] --> Q{in this render's<br/>expected set?}
    Q -->|yes| KEEP[keep]
    Q -->|no| PR{eso-prune label?}
    PR -->|true| DEL[mustnothave → deleted]
    PR -->|false| KEEP2[kept — relabel or<br/>delete manually]
  end
  L -.->|"label IS the record of intent<br/>(config entry is gone by now)"| PR
```

- **Diff-based sweeps everywhere.** Each policy computes the set it wants *this evaluation*
  and removes labeled leftovers not in it: store objects/auth ES/delivered-CA CMs
  (secret-stores), hub credential ES (hub-secrets, prune-ANDed across all declarers),
  cert-auth RBAC, departed clusters' certs, orphaned reader Roles/RoleBindings, stale
  debug-preview CMs.
- **Safety gates.** A sweep is skipped whenever the policy reports *any* precondition/store
  error (a misconfigured store must never get its live objects deleted) and whenever the
  rendered config cannot be read (a transient read miss must never look like "everything was
  removed"). Unlabeled objects are never candidates. Kind-level sweeps are guarded by CRD
  `lookup`s so an uninstalled cert-manager/ESO cannot break rendering.
- **Removal ≠ teardown.** Removing `config.eso.hubBootstrap` is a deliberate no-op. Full
  decommission requires the explicit `teardown: true` flag, which flips every boot policy
  from provisioning to removal (spoke store + secrets, hub mint estate, reader RBAC, clientCA
  ConfigMap, `APIServer.spec.clientCA` → `""` — one more apiserver rollout).
- The complete trigger→removal table and label inventory: README →
  *Cleanup reference — every automatic removal in one place*.

---

## 9. Consuming what ESO provisions

- **`secret-reader`** — a read-only ServiceAccount (in the operator namespace) that other
  AutoShift components use to consume ESO-provisioned Secrets, granted read on
  `config.externalSecretsOperator.secretReaderNamespaces` + `config.defaultSecretsNamespace`.
  Keeps consumers off cluster-admin and makes the consumption surface auditable.
- **`certAuthRBAC`** — for `kubernetes`-provider stores that use cert auth against a *remote*
  cluster, the policy generates the RBAC that cert's CN needs on the remote side, scoped to
  match the store: namespaced store → Role+RoleBinding; cluster store → ClusterRole (+
  per-namespace RoleBindings when `spec.conditions` scopes it — RBAC cannot express label
  selectors, so explicit namespace lists only).
- **`caSource`** — per-store delivery of a remote apiserver's serving CA: a hub ConfigMap is
  shipped into the ConfigMap the store's own `caProvider` names, so the two never drift.

---

## Secrets: Vault to parent to spoke

*How-to: [Create Secrets](README.md#create-secrets-configesosecrets).
Keys: [`config.eso.secrets[]`](config-reference.md#configesosecrets).*

`config.eso.secrets` is the list of Secrets **this cluster** should have.
`policy-eso-cluster-secrets` emits one `ExternalSecret` per entry. The global hub pulls
from Vault into `eso-shared`. Site hubs and spokes pull that copy through `hub-bootstrap`.
List the name on every hop. Nothing fans down on its own.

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

Spoke and site hub `storeRef` is `hub-bootstrap`. Only the global hub points at a Vault
store. Omit `namespace` to land in `eso-shared` so children can `list` it. Set `namespace`
on a spoke to the workload namespace, and add that name to `consumerNamespaces`.

---

## 10. Push-back: spoke to parent to Vault

*How-to and paste-ready hops: [Create a source Secret and push it](README.md#create-a-source-secret-and-push-it-configesopushsecrets).
Keys: [`config.eso.pushSecrets[]`](config-reference.md#configesopushsecrets).*

Pull (`config.eso.secrets`) copies a value **onto** a cluster. Push-back publishes a
Secret that **already exists** on that cluster. AutoShift never creates the payload. Another
policy, an operator, or an out-of-band process must create the source Secret first.
`policy-eso-cluster-push-secrets` only emits a `PushSecret` (and the namespace if it is
missing).

**`hub-bootstrap-writeback` is a second store, not a second identity.**
`policy-eso-boot-store` emits `<storePrefix>-writeback` (default `hub-bootstrap-writeback`)
next to `hub-bootstrap` only when **this cluster** has `config.eso.pushSecrets` and
`writebackNamespace` is set. Same client cert, hub URL, and serving CA. The read store's
`remoteNamespace` is `eso-shared`. The write-back store's `remoteNamespace` is
`eso-writeback`. Children `list` the former and cannot `list` the latter. No `pushSecrets`
on this cluster, or empty `writebackNamespace`, disables the extra store (empty
`writebackNamespace` also drops the namespace and write RBAC).

```mermaid
flowchart LR
  subgraph child[child cluster]
    HB["hub-bootstrap"]
    HBW["hub-bootstrap-writeback"]
  end
  subgraph parent[parent hub]
    Shared["eso-shared"]
    WB["eso-writeback"]
  end
  HB -->|"read"| Shared
  HBW -->|"write"| WB
```

Hub-of-hubs is three explicit hops. There is no automatic fan-up. A site hub that must
re-publish a spoke token lists that name. The global hub lists it again to write Vault.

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

Spoke and site hub `storeRef` is `hub-bootstrap-writeback`. Only the global hub points at a
Vault store. Pointing a child at `hub-bootstrap` writes `eso-shared` (or is Forbidden).
Pointing a child at Vault fails: those clusters have no Vault auth.

**Same cert, different RBAC.** The write-back store reuses the hub-bootstrap client cert,
URL, and serving CA. Isolation is the namespace and the parent Role, not a second
credential. Children do not get `list` on `eso-writeback`. Each child Role is `create` on
Secrets (Kubernetes cannot name-scope `create`) plus `get` / `update` / `patch` on the
`remoteKey` (or `name`) values collected from that child's `config.eso.pushSecrets`. Git is
the ACL. Unique `remoteKey` values keep siblings from colliding.

**`remoteKey` when `data` is omitted.** The policy emits a whole-secret `match` whose
`remoteRef.remoteKey` is the entry's `remoteKey` (default `name`). Without that block, ESO
names the remote Secret after the **source**, which is wrong when the producer set
`remoteKey: spoke-app-sa-token` for source `app-sa-token`.

**ACM versus ESO.** Red Hat Advanced Cluster Management keeps the `PushSecret` object
present. External Secrets Operator copies bytes on `refreshInterval` (chart default `1h`)
with `updatePolicy: Replace`. A rotated token moves on the next refresh of each hop.
`deletionPolicy: None`: pruning the `PushSecret` does not delete the parent Secret or the
Vault path.

**Standing copies.** The payload exists on the producer, then in each parent's
`eso-writeback`, then in Vault. Cluster-admin on a site hub can read spoke tokens. Empty
`writebackNamespace` turns the whole path off.

**Store conditions.** The write-back store allows the operand namespace,
`writebackNamespace`, and every entry in `consumerNamespaces` — that list widens both the
read and write-back stores together, and it is a list of namespace name strings (`- app-ns`),
not maps. A Vault store on the global hub that sets `spec.conditions` must include
`eso-writeback`.
