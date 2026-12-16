# Responsibilities

Who does what in this chart, broken down three ways: per PolicySet (the deployment/placement
unit you see in the ACM console), per template file, and — inside each file — per Policy and
per ConfigurationPolicy. Use this when you need to answer "which policy owns that object?" or
"where does this behavior live?" without reading the templates.

Companion docs: [README.md](README.md) (operational reference),
[quickstart.md](quickstart.md) (getting started),
[mechanics.md](mechanics.md) (how the mechanisms work), [config-reference.md](config-reference.md)
(every knob), [troubleshooting.md](troubleshooting.md) (when it breaks).

## How to read this

- **PolicySet** groups policies that share placement. `policy-generator-config.yaml` lists
  each PolicySet under `policySets`, with the policy names and a `placement.placementPath`.
  Each path names a Placement file at the directory root. Manifests under `manifests/` carry
  no Placement or PlacementBinding.
- **Policy** — one per template file (`policy-eso-*`). The unit of compliance rollup and of the
  description annotation shown in the ACM console.
- **ConfigurationPolicy (CP)** — the worker unit inside a Policy. Most files pair an **enforce**
  CP (does the work, records per-item failures into a status ConfigMap instead of hard-failing
  the template) with an **inform gate** CP (reads that status ConfigMap and goes NonCompliant
  with the recorded failure details). The gate is where you look for *why* something did not
  happen; the enforce CP is *what* happens.
- **Render gates.** Hub-only PolicySets use a Placement that requires
  `autoshift.io/cluster-type: hub`. The cert boot policies additionally honor the
  `hubBootstrap.diagnostics` toggles: `readinessOnly` (render only the gates, apply nothing) and
  `debugRender` (emit a preview ConfigMap of what the policy WOULD apply; wins over
  readinessOnly).

---

## PolicySets

`policy-generator-config.yaml` owns placement: each `policySets` entry names its member
policies and a `placement.placementPath`. The path points at a Placement file at the
directory root. Every Placement uses the same predicate
(`autoshift.io/external-secrets-operator: 'true'`) plus unreachable and unavailable
tolerations. The groups differ in cluster scope (hubs only versus hubs and managed
clusters) and in member intent. Hub-only groups require `autoshift.io/cluster-type: hub`
on that Placement.

| PolicySet | Scope | Members | Responsibility |
|---|---|---|---|
| `policyset-eso-install` | all placed clusters | policy-eso-install | Operator installation and the ExternalSecretsConfig CR that deploys the controller pods. |
| `policyset-eso-secret-stores` | all placed clusters | policy-eso-secret-stores, policy-eso-cert-auth-rbac, policy-eso-cluster-secrets, policy-eso-cluster-push-secrets | User-declared secret stores and secrets: the store objects, their auth-credential transport (spoke hop), kubernetes-provider cert-auth RBAC, ExternalSecrets in `config.eso.secrets`, and PushSecrets in `config.eso.pushSecrets`. |
| `policyset-eso-secret-reader` | all placed clusters | policy-eso-secret-reader | Read-only consumption ServiceAccount + RBAC for ESO-provisioned Secrets. |
| `policyset-eso-boot-spoke` | all placed clusters | policy-eso-boot-readiness-spoke, policy-eso-boot-store, policy-eso-boot-issuer-advisory | Spoke half of the hub bootstrap: per-mode readiness gate, an advisory on a `ClusterIssuer` in `externalCA` mode, then the hub-bootstrap ClusterSecretStore and, when this cluster has `config.eso.pushSecrets` and `writebackNamespace` is set, `hub-bootstrap-writeback`. Hubs are members too — a hub gets a bootstrap store like any spoke. |
| `policyset-eso-boot-hub` | hubs only | policy-eso-boot-prereqs, policy-eso-boot-readiness-hub, policy-eso-boot-serving-ca, policy-eso-boot-clientca-self, policy-eso-boot-clientca-self-wire, policy-eso-boot-clientca-ext | Hub half of the hub bootstrap: hub-template RBAC prereqs, readiness gate, client-CA mint/wire (per trust mode), serving-CA discovery. |
| `policyset-eso-hub-secrets` | hubs only | policy-eso-hub-secrets | Hop 1 of the two-hop credential transport: materialize external-origin store credentials into `sharedNamespace` (`eso-shared` by default). |

---

## Per-file breakdown

### `manifests/eso-install/`

**Policy `policy-eso-install`** — set: `policyset-eso-install` (all clusters). Installs the
operator and stands up the operand.

| CP | Kind | Responsibility |
|---|---|---|
| `eso-operator-ns` | ConfigurationPolicy (enforce) | Create the operator namespace with the `openshift.io/cluster-monitoring` label. |
| `install-operator-eso` | OperatorPolicy (enforce) | Subscription/OperatorGroup/CSV lifecycle for the external-secrets-operator package (channel, source, install plan approval from values). |
| `eso-config` | ConfigurationPolicy (enforce) | Apply the `ExternalSecretsConfig` CR named `cluster` — this is what actually deploys the controller pods. Spec = chart default from `values.yaml` (`externalSecretsOperator.externalSecretsConfig`, verbatim) hub-merged under the per-cluster `config.eso.externalSecretsConfig` overlay from the rendered config. Precedence: cluster > clusterset > deployment defaults > chart values. Lists replace wholesale (an overriding `networkPolicies` list must restate the default :443 rule). This is also the passthrough for operand NetworkPolicies, trustedCABundle, and component env overrides. |

### `manifests/eso-secret-stores/`

**Policy `policy-eso-secret-stores`** — set: `policyset-eso-secret-stores` (all clusters). The
main user-facing workhorse: everything declared under `config.eso.secretStores` lands here.

| CP | Responsibility |
|---|---|
| `eso-secret-stores` (enforce) | Per declared store: (1) emit the `SecretStore`/`ClusterSecretStore` object from the user spec, with namespace-inference defaults (kubernetes-provider caProvider namespace defaults to where the delivered CA lands); (2) when `caSource` is set, copy the named hub ConfigMap's CA into a delivered-CA ConfigMap on the cluster; (3) when `authSecretConfig` is set, emit the spoke-side hop-2 `ExternalSecret`s that pull the store's auth credentials from the hub-bootstrap store into the exact Secret refs named in the store spec (paths resolved via `internal.authRefPaths`); (4) bake an `autoshift.io/eso-prune` label capturing, at emission time, whether the object may be deleted once its store leaves the config (store-level `prune`, else `config.eso.pruneRemovedStores`, else chart default), and sweep removed stores accordingly. Per-store failures are recorded into the status ConfigMap, not template-unrecoverable. |
| `eso-secret-stores-gate` (inform) | Read the status ConfigMap and surface per-store failures as NonCompliant detail. |

### `manifests/eso-cert-auth-rbac/`

**Policy `policy-eso-cert-auth-rbac`** — set: `policyset-eso-secret-stores` (all clusters).
Companion to secret-stores for kubernetes-provider stores that authenticate with a client cert.

| CP | Responsibility |
|---|---|
| `eso-cert-auth-rbac` (enforce) | From each store's `certAuthRBAC` block, create the RBAC that grants the client-cert CN its Secret access, scoped to match the store: ClusterRole + ClusterRoleBinding for cluster-scoped grants, Role + RoleBinding for namespaced grants. Sweeps stale RBAC when stores or grants are removed. |
| `eso-cert-auth-rbac-gate` (inform) | Status-ConfigMap gate for the above. |

### `manifests/eso-secret-reader/`

**Policy `policy-eso-secret-reader`** — set: `policyset-eso-secret-reader` (all clusters).

| CP | Responsibility |
|---|---|
| `eso-secret-reader` (enforce) | Create the read-only secret-reader ServiceAccount and RBAC that AutoShift components use to consume ESO-provisioned Secrets. No gate — nothing conditional to report. |

### `manifests/eso-boot-prereqs/` *(hub Placement)*

**Policy `policy-eso-boot-prereqs`** — set: `policyset-eso-boot-hub` (hubs only).

| CP | Responsibility |
|---|---|
| `eso-boot-prereqs` (enforce) | Hub-side RBAC scaffold for AutoShift internals: grant the ACM hub-template ServiceAccount the reads the other boot policies' hub templates need, driven by the config `bootPrereqs.rbac` grant list. Must be compliant before the hub readiness gate passes. Also creates `writebackNamespace` (`eso-writeback` by default) when that value is non-empty. |

### `manifests/eso-boot-readiness-hub/` *(hub Placement)*

**Policy `policy-eso-boot-readiness-hub`** — set: `policyset-eso-boot-hub` (hubs only).
Readiness gate for the hub-side boot policies.

| CP | Responsibility |
|---|---|
| `eso-boot-readiness-hub-report` (enforce) | Evaluate the per-trust-mode preconditions on the hub — cert-manager present and healthy (checked via its policy compliance/placement, not a self-managed assumption), issuer readiness, serving-cert health, boot-prereqs done — and write the result to the readiness status ConfigMap. |
| `eso-boot-readiness-hub-gate` (inform) | Go NonCompliant with the recorded reasons until the hub is ready. |

### `manifests/eso-boot-readiness-spoke/`

**Policy `policy-eso-boot-readiness-spoke`** — set: `policyset-eso-boot-spoke` (all clusters).

| CP | Responsibility |
|---|---|
| `eso-boot-readiness-spoke-report` (enforce) | Assert the per-mode PKI preconditions on the target cluster (client cert minted/present for this cluster, serving CA discoverable, mode-specific inputs) before the bootstrap store may be built; write results to the status ConfigMap. |
| `eso-boot-readiness-spoke-gate` (inform) | Surface unmet preconditions. |

### `manifests/eso-boot-issuer-advisory/`

**Policy `policy-eso-boot-issuer-advisory`** — set: `policyset-eso-boot-spoke` (all clusters). No policy
depends on it, so a finding never blocks the bootstrap store.

| CP | Responsibility |
|---|---|
| `eso-boot-issuer-advisory-report` (enforce) | In `externalCA` mode, when `certIssuer.kind` is `ClusterIssuer`, that ClusterIssuer exists on the cluster, and `certIssuer.allowClusterIssuer` is not `true`, write the advisory to the status ConfigMap. Otherwise remove the ConfigMap. |
| `eso-boot-issuer-advisory-gate` (inform) | Turn the advisory ConfigMap into NonCompliant. |

### `manifests/eso-boot-serving-ca/` *(hub Placement; twin-copy body)*

**Policy `policy-eso-boot-serving-ca`** — set: `policyset-eso-boot-hub` (hubs only).

| CP | Responsibility |
|---|---|
| `eso-boot-serving-ca` (enforce) | Discover the hub apiserver's serving CA at runtime — a custom named serving cert if the APIServer config declares one, else the operator-managed bundle — and stash it in the policy namespace, where boot-store (and per-store `caSource` delivery) pick it up for spokes. |

### `manifests/eso-boot-clientca-self/` *(hub Placement; twin-copy body)*

**Policy `policy-eso-boot-clientca-self`** — set: `policyset-eso-boot-hub` (hubs only). Active
in `selfSigned` mode; renders inert otherwise.

| CP | Responsibility |
|---|---|
| `eso-boot-clientca-self` (enforce) | Mint the self-signed bootstrap CA, then for every ManagedCluster carrying an `autoshift.io/owning-namespace` label (across ALL deployments, not just this one): mint a per-cluster client cert (CN = `<prefix>.<managedClusterName>.<baseDomain>` — the hub's OCM name for the cluster, with the CN-truncation rule; the DNS-derived identity is externalCA-only) into that cluster's owning namespace, and create the reader Role/RoleBinding there so the CN can read exactly its deployment's secrets. Tenancy is per-owning-namespace by design. Includes cleanup sweeps for departed clusters/certs. When `writebackNamespace` is set, also emit a per-child write Role/RoleBinding in that namespace (`create` plus `get`/`update`/`patch` on names collected from that child's `config.eso.pushSecrets`; no `list`). |
| `eso-boot-clientca-self-gate` (inform) | Status-ConfigMap gate. |

### `manifests/eso-boot-clientca-self-wire/` *(hub Placement; twin-copy body)*

**Policy `policy-eso-boot-clientca-self-wire`** — set: `policyset-eso-boot-hub` (hubs only).
Split from the mint policy so the atomic object-templates evaluation cannot deadlock (the wire
step reads what the mint step creates).

| CP | Responsibility |
|---|---|
| `eso-boot-clientca-self-wire` (enforce) | Wire the minted bootstrap CA into `APIServer.spec.clientCA` (additive — merged into the existing bundle; triggers one kube-apiserver rollout on first set). |

### `manifests/eso-boot-clientca-ext/` *(hub Placement; twin-copy body)*

**Policy `policy-eso-boot-clientca-ext`** — set: `policyset-eso-boot-hub` (hubs only). Active
in the external trust modes (`externalCA`, `externalCAReuseServingCert`); no minting happens.

| CP | Responsibility |
|---|---|
| `eso-boot-clientca-ext` (enforce) | Materialize the externally supplied CA bundle into the apiserver clientCA ConfigMap, and create per-owning-namespace reader RBAC for the spoke-derived cert CNs (the CN contract: spokes present certs the external CA issued; the hub must authorize those CNs without ever seeing the keys). When `writebackNamespace` is set, also emit the same per-child write Role/RoleBinding in that namespace as the selfSigned mint policy. |
| `eso-boot-clientca-ext-gate` (inform) | Status-ConfigMap gate. |

### `manifests/eso-boot-store/` *(twin-copy body)*

**Policy `policy-eso-boot-store`** — set: `policyset-eso-boot-spoke` (all clusters). The
payoff of the boot chain: after this, the cluster can pull hub secrets.

| CP | Responsibility |
|---|---|
| `eso-boot-store` (enforce) | Build the hub-bootstrap `ClusterSecretStore` on the cluster: copy this cluster's client-cert Secret and the hub serving CA from the owning deployment's policy namespace (via `copySecretData`/`fromConfigMap` — never a Secret lookup), and point a kubernetes-provider store at the hub apiserver over mTLS with `remoteNamespace` = `sharedNamespace` (`eso-shared` by default). Store name comes from the runtime `storeName` override, else the chart `storePrefix`. When `writebackNamespace` is set, emit a second store named `<storeName>-writeback` with the same cert, URL, and CA, `remoteNamespace` = that write-back namespace. Empty `writebackNamespace` mustnothave-clears the leftover write-back store. |
| `eso-boot-store-gate` (inform) | Status-ConfigMap gate. |

### `manifests/eso-cluster-secrets/`

**Policy `policy-eso-cluster-secrets`** — set: `policyset-eso-secret-stores` (all clusters).
Renders `config.eso.secrets`. `storeRef` names the provider. Omit `namespace` to land in
`eso-shared`. Omit `data`/`dataFrom` to extract the whole secret named `name`.

- `eso-cluster-secrets` (enforce) — one ExternalSecret per entry, labeled
  `autoshift.io/eso-cluster-secret` with the prune decision baked in as `autoshift.io/eso-prune`.
  `data`, `dataFrom` and `target` pass through to ESO verbatim. Validation reports rather than
  fails. Sweep is skipped while any entry is malformed.
- `eso-cluster-secrets-gate` (inform) — asserts `eso-cluster-secrets-status` is absent.

### `manifests/eso-cluster-push-secrets/`

**Policy `policy-eso-cluster-push-secrets`** — set: `policyset-eso-secret-stores` (all clusters).
Renders `config.eso.pushSecrets`. Does **not** create the source Secret; another policy or
process must. `storeRef` names the provider (`hub-bootstrap-writeback` toward the parent,
a Vault store on the global hub). Omit `namespace` to use `eso-writeback`. Omit `data` to
push every key of the source Secret under `remoteKey` (default `name`).

- `eso-cluster-push-secrets` (enforce) — one Namespace (if missing) and one PushSecret per
  entry, labeled `autoshift.io/eso-cluster-push-secret` with the prune decision baked in as
  `autoshift.io/eso-prune`. `updatePolicy: Replace`, `deletionPolicy: None`. Validation
  reports rather than fails. Sweep is skipped while any entry is malformed.
- `eso-cluster-push-secrets-gate` (inform) — asserts `eso-cluster-push-secrets-status` is absent.

### `manifests/eso-hub-secrets/` *(hub Placement)*

**Policy `policy-eso-hub-secrets`** — set: `policyset-eso-hub-secrets` (hubs only). Hop 1 of
the two-hop credential transport (hop 2 is in policy-eso-secret-stores on the spoke).

| CP | Responsibility |
|---|---|
| `eso-hub-secrets` (enforce) | Runtime-sweep the rendered config of every cluster this hub owns; for each store credential source with an `external` block, materialize it as an ExternalSecret in the owning namespace (pulling from the named external store on the hub) so the spoke's hop-2 ExternalSecret finds it at `hubSecretName`. For native sources (no `external`), verify the seed Secret exists — missing means *pending* (someone still has to seed it), not error. Runtime lookups keep this correct on self-managed and managed hubs alike. |
| `eso-hub-secrets-gate` (inform) | Status-ConfigMap gate (per-source pending/failed detail). |

### No Helm defines or includes — inline twin-copy bodies

The chart deliberately uses **no `.tpl` helpers, `define`s, or `include`s** (the upstream
architecture is moving away from Helm, and inline bodies keep that drift small; as much logic as
possible lives in the ACM hub/runtime templates rather than in Helm). Two patterns replaced them:

- **Status-report blocks** (the fail-to-status-ConfigMap pattern used by every enforce/gate
  pair) are expanded inline at each of the eight sites: the enforce CP writes success/failure
  entries into a per-policy `<policy>-status` ConfigMap (`mustonlyhave` when `$errors` is
  non-empty, self-clearing `mustnothave` otherwise); `policy-eso-secret-stores` carries the
  per-store keyed variant, and `policy-eso-hub-secrets` additionally reports a `pending` list.
- **Boot-policy bodies** marked *(twin-copy body)* above appear **twice per file**: a live copy
  (12-space indent) and a debugRender preview copy (20-space indent, the text payload of the
  `*-debug-render` ConfigMap). The two copies must stay byte-identical apart from indentation;
  debug/live divergence happens inside the shared body via hub-template `if $debug`
  conditionals (secret-material emissions swap to DEBUG placeholder text). Each file's header
  comment restates the rule — edit both copies together, never one alone.
