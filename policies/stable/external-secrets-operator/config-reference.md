# Configuration reference

Every variable this chart reads, organized by YAML block. Companion docs: 
- worked examples in [quickstart.md](quickstart.md) and the [README](README.md); 
- concepts in [mechanics.md](mechanics.md); 
- which policy reads which block in [responsibilities.md](responsibilities.md);
- diagnosis in [troubleshooting.md](troubleshooting.md). 
There are three configuration surfaces:

1. **Chart values** (`values.yaml`) — deployment-wide defaults, set where the chart is
   installed (the ArgoCD Application / helm invocation). One set per deployment.
2. **Runtime cluster config** — the `config:` section of the clusterset/cluster values files
   (`hubClusterSets.<set>.config` / `managedClusterSets.<set>.config`, plus per-cluster
   overrides). AutoShift renders it into a `<cluster>.rendered-config` ConfigMap in the policy
   namespace; the policies read it **per cluster** at ACM propagation time via hub templates.
3. **AutoShift labels** — flat `labels:` entries on the clusterset/cluster that drive the
   operator install policy.

**Precedence** (for keys that exist on both surfaces): per-cluster rendered config →
chart value → hard-coded default. The chart's `externalSecretsOperator.hubBootstrap.*`
block deliberately mirrors the runtime `config.eso.hubBootstrap.*` structure 1:1 so every
value falls back path-for-path. Keys that exist on only one surface are marked
**chart-only** or **runtime-only** in their description.

Types: `bool` values in the runtime config are real YAML booleans (`true`/`false`), not
strings. Durations (`1h`, `720h`, `5m0s`) are Go/cert-manager duration strings.

---

## 1. Chart values (`values.yaml`)

### Top level

| Key | Type | Default | Description |
|---|---|---|---|
| `policy_namespace` | string | `open-cluster-policies` | ACM namespace all Policies/PolicySets/Placements render into. Also the namespace the hub-bootstrap flow mints client certs into and grants spokes read on. |

### `externalSecretsOperator`

| Key | Type | Default | Description |
|---|---|---|---|
| `name` | string | `openshift-external-secrets-operator` | Operator Subscription name. |
| `namespace` | string | `external-secrets-operator` | Namespace the operator (and the `secret-reader` ServiceAccount) is installed into. |
| `channel` | string | `stable-v1` | Subscription channel. |
| `source` | string | `redhat-operators` | Catalog source. |
| `sourceNamespace` | string | `openshift-marketplace` | Catalog source namespace. |
| `operatorGroupName` | string | `external-secrets-operator-operator-group` | OperatorGroup name. |
| `targetNamespaces` | list(string) | unset | Optional. When set, the OperatorGroup targets these namespaces (namespace-scoped install) instead of all namespaces. |
| `pruneRemovedStores` | bool | `true` | Deployment default for pruning: when a store entry is **removed** from `config.eso.secretStores`, should everything it created be deleted? Baked onto every emitted object as an `autoshift.io/eso-prune` label **at emission time** — flipping it after removal does nothing (relabel/delete manually). Runtime override: `config.eso.pruneRemovedStores`; per-store override: `secretStores[].…​.prune`. |
| `secretReaderName` | string | `secret-reader` | Name of the read-only ServiceAccount (in `namespace`) other AutoShift components use to consume ESO-provisioned Secrets. Granted read via `config.externalSecretsOperator.secretReaderNamespaces` + `config.defaultSecretsNamespace`. |
| `externalSecretsConfig` | map | `appConfig.logLevel: 1`, `appConfig.webhookConfig.certificateCheckInterval: 5m0s`, `controllerConfig.networkPolicies: [allow-https-egress — core controller :443 out]`, `plugins.bitwardenSecretManagerProvider.mode: Disabled` | The `ExternalSecretsConfig` CR **spec**, verbatim — any CRD field goes here. Runtime override: `config.eso.externalSecretsConfig`, same shape, deep-merged over this (override wins; **lists replace wholesale** — an overriding `networkPolicies` list drops the default :443 allow unless restated; zero values — `0`/`false`/`""` — cannot override a nonzero lower-level value). The operator deny-alls operand egress except :6443 + DNS, therefore the default :443 allow; providers on other ports need their own entry. |
| `certManagerResourceNamespace` | string | `cert-manager` | cert-manager "cluster resource namespace" — where the self-signed bootstrap CA Secret lives. Chart-only. |
| `hubCASourceNamespace` | string | `openshift-config-managed` | Fallback hub serving-CA ConfigMap namespace (used when the hub apiserver serves no custom named cert). Chart-only. |
| `hubCASourceName` | string | `kube-apiserver-server-ca` | Fallback serving-CA ConfigMap name. Chart-only. |
| `hubCASourceKey` | string | `ca-bundle.crt` | Fallback serving-CA ConfigMap key. Chart-only. |

### `externalSecretsOperator.hubBootstrap`

Defaults for the cluster→cluster bootstrap. Every key here (except the three marked
chart-only) can be overridden per deployment/cluster under `config.eso.hubBootstrap`.

| Key | Type | Default | Description |
|---|---|---|---|
| `hubServer` | string | `''` | Hub apiserver URL (e.g. `https://api.hub.example.com:6443`). Required unless `deriveHubUrl` is true. Runtime override: `config.eso.hubBootstrap.hubServer`. |
| `deriveHubUrl` | bool | `false` | If true AND `hubServer` is empty, the copy policy looks the hub apiserver URL up itself (hub-template lookup of `Infrastructure/cluster` `status.apiServerURL` on the **immediate propagating hub**, the value the `apiserverurl.openshift.io` ClusterClaim carries). Prefer this over a static `hubServer` in multi-hop (global-hub → spoke-hub → leaf) topologies — each cluster resolves the hub that minted its cert. Runtime override: `config.eso.hubBootstrap.deriveHubUrl`. |
| `storePrefix` | string | `hub-bootstrap` | Names everything the bootstrap mints/copies: store (default), `<prefix>-client` Secret, `<prefix>-hub-ca` ConfigMap, `<prefix>-reader` Role, `<prefix>-ca` / issuers, `<prefix>-client-ca` ConfigMap. Chart-only (the spoke store *name* alone can be overridden at runtime via `config.eso.hubBootstrap.storeName`). |
| `sharedNamespace` | string | `eso-shared` | Namespace on the propagating hub that the bootstrap store READS, and that children get `get`/`list`/`watch` on. Default `eso-shared` is a curated fan-out namespace. Empty rolls back to the policy namespace (historical; that namespace also holds client keys and install credentials). Policy-namespace `resourceNames` grants are the opt-in for material that must reach exactly one cluster. Runtime override: `config.eso.hubBootstrap.sharedNamespace`. |
| `writebackNamespace` | string | `eso-writeback` | Namespace on the propagating hub that children WRITE into via `config.eso.pushSecrets`. Separate from `sharedNamespace` so siblings cannot `list` those tokens. The write-back `ClusterSecretStore` is created only when **this cluster** has `config.eso.pushSecrets` and this value is non-empty. Empty disables the write-back store, the namespace, and write RBAC even if `pushSecrets` is set. Runtime override: `config.eso.hubBootstrap.writebackNamespace`. |
| `additionalReadStores` | list(object) | `[]` | Extra parent-read `ClusterSecretStore`s on this cluster, same mTLS client cert and hub URL as `hub-bootstrap`, each with its own `remoteNamespace` on the parent. Use when Secrets must stay out of `sharedNamespace` (for example BMC credentials in `openshift-workload-availability`). Each entry requires `name` and `remoteNamespace`. Boot-prereqs creates each distinct `remoteNamespace`; hub reader RBAC covers those namespaces for children that declare the same list. Empty disables. Runtime override: `config.eso.hubBootstrap.additionalReadStores`. |
| `consumerNamespaces` | list(string) | `[]` | Extra namespaces on the child that may reference the hub-bootstrap ClusterSecretStore(s) — applied to the read store (`hub-bootstrap`), and when present the write-back store (`hub-bootstrap-writeback`) and every `additionalReadStores` entry. A namespace granted read access to `sharedNamespace` is granted write access to `writebackNamespace` too. Write a list of name strings (`- app-ns`), never maps (`- name: app-ns`): a map list fails hub templating on `policy-eso-boot-store` with `failed to resolve the template`. The operand namespace, `sharedNamespace`/`writebackNamespace`, each `additionalReadStores[].remoteNamespace`, and `config.defaultSecretsNamespace` are always allowed. Runtime override: `config.eso.hubBootstrap.consumerNamespaces`. |
| `consumerNamespaceSelector` | map | `{}` | Optional label selector (OR with the namespace list) for the same allow-list. Runtime override: `config.eso.hubBootstrap.consumerNamespaceSelector`. |
| `clientCAConfigMap` | string | `''` → `<storePrefix>-client-ca` | Name of the `openshift-config` ConfigMap `APIServer.spec.clientCA` points at. Chart-only. |
| `authSecretRefreshInterval` | duration | `1h` | Default `refreshInterval` for the store-auth ExternalSecrets `policy-eso-secret-stores` emits (credential pulls through the bootstrap store). Per-store override: `secretStores[].authSecretConfig.refreshInterval`. Chart-only. |
| `teardown` | bool | `false` | Explicit decommission flag: every boot policy switches from provisioning to removal (spoke store + client secret + serving-CA copy, hub mint estate, reader RBAC, clientCA ConfigMap, `APIServer.spec.clientCA` → `""` — a disruptive apiserver rollout). Removing the `hubBootstrap` block WITHOUT this flag is a deliberate no-op. Runtime override: `config.eso.hubBootstrap.teardown`. See README → Decommissioning. |
| `mode` | string | `selfSigned` | Trust mode: `selfSigned` \| `externalCA` \| `externalCAReuseServingCert`. Selects who mints the client cert and what the hub `clientCA` trusts. One mode per hub (`APIServer.spec.clientCA` is a single field). Runtime override: `config.eso.hubBootstrap.mode`. See README → Trust modes. |
| `certManagerOperatorNamespace` | string | `cert-manager-operator` | Namespace holding the cert-manager-operator CSV the readiness gates check (`status.phase == Succeeded`). Chart-only. |
| `certManagerPolicyName` | string | `policy-cert-manager` | AutoShift Policy the readiness gates require Compliant (per cluster) when `externalCertAuthority.autoshiftProvisioned` is true. Chart-only. |

### `externalSecretsOperator.hubBootstrap.clientIdentity`

Client-cert CN + lifetime (used in `selfSigned` and `externalCA` modes; ignored in
`externalCAReuseServingCert`). Runtime overrides under
`config.eso.hubBootstrap.clientIdentity.*`.

The cert-shape fields (`certDuration` … `privateKeySize`) are **mode-gated**: in
`selfSigned` mode, unset means the defaults shown below; in `externalCA` mode, unset means
the field is **omitted** from the Certificate entirely so the external issuer's own
defaults/policy apply (prevents fighting an external CA's reissue rules).
`useDefaultCertValues` overrides that mode gate in either direction; explicitly-set fields
always win regardless of it.

| Key | Type | Default | Description |
|---|---|---|---|
| `certCNPrefix` | string | `eso-client` | Client cert CN prefix. Full CN = `<prefix>.<segment>.<baseDomain>`; the segment is the **OCM ManagedCluster name** in `selfSigned` mode (the hub owns the signer, so its name for the cluster is the identity) and the **apiserver host minus the leading `api.` label** (`api.ocp.zone-a.example.com` → `ocp.zone-a.example.com` — the full remainder, so same-named clusters in different DNS zones stay distinct) in the external modes. If the derived segment already ends in `.<baseDomain>` (the usual case when `baseDomain` is the clusters' real DNS base), that suffix is stripped from the segment before composing, so `baseDomain` never appears twice in the CN. |
| `baseDomain` | string | `''` | CN base domain (FQDN tail). `selfSigned`: defaults to `autoshift.io`. `externalCA`: **required** (must satisfy the customer PKI). CN capped at 63 chars — the cluster segment is truncated to fit (trailing `.`/`-` trimmed after the cut, so the CN never carries a double dot); the policy fails loudly if no budget remains or two truncated segments collide. |
| `useDefaultCertValues` | `''`/bool | `''` | Gate for the default set below. `''` (default) = mode-based: apply in `selfSigned`, omit in the external modes. `true`/`false` = force the whole set on/off in any mode. **Warning:** `false` under `selfSigned` without `certUsages` mints certs lacking `client auth` (cert-manager's default usages omit it) — hub mTLS fails. |
| `certDuration` | duration | `720h` (selfSigned) / omit (externalCA) | cert-manager Certificate `duration` for client certs. |
| `certRenewBefore` | duration | `480h` (selfSigned) / omit (externalCA) | cert-manager `renewBefore` window. |
| `certUsages` | list(string) | `[client auth, digital signature, key encipherment]` (selfSigned) / omit (externalCA) | Certificate `usages`. If you set it, keep `client auth` — hub mTLS requires it. Not listed in `values.yaml` but settable there and at runtime. |
| `privateKeyAlgorithm` | string | `RSA` (selfSigned) / omit (externalCA) | Certificate `privateKey.algorithm`. Not listed in `values.yaml` but settable. |
| `privateKeySize` | int | `2048` (selfSigned) / omit (externalCA) | Certificate `privateKey.size`. Only emitted when `privateKeyAlgorithm` is set. |

### `externalSecretsOperator.hubBootstrap.externalCertAuthority`

External-CA trust plumbing (`externalCA` / `externalCAReuseServingCert` modes only).
Runtime overrides under `config.eso.hubBootstrap.externalCertAuthority.*`.

| Key | Type | Default | Description |
|---|---|---|---|
| `caTrustBundle.namespace` | string | `openshift-config` | Namespace of the external CA bundle ConfigMap (read on the hub at runtime, materialized into the clientCA ConfigMap). |
| `caTrustBundle.name` | string | `''` | Name of the external CA bundle ConfigMap. **Required** in both external modes. |
| `caTrustBundle.key` | string | `ca-bundle.crt` | Key in that ConfigMap holding the PEM bundle. |
| `certIssuer.name` | string | `''` | Spoke ClusterIssuer/Issuer the spoke mints its own client cert from. **Required** in `externalCA` mode; user-provided (a precondition), chained to the external CA. |
| `certIssuer.kind` | string | `ClusterIssuer` | `ClusterIssuer` or `Issuer`. Use a namespaced `Issuer` in `external-secrets-operator`: the hub trusts every client certificate the external CA signs, so a `ClusterIssuer` lets an administrator of any spoke namespace mint a cluster-admin certificate for the hub. |
| `certIssuer.group` | string | `cert-manager.io` | Issuer API group. |
| `certIssuer.allowClusterIssuer` | bool | `false` | Acknowledges a `ClusterIssuer` in `externalCA` mode and clears `policy-eso-boot-issuer-advisory`. Set it only when an approval policy already restricts who can request certificates from that ClusterIssuer. |
| `autoshiftProvisioned` | bool | `true` | `true`: AutoShift provisions cert-manager — the readiness gate requires the cert-manager policy Compliant for this cluster AND introspects the issuer/serving cert. `false`: cert-manager/PKI is out-of-band — the gate only verifies the operator is installed (CSV Succeeded). |

### `externalSecretsOperator.hubBootstrap.diagnostics`

Per-cluster run-mode defaults for the five active cert boot policies (clientca-self,
clientca-self-wire, clientca-ext, serving-ca, boot-store). Readiness gates and the non-cert
policies are never suppressed. Runtime overrides under
`config.eso.hubBootstrap.diagnostics.*`. When both are set, `debugRender` wins for output.

| Key | Type | Default | Description |
|---|---|---|---|
| `readinessOnly` | bool | `false` | The active cert boot policies apply nothing (empty object stream, Compliant) — only the readiness gates do real work. Use to validate preconditions before standing the bootstrap up. |
| `debugRender` | bool | `false` | Each active policy applies nothing live and instead writes a `<configpolicy>-debug-render` ConfigMap holding the full object stream it WOULD have applied (resolved on the target cluster; Secret data replaced by a source descriptor). Switching back off mustnothave-clears the preview ConfigMap. |

### `config.eso.bootPrereqs`

Hub-side RBAC for AutoShift internals (`policy-eso-boot-prereqs`). The hub-template
ServiceAccount (`autoshift-policy-service-account`) needs these grants, for example so the
readiness gates can read per-cluster Policy status. The shipped grant list is a literal in the
policy manifest. Each hub's rendered config overrides it at `config.eso.bootPrereqs.rbac`, which a
hub template reads at evaluation time. An empty list creates no RBAC. Nothing validates the grants:
one missing `name` or `serviceAccount.name`, or with an unknown `scope`, is skipped.

`bootPrereqs.rbac` is a list of grants; each grant:

| Key | Type | Default | Description |
|---|---|---|---|
| `name` | string | — (required) | Base name for the generated Role/RoleBinding (or ClusterRole/ClusterRoleBinding). |
| `serviceAccount.name` | string | — (required) | Subject ServiceAccount bound to the role. |
| `serviceAccount.namespace` | string | `policy_namespace` | Subject namespace. |
| `scope` | string | `namespaced` | `namespaced` → Role + RoleBinding per namespace; `cluster` → ClusterRole + ClusterRoleBinding. |
| `namespaces` | list(string) | `[policy_namespace]` | (namespaced scope only) namespaces to create the Role/RoleBinding in. |
| `rules` | list(map) | — (required) | Standard RBAC policyRules (`apiGroups`/`resources`/`verbs`/…) rendered verbatim. |

Shipped default: one grant for the hub-template SA, which `policy-foundation` limits to
`cluster-reader` plus Secrets. `eso-boot-policy-reader` gives `get/list/watch` on
`policies.policy.open-cluster-management.io` in the policy namespace. Overriding `rbac` replaces it,
so keep it in an override. The hub URL lookup reads `Infrastructure/cluster`, which `cluster-reader`
already covers.

### `internal.authRefPaths`

**Not per-cluster config.** Lookup table teaching `policy-eso-secret-stores` where each auth
method keeps its Secret refs in `spec`. Edit only to add a new auth method.

| Key | Type | Default | Description |
|---|---|---|---|
| `<token>.provider` | string | — | The `spec.provider.<provider>` key (`vault`, `kubernetes`, …). |
| `<token>.base` | string | — | Dotted path from `spec.provider.<provider>` to the block the components are relative to (e.g. `auth.cert`; `""` = refs sit directly on the provider block). |
| `<token>.components` | map | — | component-name → dotted path from `base` to that SecretKeySelector. Component names are what `authSecretConfig.sources` keys on. |

Shipped tokens (valid `authSecretConfig.fromRef` values): `vaultToken`, `vaultAppRole`,
`vaultLdap`, `vaultUserPass`, `vaultJwt`, `vaultKubernetes`, `vaultCert`, `vaultIam`,
`vaultGcp`, `kubernetesToken`, `kubernetesCert`.

---

## 2. Runtime cluster config (`config:` → rendered-config)

Set under `hubClusterSets.<set>.config` / `managedClusterSets.<set>.config` in the AutoShift
values files (per-cluster files may override). Everything here is evaluated **per cluster**.

### `config` (top-level keys this chart reads)

| Key | Type | Default | Description |
|---|---|---|---|
| `defaultSecretsNamespace` | string | unset | Default namespace ESO writes provisioned Secrets into. Appended automatically to `secretReaderNamespaces` for the secret-reader RBAC. Shared top-level key (not ESO-specific). Also always allowed on the hub-bootstrap store. `config.externalSecretsOperator.defaultSecretsNamespace` is read when this key is unset. |

### `config.externalSecretsOperator`

| Key | Type | Default | Description |
|---|---|---|---|
| `secretReaderNamespaces` | list(string) | `[]` | Namespaces the `secret-reader` ServiceAccount is granted Secret read on (`policy-eso-secret-reader`). `defaultSecretsNamespace` is appended automatically. |

### `config.eso`

| Key | Type | Default | Description |
|---|---|---|---|
| `pruneRemovedStores` | bool | chart `pruneRemovedStores` (`true`) | Deployment-wide prune default for removed store entries. Baked as the `autoshift.io/eso-prune` label at emission time. Per-store override below. |
| `secretStores` | list(map) | `[]` | The store list — see next section. |
| `secrets` | list(map) | `[]` | Secrets this cluster should have. `storeRef` names the provider. See `config.eso.secrets[]` below. |
| `externalSecrets` | list(map) | `[]` | Alias of `secrets`. The renderer concatenates both lists; do not declare the same name in both. |
| `pushSecrets` | list(map) | `[]` | Secrets this cluster pushes. See `config.eso.pushSecrets[]` below. |
| `externalSecretsConfig` | map | unset | Per-cluster `ExternalSecretsConfig` CR **spec** overlay — highest-precedence layer, deep-merged over the chart's `externalSecretsConfig` overlay and the `config*` defaults (this overlay wins; lists replaced wholesale). Zero values (`0`/`false`/`""`) here cannot override a nonzero chart default — set those at chart level. See README *ExternalSecretsConfig passthrough*. |
| `hubBootstrap` | map | unset | Cluster→cluster bootstrap config — see below. Present ⇒ the boot policies provision the store; **absent ⇒ no-op** (removal never tears anything down; use `teardown: true`). |

### `config.eso.secrets[]`

*How-to: [Create Secrets](README.md#create-secrets-configesosecrets).
Paste-ready hops: [quick start Step 4](quickstart.md#step-4-list-secrets-to-create-on-each-cluster).*

Rendered by `policy-eso-cluster-secrets` on whichever cluster the config lands on. This is
the list of Secrets **this cluster** should have. `storeRef` names the provider (Vault on
the global hub, `hub-bootstrap` on site and spoke, or any other store).
`config.eso.externalSecrets[]` is an alias of this list; the renderer concatenates both.

List each name on every hop that must hold a copy. Omit `namespace` to land in `eso-shared`
so children can `list` it. Set `namespace` on a spoke to the workload namespace, and add
that name to `hubBootstrap.consumerNamespaces` (list of strings).

`data`, `dataFrom` and `target` pass through to ESO verbatim; only the fields below are
interpreted. A malformed entry is reported in `eso-cluster-secrets-status` and skipped.

| Key | Type | Default | Description |
|---|---|---|---|
| `name` | string | required | ExternalSecret name, and the default target Secret name. |
| `namespace` | string | `hubBootstrap.sharedNamespace` (`eso-shared`) | Namespace on **this** cluster where the Secret lands. |
| `storeRef.name` | string | required | A store that exists on this cluster. `secretStoreRef` (string) is accepted as an alias. |
| `storeRef.kind` | string | `ClusterSecretStore` | `ClusterSecretStore` or `SecretStore`. |
| `refreshInterval` | duration | ESO default | Re-pull cadence. |
| `target` | map | `{name: <name>, creationPolicy: Owner}` | ESO `target`, verbatim. |
| `data` | list(map) | unset | Per-key pulls; `remoteRef` verbatim. If both `data` and `dataFrom` are omitted, a whole-secret extract of `name` is used. |
| `dataFrom` | list(map) | unset | Whole-secret or find pulls, verbatim. Do not set both `data` and `dataFrom`. |
| `prune` | bool | `config.eso.pruneRemovedStores` | Delete the ExternalSecret if the entry is later removed. Baked as `autoshift.io/eso-prune` at emission time. |

hub-bootstrap reads `eso-shared`. Children have list and get there by default. Policy-namespace
keys need a declared `resourceNames` grant and are not visible through hub-bootstrap.

### `config.eso.pushSecrets[]`

*How-to: [Create a source Secret and push it](README.md#create-a-source-secret-and-push-it-configesopushsecrets).
Mechanism: [push-back](mechanics.md#10-push-back-spoke-to-parent-to-vault).*

Rendered by `policy-eso-cluster-push-secrets`. This list never creates the payload. The
source Secret must already exist in `namespace` (another policy, an operator, or an
out-of-band process). The policy creates the namespace if it is missing, then a
`PushSecret` whose `selector.secret.name` is `name`.

Children and site hubs set `storeRef` to `hub-bootstrap-writeback`. That is a second
`ClusterSecretStore` on the child (`<storePrefix>-writeback`), created only when this
cluster has `pushSecrets`, same cert as `hub-bootstrap`, `remoteNamespace` = the parent
`writebackNamespace` (`eso-writeback`). `hub-bootstrap` reads `eso-shared`. Only the
global hub sets `storeRef` to a Vault store. Each hop is explicit: a site hub re-lists
names that arrived from spokes. Do not point a child at `hub-bootstrap` (that store reads
`eso-shared`) or at Vault (no Vault auth on site or spoke).

`create` on Secrets cannot use `resourceNames`. The parent grants `create` plus
`get`/`update`/`patch` on the collected `remoteKey` (or `name`) values. Use unique
destination names across siblings. Git is the ACL.

When `data` is omitted the policy emits a whole-secret `match` with
`remoteRef.remoteKey` set to `remoteKey` (default `name`). That is required: without it
ESO names the remote Secret after the source. If you set `data` yourself it is
PushSecret `spec.data` verbatim; the top-level `remoteKey` is still collected for RBAC.

`updatePolicy` is always `Replace`. `deletionPolicy` is always `None`: `prune` deletes
the `PushSecret` object, not the parent Secret or the Vault path.

A Vault store used on the global hub must allow `writebackNamespace` in `spec.conditions`
when that store sets conditions. The write-back store itself allows the operand namespace,
`writebackNamespace`, and every entry in `hubBootstrap.consumerNamespaces` — the same list
used to widen the read store's conditions is reused here, so a namespace granted read access
to `eso-shared` also gets write access to `eso-writeback`.

A missing `name` or `storeRef.name` is reported in `eso-cluster-push-secrets-status` and
that entry is skipped.

| Key | Type | Default | Description |
|---|---|---|---|
| `name` | string | required | Source Secret name on this cluster, and the PushSecret name. |
| `namespace` | string | `hubBootstrap.writebackNamespace` (`eso-writeback`) | Namespace of the source Secret and the PushSecret. Created if missing. The Secret is not. |
| `storeRef.name` | string | required | A store on this cluster. `secretStoreRef` (string) is accepted as an alias. |
| `storeRef.kind` | string | `ClusterSecretStore` | `ClusterSecretStore` or `SecretStore`. |
| `remoteKey` | string | `name` | Destination name in the remote store (parent Secret name, or Vault path under the store `path`). Collected for parent write RBAC. When `data` is omitted, emitted as `match.remoteRef.remoteKey`. |
| `refreshInterval` | duration | `1h` | ESO re-push cadence. ACM only keeps the `PushSecret` object present. |
| `data` | list(map) | unset | Per-key `match` entries, verbatim PushSecret. Omit to push every key under `remoteKey`. |
| `stripServiceAccountTokenType` | bool | `false` | Source is `type: kubernetes.io/service-account-token`: stages a plain `Opaque` copy (`<name>-opaque`) of just the keys named by `data[].match.secretKey` and pushes that instead, so the destination is not garbage-collected as an orphaned SA token (see [troubleshooting R11 cause 10](troubleshooting.md#r11-a-pushsecret-is-not-syncing)). Requires at least one `data[].match.secretKey`; leave unset for TLS/dockerconfigjson/etc. sources. |
| `prune` | bool | `config.eso.pruneRemovedStores` | Delete the `PushSecret` if the entry is later removed. Does not delete the remote Secret or Vault path. |

### `config.eso.secretStores[]` — list item wrapper

Each list item is a single-key map naming the kind:

| Key | Type | Default | Description |
|---|---|---|---|
| `clusterSecretStore` | map | — | Cluster-scoped store (exactly one of the two keys per item). |
| `secretStore` | map | — | Namespaced store. |

### Store object (under `clusterSecretStore:` / `secretStore:`)

| Key | Type | Default | Description |
|---|---|---|---|
| `name` | string | — (required) | Store name. |
| `namespace` | string | — (required for `secretStore`) | Namespace of a namespaced SecretStore (and where its auth Secrets resolve). ClusterSecretStores take no namespace — their auth refs carry `.namespace` instead. |
| `spec` | map | — (required) | The ESO `SecretStoreSpec`, **verbatim and authoritative** — written into the store object as-is. |
| `prune` | bool | `config.eso.pruneRemovedStores` | Per-store prune override: should this store's objects be deleted if the entry is later removed? Recorded on every emitted object as `autoshift.io/eso-prune` at emission time. |
| `authSecretConfig` | map | unset | Provision the Secret(s) the store's auth refs point at, via the two-hop hub transport — see below. Omit for ref-less auth (e.g. Vault `kubernetes` SA auth). |
| `caSource` | map | unset | (kubernetes provider) Hub ConfigMap holding the REMOTE apiserver's serving CA; delivered into this store's own `caProvider` ConfigMap on the spoke. Omit to supply the CA out of band. |
| `certAuthRBAC` | map | unset | (kubernetes provider, cert auth) Generate RBAC on the remote cluster granting the client-cert CN Secret access — see below. |

### `caSource`

| Key | Type | Default | Description |
|---|---|---|---|
| `namespace` | string | — (required) | Hub namespace holding the remote serving-CA bundle ConfigMap. Read on the **immediate propagating hub** — in multi-hop topologies a leaf's `caSource` CM must exist on its spoke-hub. |
| `name` | string | — (required) | ConfigMap name. |
| `key` | string | — (required) | Key holding the PEM bundle. Delivered to the ConfigMap the store's `spec…caProvider` names; `caProvider.namespace` unset defaults to the `<ManagedClusterName>` namespace where the CA is delivered. |

### `certAuthRBAC`

Scope follows the store: `SecretStore` → Role + RoleBinding in its namespace;
`ClusterSecretStore` without `spec.conditions` → ClusterRole + ClusterRoleBinding;
`ClusterSecretStore` with `spec.conditions[].namespaces` → ClusterRole + one RoleBinding per
listed namespace.

| Key | Type | Default | Description |
|---|---|---|---|
| `username` | string | — (required) | Client-cert CN = the RBAC subject (`User`). |
| `verbs` | list(string) | `[create, update, list, delete]` | Verbs granted on `secrets`. |

### `authSecretConfig`

*Concept walkthrough: [the two-hop credential transport](mechanics.md#4-authsecretconfig-the-two-hop-credential-transport); worked example:
[Auth secrets](README.md#auth-secrets-authsecretconfig) in the README.*

Provisions each auth-ref target Secret through the two-hop transport: an ExternalSecret on
the hub optionally materializes the credential from an external store
(`policy-eso-hub-secrets`), then an ExternalSecret on the spoke pulls it through the
hub-bootstrap store (`policy-eso-secret-stores`). Target Secret name/key/namespace are read
from the ref **in `spec`** — never repeated here.

| Key | Type | Default | Description |
|---|---|---|---|
| `fromRef` | string | — (required) | Which auth method's refs in `spec` to mirror — one of the `internal.authRefPaths` tokens (see §1). |
| `refreshInterval` | duration | chart `hubBootstrap.authSecretRefreshInterval` (`1h`) | Spoke ExternalSecret re-pull cadence. |
| `sources` | map | — (required) | component-name → source entry (below). Component names come from the chosen `fromRef` token. Optional components may be left unsourced. |

### `authSecretConfig.sources.<component>`

| Key | Type | Default | Description |
|---|---|---|---|
| `hubSecretName` | string | — (required) | Secret in `sharedNamespace` on the hub (`eso-shared` by default, the bootstrap store's `remoteRef.key`). Children that use the default store can list every Secret in that namespace. Components may share one hub Secret (entries merge) or use different ones. |
| `key` | string | unset | Property within the hub Secret → the ref's key. **Omit for a whole-Secret pull** (`dataFrom.extract`) — then all refs the `fromRef` covers must point at the same target Secret. |
| `external` | map | unset | Have `policy-eso-hub-secrets` (hubs only) materialize the hub Secret from an external store first. Omit when the Secret is already in `sharedNamespace` (native/seeded) — natively-declared seeds are **verified** (existence + declared `key`; names only, never values) and a missing one is reported as **`pending`** (not an error) in `eso-hub-secrets-status`: chained stores whose seed is produced by another store's flow converge over subsequent evaluations, blocking nothing meanwhile. |

### `sources.<component>.external`

| Key | Type | Default | Description |
|---|---|---|---|
| `storeRef.name` | string | — (required) | Hub-side store holding the credential (e.g. a root store fed by a manually-seeded Secret). |
| `storeRef.kind` | string | — (required) | `ClusterSecretStore` or `SecretStore`. |
| `remoteRef.key` | string | — (required) | Key in that external store. |
| `remoteRef.property` | string | unset | Property within the remote value. |
| `remoteRef.version` | string | unset | Remote value version. |

### `config.eso.hubBootstrap`

*Concept walkthrough: [the bootstrap store](mechanics.md#2-the-bootstrap-store-clustercluster-secret-transport) and [trust modes](mechanics.md#3-mtls-trust-modes);
worked examples: [hub bootstrap](README.md#clustercluster-hub-bootstrap-configesohubbootstrap)
in the README.*

Per-deployment/cluster overrides of the chart `hubBootstrap` block (§1) — same structure,
key for key. Only the keys below differ from or add to the chart surface:

| Key | Type | Default | Description |
|---|---|---|---|
| `hubServer` | string | chart `hubServer` | Hub apiserver URL. |
| `deriveHubUrl` | bool | chart `deriveHubUrl` (`false`) | Look the hub URL up from the hub's `Infrastructure/cluster` when `hubServer` is empty. |
| `storeName` | string | chart `storePrefix` (`hub-bootstrap`) | **Runtime-only.** Name of the ClusterSecretStore created on the spoke — the name consumers put in `secretStoreRef`. All *other* minted-object names still derive from the chart `storePrefix`. |
| `sharedNamespace` | string | chart `hubBootstrap.sharedNamespace` (`eso-shared`) | Per-cluster override of the fan-out namespace the bootstrap store reads. Empty rolls back to the policy namespace. |
| `writebackNamespace` | string | chart `hubBootstrap.writebackNamespace` (`eso-writeback`) | Per-cluster override of the namespace children write into. The write-back store is created only when this cluster has `config.eso.pushSecrets` and this value is non-empty. Empty disables the write-back store, the namespace, and write RBAC. |
| `additionalReadStores` | list(object) | `[]` | Per-cluster extra parent-read stores (`name` + `remoteNamespace`). |
| `consumerNamespaces` | list(string) | chart `consumerNamespaces` | Extra child namespaces allowed to reference the hub-bootstrap store(s) — both read and write-back. List of name strings (`- app-ns`), not maps. |
| `consumerNamespaceSelector` | map | chart `consumerNamespaceSelector` | Optional label selector (OR with the namespace list). |
| `mode` | string | chart `mode` (`selfSigned`) | Trust mode: `selfSigned` \| `externalCA` \| `externalCAReuseServingCert`. |
| `teardown` | bool | chart `teardown` (`false`) | Explicit decommission flag — see §1 and README → Decommissioning. |
| `clientIdentity.*` | — | chart values | Same keys as §1 `clientIdentity` (`certCNPrefix`, `baseDomain`, `useDefaultCertValues`, `certDuration`, `certRenewBefore`, `certUsages`, `privateKeyAlgorithm`, `privateKeySize`), same mode-gated defaults. |
| `externalCertAuthority.*` | — | chart values | Same keys as §1 `externalCertAuthority` (`caTrustBundle.{namespace,name,key}`, `certIssuer.{name,kind,group,allowClusterIssuer}`, `autoshiftProvisioned`). |
| `diagnostics.readinessOnly` | bool | chart value (`false`) | Per-cluster: active cert boot policies apply nothing. |
| `diagnostics.debugRender` | bool | chart value (`false`) | Per-cluster: active cert boot policies emit their debug-preview ConfigMap instead of applying. |

Not overridable at runtime (chart-only): `storePrefix`, `clientCAConfigMap`,
`authSecretRefreshInterval`, `certManagerOperatorNamespace`, `certManagerPolicyName`, and
the `certManagerResourceNamespace` / `hubCASource*` keys on the parent block.

---

## 3. AutoShift labels

Flat labels on the clusterset/cluster (`labels:` section) driving the operator install
policy. All values are strings.

| Label | Type | Default | Description |
|---|---|---|---|
| `external-secrets-operator` | 'true'/'false' | unset (not managed) | Placement label — `'true'` places the policies on the cluster; `'false'`/unset leaves the operator unmanaged. |
| `external-secrets-operator-subscription-name` | string | `openshift-external-secrets-operator` | Operator Subscription name. |
| `external-secrets-operator-channel` | string | `stable-v1` | Subscription channel. |
| `external-secrets-operator-version` | string | unset | Pin to a specific CSV; setting it switches the Subscription to manual approval. |
| `external-secrets-operator-source` | string | `redhat-operators` | Catalog source. |
| `external-secrets-operator-source-namespace` | string | `openshift-marketplace` | Catalog source namespace. |
