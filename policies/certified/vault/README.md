# Vault (production)

Deploys HashiCorp Vault from the Red Hat certified Helm chart, wrapped by PolicyGenerator, as a
**production** HA cluster. It is also the example of deploying a third-party Helm chart through a
policy: see [Third-party charts](#third-party-charts).

- **HA**: raft integrated storage, 3 nodes, PodDisruptionBudget, `retry_join` auto-join
- **Persistence**: a `data` PVC per node (`config.vault.storageSize`)
- **TLS**: serving cert from cert-manager (`vault-tls`), listener + raft peers use HTTPS
- **Injector**: the agent-injector sidecar is enabled for secret injection into workloads
- **Resources**: requests/limits on server + injector

## Requirements
- `autoshift.io/vault: 'true'` on the clusterset/cluster.
- **cert-manager** operator + a **ClusterIssuer** (default `autoshift-ca`; override with
  `config.vault.tlsIssuer`). The policy depends on `policy-cert-manager-operator-install`.
  `policy-vault` waits for `policy-vault-config`, which reports NonCompliant until cert-manager has
  issued the `vault-tls` Secret, so an issuer that cannot sign shows there.
  The `autoshift-ca` issuer is provisioned per-cluster by **`policy-cert-manager-ca`** (each cluster its
  own CA; keys never leave the cluster). For **two-tier transit**, the spoke cannot use its own CA to trust
  the hub, so the transit sync distributes the hub CA's **public** cert (`vault-transit-ca`) to spokes and
  the transit seal validates the hub Vault Route cert against it.

## Seal backend (auto-unseal) — `autoshift.io/vault-seal-type`

The seal backend is a **per-cluster label**, so the same chart serves every environment and both
topologies. Init is automated by a Job (`policy-vault-init`) on auto-unseal clusters; with an
auto-unseal seal, `vault operator init` also unseals — **no unseal keys are ever stored, no cron**.
Init produces only break-glass *recovery* keys (stashed in `secret/vault-init` for operators to retrieve,
secure, and delete).

| `vault-seal-type` | Topology | Unseal | Hub blast radius |
|---|---|---|---|
| `shamir` (default) | independent | **manual ceremony** (below) | none |
| `awskms` / `gcpckms` / `azurekeyvault` | independent | auto (cloud KMS + workload identity) | none |
| `transit` | two-tier | auto (via the hub Vault) | yes (opt-in) |

**Independent versus two-tier is a blast-radius choice.** Cloud-KMS and Shamir clusters have their own root
of trust and no hub dependency. `transit` clusters auto-unseal against a central hub Vault — convenient
and centrally recoverable, but a compromised/unavailable hub affects them. Pick per cluster.

### Two-tier (`transit`)
- Mark the hub Vault `autoshift.io/vault-transit-provider: 'true'` and set
  `config.vault.externalHostname` to its external Route hostname. `policy-vault-transit-provider`
  configures the transit engine + `autoshift-unseal` key + a scoped token + a recovery KV; the chart
  exposes a **passthrough Route** at that hostname and adds it to the Vault TLS cert's SANs.
- **Spokes just set `vault-seal-type: 'transit'`** — the unseal address is **auto-discovered**: the seal
  config's `{{hub}}` template resolves on the hub and `lookup`s the hub Vault Route host there, so spokes
  need no address config and never drift from the hub's actual Route. (`config.vault.transit.address` remains an
  optional override for an external LB / custom DNS / a non-local hub.) The in-cluster Service is never
  used — it is unreachable cross-cluster. `policy-vault-transit-token` copies the provider's token onto
  each spoke, along with the **public** cert of the CA that issued the hub Vault certificate (`vault-transit-ca`, from the hub's `vault-tls` Secret, so it follows `config.vault.tlsIssuer`). The Route is passthrough, so the
  spoke's transit seal validates the hub Vault cert against the distributed hub CA (therefore the Route hostname
  must be in the hub cert SANs, handled above). CAs are per-cluster — only the hub's public cert crosses.
- Recovery keys for spokes are stored in the hub Vault's recovery KV — self-contained, no cloud dependency.
- `config.vault.transit.key` and `config.vault.transit.mount` (default `autoshift-unseal` and `transit/`)
  must be the same on the provider and on its spokes. The provider creates the key and scopes the
  distributed token to that key and mount, and each spoke's seal names them. The provider's Job is
  named for the mount and key, so changing either on the provider runs it again: it creates the new
  key, adds it to the token's policy and keeps the earlier grants, so the existing token and its spoke
  copies keep working. It refuses a mount that already holds another engine, and `vault-recovery`.
- Changing the key or mount on a spoke that is already initialized is a seal migration, not a config
  change: the spoke's root key is encrypted with the old key, so a spoke restarted on the new one
  stays sealed. Change the provider first, which keeps the old key usable, then migrate each spoke
  by following [seal migration](https://developer.hashicorp.com/vault/docs/concepts/seal#seal-migration),
  and only then change the spoke's config. Rotating the key in place (`vault write
  <mount>/keys/<key>/rotate`) keeps the earlier versions for decryption and needs no migration.

### Cloud KMS (`awskms` / `gcpckms` / `azurekeyvault`)
Set `vault-seal-type` and the `config.vault.kms` keys: `keyId` for every provider, `region` for AWS and
Google Cloud, `project` and `keyRing` for Google Cloud, `tenantId` and `vaultName` for Azure.
`policy-vault-config` fails, naming the missing keys, when one a provider needs is empty, and
`policy-vault` waits for it. Grant the KMS via **workload identity** (IRSA / GKE WI / Azure WI) on the Vault ServiceAccount —
no stored credentials. Fully independent auto-unseal.

### Shamir (default) — one-time manual ceremony
Shamir's unseal keys **are** the root of trust; storing them anywhere automated defeats the seal, so this
tier keeps a manual bootstrap (and manual unseal after each restart). Use it for air-gap or when a cluster
must not depend on a hub or cloud KMS. After the pods are Running (they stay `NotReady` until unsealed):

```sh
oc exec -n vault vault-0 -- vault operator init          # SAVE the unseal keys + root token securely
oc exec -n vault vault-0 -- vault operator unseal <key>  # x3 (threshold), on each pod
```

A **Shamir hub** that is *also* the transit provider: do the ceremony above, then put its root/admin token
in `secret/vault-bootstrap-token` (key `token`) so `policy-vault-transit-provider` can configure transit.

## Configuration

Settings live in `config.vault`, on a clusterset or a cluster. `_example.yaml` lists every key. Four
labels stay labels, because they place policies: `vault`, `vault-version`, `vault-seal-type` and
`vault-transit-provider`.

### Reaching Vault

Vault always gets a passthrough Route, `vault` in the `vault` namespace. A passthrough Route
presents Vault's own certificate, which covers only the in-cluster names (`vault.vault.svc`,
`vault-active` and the pod names) unless `config.vault.externalHostname` is set. Set it for any
client outside the cluster, not only for a transit provider: it becomes the Route host and is added
to the certificate, so TLS verification succeeds. Clients on the same cluster can use
`https://vault.vault.svc:8200` instead. External Secrets Operator on the same cluster also needs
egress to port 8200, which its operand NetworkPolicies block by default; see
[external-secrets-operator](../../stable/external-secrets-operator/README.md).

### Replaced labels

The settings below were labels. A label that is still set is applied, and `config.vault` wins over it.
The AutoShift ApplicationSet names each one still set, with where it is set, in a `# DEPRECATED`
comment and the `autoshift.io/deprecated-values` annotation. Move each to its key, then remove the
label.

| Label | `config.vault` key |
|---|---|
| `vault-tls-issuer` | `tlsIssuer` |
| `vault-storage-size` | `storageSize` |
| `vault-external-hostname` | `externalHostname` |
| `vault-transit-address` | `transit.address` |
| `vault-transit-key` | `transit.key` |
| `vault-transit-mount` | `transit.mount` |
| `vault-seal-kms-region` | `kms.region` |
| `vault-seal-kms-key-id` | `kms.keyId` |
| `vault-seal-kms-project` | `kms.project` |
| `vault-seal-kms-key-ring` | `kms.keyRing` |
| `vault-seal-kms-tenant-id` | `kms.tenantId` |
| `vault-seal-kms-vault-name` | `kms.vaultName` |

## Disconnected / air-gap

- **Seal choice**: use **`transit`** (two-tier — fleet-internal, no internet) or **`shamir`**. Cloud KMS
  (`awskms`/`gcpckms`/`azurekeyvault`) needs the cloud KMS API and does **not** work air-gapped. The
  `autoshift-ca` issuer is self-signed, so TLS trust needs no external CA.
- **Images**: mirror the certified images the chart uses. They are pulled by tag:
  - `registry.connect.redhat.com/hashicorp/vault:2.2.2-ubi` (server and injected agent) and
    `registry.connect.redhat.com/hashicorp/vault-k8s:1.8.0-ubi` (injector). They are in
    `scripts/known-additional-images.json` (key `vault`), so `scripts/generate-imageset-config.sh`
    adds them to the imageset when `vault: 'true'`, and `oc mirror` copies them to the mirror registry.
  - Add a **tag** redirect to `mirrorRegistry.tagMirrors` in your disconnected config
    (`source: registry.connect.redhat.com/hashicorp`). An ImageDigestMirrorSet does not redirect a
    pull by tag.
  - The init and transit-provider Jobs resolve their CLI image from the cluster's own `openshift/cli`
    ImageStream, which is a digest against the release payload and so follows your
    ImageDigestMirrorSet. Nothing more is needed. Set `config.images.cli` only to pin a different
    mirrored image.
- **Chart**: nothing to mirror. The chart is vendored in the repository, so the policy renders in Git
  mode and OCI mode without network access.

## Third-party charts

`manifests/vault/kustomization.yaml` renders the chart through a local wrapper chart,
`manifests/vault/chart/autoshift-vault/`, whose only dependency is the certified `vault` chart from
`https://charts.openshift.io`. The dependency is stored as the chart archive in the wrapper's `charts/`
directory, byte for byte the archive Red Hat publishes, so rendering never downloads anything.

The other way is a `repo:` on the `helmCharts` entry, shown in a comment at the top of the
kustomization. The chart is then downloaded each time the policy renders. In Git mode that happens on
every hub, whether or not the policy is placed anywhere, so a hub without access to the repository
reports the policy's Application as failed. Use it only when every hub can reach the repository.

## Versions and updating

Two **decoupled** version knobs:

| Knob | Where | Scope |
|---|---|---|
| **Helm chart** version | `manifests/vault/chart/autoshift-vault/Chart.yaml` dependency version, and the archive beside it | repository level, controls the deployment scaffolding |
| **Vault** release | `autoshift.io/vault-version` label, default `2.2.2` | per cluster, the server and the agent the injector adds to workloads |

The server and agent images are set by patches in the kustomization, from `autoshift.io/vault-version`
with `-ubi` appended. The injector image (`vault-k8s`) follows the chart. `versions.yaml` records all
three, and `TestVersionPins` fails when a file disagrees.

### Upgrade a running Vault

The chart's StatefulSet uses the `OnDelete` update strategy. A new release reaches the StatefulSet when
the policy is compliant, but each pod keeps its old image until it is deleted. Upgrade one pod at a
time, standbys first and the leader last, and wait for each to rejoin before the next:

`vault operator raft list-peers` needs a token that can read `sys/storage/raft/configuration`: the
root token from the initial ceremony, from the `vault-init` Secret if you have not removed it, or any
token whose policy grants that read. The listener uses the cluster's own CA, so pass it as well:

```sh
CA=/vault/userconfig/vault-tls/ca.crt
oc exec -n vault vault-0 -- env VAULT_CACERT=$CA VAULT_TOKEN=<token> vault operator raft list-peers   # find the leader
oc delete pod -n vault <standby>
oc exec -n vault <standby> -- env VAULT_CACERT=$CA vault operator unseal <key>   # Shamir only; auto-unseal needs nothing
```

Read the HashiCorp upgrade notes for every release between the two versions first.

### Bump the Vault release

Set `autoshift.io/vault-version` on the clusterset or cluster. To change the default, update
`versions.yaml` and every file it lists for the `vault` pin. Mirror the new image for disconnected
clusters.

### Bump the Helm chart version

1. Find the version in the certified repository and its image tags:
   `helm show values vault --repo https://charts.openshift.io --version <new> | grep -B1 -A2 -E 'repository:|tag:'`
2. Set the dependency version in `manifests/vault/chart/autoshift-vault/Chart.yaml`, then run
   `helm dependency update` in that directory. It replaces the archive and `Chart.lock`. Delete the old
   archive if it remains.
3. Check the archive is the certified one. Its sha256 must equal the `digest` that
   `https://charts.openshift.io/index.yaml` lists for that version.
4. Update the `vault-chart`, `vault` and `vault-k8s` values in `versions.yaml`, then every file
   `make test` names.
5. Run `make test`, and render the policy with `scripts/pg-render.sh policies/certified/vault` to read
   the diff. A field the new chart drops is not removed from clusters by a `musthave` policy, and a
   rejected update reports NonCompliant.
