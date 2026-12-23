# quay AutoShift Policy

## Overview

Installs the Red Hat Quay operator, deploys a `QuayRegistry`, and optionally provisions its
databases through CloudNativePG. Label and `config.quay` reference lives in
[docs/values-reference.md](../../../docs/values-reference.md).

Enable it with `quay: 'true'` in a clusterset or cluster values file. Everything else is optional
and the shipped defaults reproduce a single all-managed registry.

## Before you start

Everything except credentials is declared in values files. You create by hand only what carries a
secret, plus the operators Quay depends on.

| You need | When | How |
|---|---|---|
| Object storage | Always | `odf: 'true'` with `odf-multi-cloud-gateway: 'standalone'` for the object gateway only, `odf: 'true'` alone for full ODF, or [your own bucket](#2-decide-where-images-are-stored), which needs no ODF |
| CloudNativePG | `quay-db-mode: managed` | `cloudnative-pg: 'true'` |
| cert-manager and an issuer | Only if you set `config.quay.tls` | `cert-manager: 'true'`. The policy emits the `Certificate` only when the named issuer already exists. `policy-quay-tls-issuer` reports if it does not |
| ODF | `quay-db-backups: 'true'` | Backups go to a NooBaa bucket through an ObjectBucketClaim |
| Cluster Observability Operator | `quay-dashboard: 'true'` | `coo: 'true'`, which serves the Perses dashboard |

## Getting started

### 1. Pick a database mode

`autoshift.io/quay-db-mode` decides which policies land on the cluster:

| Mode | Runs PostgreSQL | Also needs |
|---|---|---|
| `bundled` (default) | The Quay Operator | Nothing |
| `managed` | CloudNativePG, as `quay-db` and `clair-db` | `cloudnative-pg: 'true'`, and unlocks `quay-db-backups` |
| `external` | You | `DB_URI` and `clair-config.yaml`, supplied in the Secret in step 3. See [External PostgreSQL](#external-postgresql) |

For a production registry, see [High availability](#high-availability) before you choose.

Choose the mode before the registry first deploys. Changing it later moves no data and creates no
schema: the Quay Operator creates the schema with its upgrade Job, which runs at first deployment
and on a version change, not when the database changes. A registry switched to an empty database
crash-loops on a missing table, and its repositories and users stay in the old database. To change
modes on a running registry, scale Red Hat Quay down, dump the old database, restore it into the
new one, then change the label.

In `managed` mode both databases run the CloudNativePG Operator's default PostgreSQL image. Red Hat
tests Red Hat Quay 3.18 against PostgreSQL 13 to 17, and the Operator default can be newer. To pin a
tested major, set `config.quay.dbImage`, for example
`ghcr.io/cloudnative-pg/postgresql:17.11-system-trixie`. Set it before the first deployment:
the Operator records its default in the cluster when it creates it, and rejects a lower major later.

### 2. Decide where images are stored

The Quay Operator manages object storage by default. Managed storage needs the `ObjectBucketClaim`
API, which is provided by NooBaa or by Red Hat OpenShift Data Foundation, so the full Ceph stack is
not required.

The lighter option is the object gateway on its own:

```yaml
labels:
  odf: 'true'
  odf-multi-cloud-gateway: 'standalone'
```

That deploys a NooBaa-only `StorageCluster` with no Ceph block or file storage. Set
`odf-multi-cloud-gateway: 'standard'` for full OpenShift Data Foundation instead. The two are
entitled differently, so pick the one your subscription covers. Either satisfies Quay, because both
create `ocs-storagecluster`, which is what the readiness gate Quay depends on checks.

To use your own bucket instead, on AWS S3 or any S3-compatible service, no OpenShift Data Foundation is
needed. Create a Secret with the credentials on the cluster that runs Quay:

```bash
oc create namespace quay-enterprise
oc create secret generic quay-s3 -n quay-enterprise \
  --from-file=access_key_id=./access-key --from-file=access_key_secret=./secret-key
```

Then name it, and the bucket, in your values file:

```yaml
config:
  quay:
    objectStorage:
      sourceSecretRef:
        name: quay-s3
      bucket: 'quay-registry'
      region: 'us-east-2'                   # required for AWS S3
      # endpoint: 'https://s3.example.com'  # any other S3 service
```

- **Existing Secrets work as they are.** The usual key names are recognized, `AWS_ACCESS_KEY_ID` and
  `AWS_SECRET_ACCESS_KEY` included, so the Secret of an `ObjectBucketClaim` works too. For other names, set
  `accessKeyIdKey` and `secretAccessKeyKey` in `sourceSecretRef`.
- **The Secret can also hold the bucket, endpoint and region**, as `bucketnames`, `endpoint` and `region`.
  A value set in `objectStorage` wins.
- **Clients download image layers directly from the bucket**, so they must be able to reach the endpoint.
  For an endpoint that only the cluster can reach, set `config.quay.config.FEATURE_PROXY_STORAGE: true`,
  and Quay serves the layers itself. This is the default when the endpoint is a Service address, such as
  `s3.openshift-storage.svc`.
- **A private certificate authority** for the endpoint goes in the `configSecretRef` Secret of step 3, as
  an `extra_ca_cert_<name>.pem` key.
- **Missing input stops the deployment.** `policy-quay-deploy` reports what is missing and leaves the
  configuration of a running registry as it is.

For Azure Blob Storage, Google Cloud Storage, AWS Security Token Service or driver options, set
`components.objectstorage: false` and supply `DISTRIBUTED_STORAGE_CONFIG` in the Secret in step 3 instead.
It takes precedence over `objectStorage`. Changing where images are stored does not move existing images.

Managed and unmanaged components are explained
in [Introduction to the Red Hat Quay Operator](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/deploying_the_red_hat_quay_operator_on_openshift_container_platform/operator-concepts).

### 3. Create the configuration Secret

Non-sensitive keys go in `config.quay.config` in your values file. Anything secret goes in a Secret
you create on the cluster, because values files live in git. AutoShift merges that Secret into the
config bundle last, so it wins over everything declared in values.

This is where `DISTRIBUTED_STORAGE_CONFIG`, when you write it yourself, `DB_URI` for `quay-db-mode: external`, and OIDC client
secrets belong.

`policy-quay-deploy` creates the `quay-enterprise` namespace, so create it yourself first if you
want the Secret in place before Quay rolls out. The policy adopts an existing namespace.

```bash
oc create namespace quay-enterprise

cat > /tmp/quay-secrets.yaml <<'EOF'
DISTRIBUTED_STORAGE_CONFIG:
  default:
    - RadosGWStorage
    - access_key: '<key>'
      secret_key: '<secret>'
      bucket_name: 'quay-registry'
      hostname: 's3.example.com'
      is_secure: true
      port: 443
      storage_path: /datastorage/registry
DISTRIBUTED_STORAGE_PREFERENCE:
  - default
EOF

oc create secret generic quay-config-extra -n quay-enterprise \
  --from-file=config.yaml=/tmp/quay-secrets.yaml
rm -f /tmp/quay-secrets.yaml
```

Then point at it from your values file:

```yaml
config:
  quay:
    configSecretRef:
      name: quay-config-extra
      namespace: quay-enterprise
      key: config.yaml
```

The file is a `config.yaml` fragment, not a whole configuration. Field names and accepted values are
in [Required configuration fields](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/configure_red_hat_quay/config-fields-required-intro).

### 4. Enable Quay

```yaml
labels:
  quay: 'true'
  # only when quay-db-mode is managed
  cloudnative-pg: 'true'
  quay-db-mode: 'managed'
```

Everything else is optional, and the shipped defaults produce a single all-managed registry.

### 5. Watch it come up

```bash
oc get policy -n policies-<release> | grep -E 'quay|cnpg'
oc get quayregistry registry -n quay-enterprise
oc get pods -n quay-enterprise
oc get route registry-quay -n quay-enterprise -o jsonpath='{.spec.host}{"\n"}'
```

`policy-quay-test` stays NonCompliant until the `QuayRegistry` reports available with every
component created, so it is the one to watch.

### 6. Sign in

No user exists yet. Creating the first one is an API-only operation in Red Hat Quay, so it happens
either through OIDC or through a one-time API call. Both paths are in [No Jobs](#no-jobs).

## High availability

The shipped defaults are not highly available. The registry pods scale, but the databases each run
as a single pod.

| Component | Default | For high availability |
|---|---|---|
| `quay`, `clair`, `mirror` | Scaled by the horizontal pod autoscaler the Quay Operator manages | Keep the autoscaler. To pin replica counts instead, set `overrides.<kind>.replicas` and `components.horizontalpodautoscaler: false` together |
| `postgres`, `clairpostgres` | One PostgreSQL pod each | `quay-db-mode: managed` for two CloudNativePG clusters, or `quay-db-mode: external` for databases you run |
| `redis` | One pod | Keep it. Red Hat Quay keeps only ephemeral data in Redis, so it does not need high availability. While it is down, build logs, builders, garbage collection and user events are unavailable, and the registry API keeps serving |
| `objectstorage` | An `ObjectBucketClaim` | Full OpenShift Data Foundation, or your own bucket through `objectStorage.sourceSecretRef` |

The Quay Operator spreads the `quay`, `clair`, and `mirror` pods across nodes but not across zones,
so every replica of a component can land in one zone. Set `config.quay.zoneSpread: true` to prefer
separate zones as well:

```yaml
config:
  quay:
    zoneSpread: true
```

The preference is soft: a single-zone cluster still schedules every pod, and the autoscaler can add
more pods than there are zones. An explicit `overrides.<kind>.affinity` replaces it for that
component, and replaces the Quay Operator's node spreading too, so include a hostname term in your
own.

### Infra nodes

Red Hat Quay is an infrastructure workload, so it can run on infra nodes, which need no additional
OpenShift subscription. Set `config.quay.infraNodes: true` alongside the `infra-nodes` label:

```yaml
config:
  quay:
    infraNodes: true
```

AutoShift then annotates the `quay-enterprise` namespace with an `openshift.io/node-selector` for
`node-role.kubernetes.io/infra` and default tolerations for the infra taints, the method described in
[Deploying Red Hat Quay on infrastructure nodes](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/deploying_the_red_hat_quay_operator_on_openshift_container_platform/operator-deploy-infrastructure).
Every pod in the namespace follows it, including the CloudNativePG databases in `managed` mode.

- The annotations are written only while `infra-nodes` is set to a count other than `'0'` and at least
  one infra node is Ready, so pods are never pinned to nodes that do not exist.
- Pods move when they are next recreated. To move them at once, roll the deployments in
  `quay-enterprise`.
- Provision enough infra nodes, across zones, for the registry to stay available when one is drained.
- The Quay Operator itself stays where it is installed, in all namespaces mode, so the `monitoring`
  component keeps working. Red Hat's procedure installs the Operator into a single namespace on the
  infra nodes, which disables monitoring; AutoShift does not.

Turning `infraNodes` off does not move the pods back, because a policy cannot remove metadata from an
object. Remove the annotations by hand, then roll the deployments:

```bash
oc annotate namespace quay-enterprise openshift.io/node-selector- scheduler.alpha.kubernetes.io/defaultTolerations-
```

## Production settings

Keys in its `config.yaml` set how Red Hat Quay behaves. Put the non-sensitive ones in
`config.quay.config`; anything holding a credential goes in the Secret from step 3. The Quay
Operator reads the config bundle on every reconcile, so a change reaches the registry within about a
minute and restarts the Red Hat Quay pods one at a time.

The following clusterset or cluster values are a starting point for a production registry. Every
value is a choice, not a default: read the linked Red Hat documentation before you copy one.

```yaml
config:
  quay:
    zoneSpread: true
    overrides:
      clair:
        resources:
          requests:
            cpu: '2'
            memory: 4Gi
          limits:
            cpu: '4'
            memory: 16Gi
    config:
      # Time machine: how long a deleted or expired tag stays restorable before garbage collection
      # reclaims it. DEFAULT_TAG_EXPIRATION must be one of TAG_EXPIRATION_OPTIONS.
      DEFAULT_TAG_EXPIRATION: 2w
      TAG_EXPIRATION_OPTIONS:
        - 1d
        - 1w
        - 2w
        - 4w
      # Storage quotas: report usage per organization, and reject pushes once a namespace reaches
      # the system-wide default (1 TiB here).
      FEATURE_QUOTA_MANAGEMENT: true
      FEATURE_QUOTA_NOTIFICATIONS: true
      DEFAULT_SYSTEM_REJECT_QUOTA_BYTES: 1099511627776
      # Registry-wide auto-pruning: delete tags older than 90 days in every organization.
      FEATURE_AUTO_PRUNE: true
      DEFAULT_NAMESPACE_AUTOPRUNE_POLICY:
        method: creation_date
        value: 90d
      # Move action logs older than 30 days out of the database into object storage.
      # local_us is the storage location of the Operator-managed bucket; name your own location
      # instead when components.objectstorage is false.
      FEATURE_ACTION_LOG_ROTATION: true
      ACTION_LOG_ROTATION_THRESHOLD: 30d
      ACTION_LOG_ARCHIVE_LOCATION: local_us
      ACTION_LOG_ARCHIVE_PATH: archives/actionlogs
      # Must be longer than a rolling restart of the registry pods, or quota totals are recalculated
      # mid-rollout. 1800 is the Red Hat default.
      QUOTA_TOTAL_DELAY_SECONDS: 1800
      # Session cookies only over TLS, and links generated with https.
      SESSION_COOKIE_SECURE: true
      PREFERRED_URL_SCHEME: https
      # App-specific (CLI) tokens otherwise never expire.
      APP_SPECIFIC_TOKEN_EXPIRATION: 90d
```

| Setting | Why | Red Hat documentation |
|---|---|---|
| `zoneSpread` | Keeps one zone outage from taking every replica of a component | [High availability](#high-availability) |
| Clair `resources` | Clair uses about 3 GiB at steady state and more during a vulnerability database update, more than the 2 GiB request the Quay Operator sets. The autoscaler scales on 90% of the request, so the default keeps adding Clair pods. On a busy cluster the extra pods stay Pending, and the registry reports unavailable. A `resources` override replaces requests and limits together, so state both | [Horizontal Pod Autoscaling](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/deploying_the_red_hat_quay_operator_on_openshift_container_platform/advanced-configuration) |
| `DEFAULT_TAG_EXPIRATION`, `TAG_EXPIRATION_OPTIONS` | Garbage collection is on by default and needs no setting. These control how long deleted tags stay restorable, which is also how long Red Hat Quay keeps their storage | [Garbage collection](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/manage_red_hat_quay/garbage-collection) |
| `FEATURE_QUOTA_MANAGEMENT`, `DEFAULT_SYSTEM_REJECT_QUOTA_BYTES`, `FEATURE_QUOTA_NOTIFICATIONS` | Limits registry growth. The system-wide default rejects pushes, so set it to more than your largest organization needs | [Quota management and enforcement](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/manage_red_hat_quay/red-hat-quay-quota-management-and-enforcement) |
| `FEATURE_AUTO_PRUNE`, `DEFAULT_NAMESPACE_AUTOPRUNE_POLICY` | Deletes old tags in every organization, including new ones. The registry-wide worker runs every 24 hours. Pruned tags enter the time machine first | [Auto-pruning](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/manage_red_hat_quay/red-hat-quay-namespace-auto-pruning-overview), [registry-wide policy](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/manage_red_hat_quay/creating-registry-wide-auto-pruning-policy) |
| `FEATURE_ACTION_LOG_ROTATION` and `ACTION_LOG_*` | Keeps the audit log from growing the database without limit. For a registry with many logged operations, Red Hat recommends Elasticsearch or Splunk through `LOGS_MODEL`, whose credentials go in the Secret | [Action log storage fields](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/configure_red_hat_quay/config-fields-actionlog) |
| `QUOTA_TOTAL_DELAY_SECONDS` | Red Hat says it must be longer than a rolling deployment takes | [Quota management and enforcement](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/manage_red_hat_quay/red-hat-quay-quota-management-and-enforcement) |
| `SESSION_COOKIE_SECURE`, `PREFERRED_URL_SCHEME` | Red Hat recommends `SESSION_COOKIE_SECURE: true` for every installation that uses TLS, and `https` in most cases | [Component and feature configuration fields](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/configure_red_hat_quay/config-fields-optional-intro) |
| `APP_SPECIFIC_TOKEN_EXPIRATION` | Without it, tokens that users create for the command line never expire | [Component and feature configuration fields](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/configure_red_hat_quay/config-fields-optional-intro) |

Auto-pruning and a reject quota both delete or refuse content. Turn them on deliberately, and tell
the teams that push to the registry first. The full list of keys is in
[Component and feature configuration fields](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/configure_red_hat_quay/config-fields-optional-intro).

### Clair settings

The Quay Operator always writes Clair's full configuration itself and layers a `clair-config.yaml`
from the config bundle over it. AutoShift builds that overlay from two places, in this order:

1. `config.quay.clair` in your values file, for settings that are not secret.
2. A `clair-config.yaml` key in the Secret from step 3, for connection strings and anything else
   that holds a credential. It wins over `config.quay.clair`.

In `managed` mode the CloudNativePG connection is merged last and wins over both. Connection strings,
`auth.psk.key`, notifier broker credentials and tracing passwords are credentials, so they never go
in `config.quay.clair`.

On a disconnected cluster, Clair cannot reach the vulnerability databases it updates from, and its
updaters retry without end. Turn them off and load the data with `clairctl` instead:

```yaml
config:
  quay:
    clair:
      indexer:
        airgap: true
        scanner:
          repo:
            rhel-repository-scanner:
              repo2cpe_mapping_file: /data/repository-to-cpe.json
          package:
            rhel_containerscanner:
              name2repos_mapping_file: /data/container-name-repos-map.json
      matcher:
        disable_updaters: true
```

The two mapping files tell Clair which Red Hat repositories and products a package or container
image belongs to. Online, Clair downloads them from Red Hat; in air-gap mode it cannot, and every
scan of a RHEL-based image fails with `rhel: unable to create a mappingFile object`, which Quay
reports as a failed scan with no packages. The Clair image ships copies of both files under `/data`,
refreshed with each Red Hat Quay release, so point Clair at them as shown.

Other settings you might change:

| Setting | Default | Notes |
|---|---|---|
| `matcher.period` | `6h` | How often updaters fetch new vulnerability data |
| `matcher.update_retention` | `2` | Vulnerability database versions kept. 2 is the minimum that still lets updates be compared for notifications. Raise it only if the Clair database has room |
| `updaters.sets` | the default set | For RHEL content use `rhel-vex`, `clair.cvss` and `osv`. The 3.18 documentation still lists `rhel` and `rhcc`, which Clair in 3.18 no longer has: VEX replaced both, and unknown set names are ignored without an error. Setting a list runs only those updaters, which also gives the large `rhel-vex` load room to finish |
| `updaters.config.rhel-vex.compressed_file_timeout` | Clair's built-in limit | Time allowed to download and read Red Hat's compressed VEX archive. The first load is large, and when it runs out of time Clair logs `rhel-vex: context deadline exceeded`, stores nothing, and reports no vulnerabilities for Red Hat images. `30m` leaves room. Not in the Red Hat documentation |
| `indexer.layer_scan_concurrency` | `5` | Layers scanned in parallel per index request |

Large images can fill Clair's 20 GiB scratch volume and fail the Clair pods. Raise it with
`overrides.clair.volumeSize`, as in the `_example.yaml` clusterset file.

Then export the vulnerability data from a connected Clair instance and import it, as described in
[Clair in disconnected environments](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/vulnerability_reporting_with_clair_on_red_hat_quay/clair-disconnected-environments).
Repeat the import regularly, or vulnerability reports go stale.

The first import into an empty Clair database can be very slow (tens of records per second), because
PostgreSQL has no table statistics yet. Import a small bundle first, run `ANALYZE` on the Clair
database, then import the full bundle.

## External PostgreSQL

Use `quay-db-mode: external` when the databases run outside the cluster, for example on a
managed cloud database service. AutoShift marks the `postgres` and `clairpostgres` components
unmanaged, and you supply both connections. Red Hat Quay and Clair each need their own database,
and neither supports PgBouncer, so connect directly.

Prepare both databases before you set the mode:

- Enable the `pg_trgm` extension on the Red Hat Quay database with `CREATE EXTENSION IF NOT EXISTS pg_trgm;`.
  The schema migration fails without it. `managed` mode creates it for you.
- Do not share either database with other workloads. Red Hat Quay and Clair open many connections
  and can exhaust the PostgreSQL connection limit.
- Back up both databases yourself, and size their storage. The Quay Operator does neither for an
  external database, and `quay-db-backups` covers only `managed` mode.

Both connections go in the Secret from step 3, because they hold credentials:

| Key | Contents |
|---|---|
| `config.yaml` | A fragment with `DB_URI` for the Red Hat Quay database, plus any other sensitive keys |
| `clair-config.yaml` | The whole Clair configuration, with a `connstring` for the Clair database on `indexer`, `matcher` and `notifier`. Required, because the Quay Operator does not start Clair against an unmanaged database without it |
| `extra_ca_cert_<name>.pem` | Optional. The certificate authority of a database served by a private CA. The Operator mounts it in the Clair pods at `/run/certs/<name>.pem` |

AutoShift merges `config.yaml` into the config bundle and copies the other two keys into it
unchanged. It copies no other key from the Secret.

```bash
cat > /tmp/quay-secrets.yaml <<'EOF'
DB_URI: postgresql://quay:<password>@quay-db.example.com:5432/quay?sslmode=require
EOF

cat > /tmp/clair-config.yaml <<'EOF'
indexer:
  connstring: host=clair-db.example.com port=5432 dbname=clair user=clair password=<password> sslmode=verify-ca sslrootcert=/run/certs/db-ca.pem
  migrations: true
matcher:
  connstring: host=clair-db.example.com port=5432 dbname=clair user=clair password=<password> sslmode=verify-ca sslrootcert=/run/certs/db-ca.pem
  migrations: true
notifier:
  connstring: host=clair-db.example.com port=5432 dbname=clair user=clair password=<password> sslmode=verify-ca sslrootcert=/run/certs/db-ca.pem
  migrations: true
metrics:
  name: prometheus
EOF

oc create secret generic quay-config-extra -n quay-enterprise \
  --from-file=config.yaml=/tmp/quay-secrets.yaml \
  --from-file=clair-config.yaml=/tmp/clair-config.yaml \
  --from-file=extra_ca_cert_db-ca.pem=./db-ca.pem
rm -f /tmp/quay-secrets.yaml /tmp/clair-config.yaml
```

Then set the mode and point at the Secret:

```yaml
labels:
  quay: 'true'
  quay-db-mode: 'external'
config:
  quay:
    configSecretRef:
      name: quay-config-extra
```

If the reference, the Secret, `DB_URI` or, with Clair enabled, `clair-config.yaml` is missing,
`policy-quay-external-db` reports NonCompliant and names what is missing. The config bundle is still
written, and the Quay Operator reports the failure on the `QuayRegistry`, which keeps
`policy-quay-test` NonCompliant. Check it with:

```bash
oc get quayregistry registry -n quay-enterprise -o jsonpath='{.status.conditions}'
```

The policy reads the Secret each time it evaluates, so a rotated password reaches the config bundle
on the next evaluation. In `managed` mode AutoShift writes both connections from CloudNativePG, and
they win over the Secret: a `DB_URI` or Clair `connstring` left over from an external setup does not
keep either component on the old database. The rest of the Secret's `clair-config.yaml` still
applies, as described in [Clair settings](#clair-settings).

AutoShift adds keys to the config bundle but never removes them. After you delete an
`extra_ca_cert_*` key from the Secret, also remove it from `quay-registry-config-bundle`.

To verify the Red Hat Quay database certificate as well, rather than only encrypting the
connection, see [Certificate-based authentication between Red Hat Quay and SQL](https://docs.redhat.com/en/documentation/red_hat_quay/3/html/securing_red_hat_quay/cert-based-auth-quay-sql).
The Clair connection strings follow [Unmanaged Clair configuration](https://docs.redhat.com/en/documentation/red_hat_quay/3/html/vulnerability_reporting_with_clair_on_red_hat_quay/unmanaged-clair-configuration).

To skip vulnerability scanning instead, set `components.clair: false` and leave
`clair-config.yaml` out.

## Day 2 operations

What the registry owner has to understand and decide after the registry is running. Every setting
here is a `config.yaml` key in `config.quay.config` unless it says otherwise.

### Garbage collection

Garbage collection is on by default and needs no configuration. It runs continuously in the
registry pods, and Red Hat Quay has no command to start a run by hand.

| Setting | Default | What it decides |
|---|---|---|
| `DEFAULT_TAG_EXPIRATION` | `2w` | The time machine: how long a deleted or expired tag stays restorable. Its storage is reclaimed only after this window |
| `TAG_EXPIRATION_OPTIONS` | | The windows users can choose. Must include `DEFAULT_TAG_EXPIRATION` |
| `FEATURE_CHANGE_TAG_EXPIRATION` | `true` | Whether users and organizations can change the window |
| `PERMANENTLY_DELETE_TAGS` | `false` | Whether users can delete a tag from the time machine early |
| `GARBAGE_COLLECTION_FREQUENCY` | `30` | Seconds between garbage collection worker runs |
| `FEATURE_GARBAGE_COLLECTION`, `FEATURE_NAMESPACE_GARBAGE_COLLECTION`, `FEATURE_REPOSITORY_GARBAGE_COLLECTION` | `true` | Leave them on. With garbage collection off, deleted tags, repositories, namespaces and their layers are never removed |

What garbage collection does not reclaim:

- Anything still inside the time machine window.
- A blob that another manifest still references.
- Blobs from a push that is still within its temporary tag grace period. These go on the next run
  that an expired tag in the same repository triggers.

Red Hat Quay does not report how much space a run frees, and quota usage drops only after garbage
collection removes a manifest, so quota totals lag deletions. Watch the `quay_gc_iterations_total`
and `quay_gc_storage_blobs_deleted_total` metrics, and the
[alerts](#alerts), to see that it is working. Garbage collection takes its lock in Redis, so it
pauses while Redis is down. See [Red Hat Quay garbage collection](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/manage_red_hat_quay/garbage-collection).

To reclaim space on purpose, shorten the window, delete or auto-prune tags, and let garbage
collection run. Auto-pruning, quotas and log rotation are in [Production settings](#production-settings).

### Settings that quietly stop something

| Setting | Effect |
|---|---|
| `DISABLE_PUSHES: true` | Also stops garbage collection, so tags deleted in the meantime keep their storage until pushes are re-enabled |
| `ROBOTS_DISALLOW: true` | Breaks repository mirroring, which needs robot accounts |
| `FEATURE_RESTRICTED_USERS: true` without `RESTRICTED_USERS_WHITELIST` | Users who are not on a team cannot do basic tasks |
| `SSL_PROTOCOLS` or `SSL_CIPHERS` alone | With the `tls` component unmanaged, setting only one turns off the cluster TLS profile inheritance for both. Set both or neither |
| `DATABASE_SECRET_KEY` changed | Encrypted fields in the database, such as mirror credentials, can no longer be read. Never change it on a running registry |

Organization mirroring, new in 3.18, does not replicate deletions: the mirror keeps every tag it ever
copied, and grows until a quota or auto-pruning limits it. Repository mirroring does remove tags
that no longer match.

### Alerts

The Quay Operator's `monitoring` component exposes the registry metrics but alerts only on pods that
restart often. AutoShift adds a `PrometheusRule`, `autoshift-quay` in `quay-enterprise`, for the
Day 2 failures that otherwise go unnoticed:

| Alert | Fires when | Threshold key | Default |
|---|---|---|---|
| `QuayGarbageCollectionStalled` | A namespace or repository garbage collection queue has held items for the threshold | `garbageCollectionStalledFor` | `6h` |
| `QuayMirrorNotSynced` | Repositories configured for repository or organization mirroring have stayed unsynced for the threshold | `mirrorUnsyncedFor` | `2h` |
| `QuaySecurityScanStalled` | Images were pushed within the threshold and none were scanned. An idle registry does not fire it. Set more than `15m`, the time the alert waits before firing, because at `15m` a single push leaves the window as the wait ends | `scanStalledFor` | `1h` |

Each threshold is a Prometheus duration under `config.quay.alerts`, and `severity` sets the label on
all three:

```yaml
config:
  quay:
    alerts:
      severity: critical
      garbageCollectionStalledFor: 12h
      scanStalledFor: 4h
```

The defaults are starting points rather than Red Hat values. The rules render only while the
`monitoring` component is managed. Set `alerts.enabled: false` to remove them.

### Dashboard

Set `quay-dashboard: 'true'`, with `coo: 'true'` on the same cluster, to add a Red Hat Quay health
dashboard to the console under **Observe** > **Dashboards (Perses)**, project `quay-enterprise`. The
policy enables Perses in the Cluster Observability Operator's `monitoring` console plugin and adds
the dashboard with a datasource that reads cluster metrics:

| Row | Shows |
|---|---|
| Health | Registry and Clair pods available, Quay alerts firing, organization and repository counts |
| Traffic | Requests per second by status, p95 request latency, push throughput |
| Garbage collection | Queued namespace and repository garbage collection, iterations and blobs deleted per minute |
| Security scanning | Clair index and vulnerability-report requests per minute and their p95 time, scan queue |
| Mirroring and database | Repositories waiting to mirror, active mirror workers, database pool connections |

Every panel except the pod counts reads the metrics of the `monitoring` component, so those panels
are empty while it is unmanaged. The scan latency panels stay empty until an image has been scanned.
Setting the label back to `'false'` stops managing the dashboard but leaves it in place.

### Upgrades

- Each Quay Operator version deploys exactly one Red Hat Quay version, so the `quay-channel` label and
  `config.quay.versions` decide the registry version. Nothing on the `QuayRegistry` pins it.
- Red Hat Quay 3.18 upgrades directly from 3.15, 3.16 or 3.17. From anything older, upgrade one minor
  version at a time.
- With a customized `DATA_MODEL_CACHE_CONFIG` in the configuration bundle and `redis` managed, the
  upgrade to 5.0 stays on 3.18 and the `QuayRegistry` reports `RolloutBlocked` with `ConfigInvalid`.
  `policy-quay-test` reports it.
- You cannot roll back to an earlier minor version, because upgrades migrate the database schema.
  Back up before changing the channel.
- An upgrade runs the `quay-app-upgrade` and database upgrade pods first, for about 10 minutes, before
  the registry pods roll.
- With the `tls` component unmanaged, 3.18 inherits the cluster TLS security profile unless both
  `SSL_PROTOCOLS` and `SSL_CIPHERS` are set. Set both before upgrading if clients need the earlier
  protocols.

See [Upgrade Red Hat Quay](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/upgrade_red_hat_quay/operator-upgrade).

### Backup and restore

Restoring a registry needs four things. AutoShift backs up only the second, and only in `managed`
mode.

| What | Why it matters | Backed up by |
|---|---|---|
| `registry-quay-registry-managed-secret-keys` Secret | Holds `SECRET_KEY` and `DATABASE_SECRET_KEY`. Without them, a restored database cannot be decrypted | You |
| The Red Hat Quay database | Repositories, tags, users, permissions | `quay-db-backups: 'true'` in `managed` mode, otherwise you |
| Object storage | The image layers themselves | You |
| The config bundle and your values | The rest of the configuration | Git for values; you for the Secret from step 3 |

The Clair database does not need a backup. It can be recreated, at the cost of rescanning every image.

Export the keys Secret once after the first deployment, and again after any change to it, and store
it where you keep other credentials, outside the cluster:

```bash
oc get secret registry-quay-registry-managed-secret-keys -n quay-enterprise -o yaml \
  | grep -v -E '^\s+(creationTimestamp|resourceVersion|uid):' > quay-managed-secret-keys.yaml
```

Red Hat's procedure scales the `quay`, `clair` and `mirror` components to 0, with the autoscaler
unmanaged, before it dumps the database and copies the bucket, even when both are external services.
That gives a consistent copy. On Red Hat Quay 5.0, read-only mode gives one without the downtime:
pulls keep working and pushes are refused. The Operator manages the keys and restarts. Turn it on,
wait for the `ReadOnly` condition, back up, then turn it off:

```bash
oc patch quayregistry registry -n quay-enterprise --type=merge -p '{"spec":{"readOnly":true}}'
oc get quayregistry registry -n quay-enterprise \
  -o jsonpath='{.status.conditions[?(@.type=="ReadOnly")]}'
oc patch quayregistry registry -n quay-enterprise --type=merge -p '{"spec":{"readOnly":false}}'
```

AutoShift keeps the value set on the `QuayRegistry` while `config.quay.readOnly` is unset. Setting
`config.quay.readOnly` to `true` or `false` makes the values file decide, and the policy then reverts
a manual patch. With `REGISTRY_STATE: readonly` in the configuration bundle, the Operator reports
`ManualMigrationRequired` instead of entering this mode. See
[Enable read-only mode](https://docs.redhat.com/en/documentation/red_hat_quay/latest/administer-enable_read_only_mode_for_red_hat_quay_on_openshift). The scale-down procedure is in [Backing up and restoring Red Hat Quay on OpenShift](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/red_hat_quay_operator_features/backing-up-and-restoring-intro).

To restore onto a new cluster, apply the keys Secret to `quay-enterprise` before the registry first
deploys, restore the database and bucket, then let `policy-quay-deploy` create the `QuayRegistry`.

## Policies

| Policy | Placement | Purpose |
|---|---|---|
| `policy-quay-operator-install` | `quay` | Operator subscription |
| `policy-cnpg-quay` | `quay` + `cloudnative-pg` + `quay-db-mode: managed` | `quay-db` and `clair-db` CloudNativePG clusters |
| `policy-cnpg-quay-test` | same | Database readiness gate (inform) |
| `policy-quay-deploy` | `quay` + `quay-db-mode` not `managed` | Config bundle, certificate, `QuayRegistry` |
| `policy-quay-deploy-cnpg` | `quay` + `quay-db-mode: managed` | Same manifests, additionally gated on database readiness |
| `policy-quay-test` | `quay` | Registry readiness gate (inform) |
| `policy-quay-external-db` | `quay` + `quay-db-mode: external` | Reports a missing `configSecretRef`, Secret, `DB_URI` or `clair-config.yaml` (inform) |
| `policy-quay-tls-issuer` | `quay` | Reports when cert-manager TLS was requested but is not in effect (inform) |
| `policy-quay-configure` | `quay` | Console link, registry host ConfigMap, and the [alerts](#alerts) |
| `policy-quay-dashboard` | `quay` + `quay-dashboard` + `coo` | The Perses [dashboard](#dashboard) and the `monitoring` console plugin that serves it |
| `policy-cnpg-quay-backup` | `quay` + `quay-db-mode: managed` + `quay-db-backups` + `odf` | Scheduled backups to a NooBaa bucket |
| `policy-quay-remove-operands` | `quay: uninstall` or `uninstall-operands` | Deletes the `QuayRegistry` and any other top-level Quay operand |
| `policy-quay-operands-gone` | same | Inform. NonCompliant until every Quay operand is gone |
| `policy-quay-remove-operator` | `quay: uninstall` | Removes the operator once `policy-quay-operands-gone` is Compliant |

`policy-quay-deploy` and `policy-quay-deploy-cnpg` render the same manifests under mutually
exclusive placements, so exactly one lands on any cluster. The split exists so the database
readiness dependency applies only where CloudNativePG is actually in use.

## Removing Quay

Setting `quay: 'false'` stops managing Quay and removes nothing. To remove it, set the label to
`'uninstall'`, or to `'uninstall-operands'` to keep the operator:

```yaml
quay: 'uninstall'
```

The teardown deletes the `QuayRegistry`, waits until the operator has cleaned up everything the
registry ran, and only then removes the operator. Deleting the `QuayRegistry` deletes the registry,
its managed database and its managed object storage, so take a [backup](#backup-and-restore) first.

What stays: the `quay-enterprise` namespace, the configuration Secret, any CloudNativePG clusters,
and the CloudNativePG backup bucket claim that AutoShift creates, which belong to other operators.
The bucket claim behind managed object storage does not stay: the Quay Operator owns it, so it is
deleted with the `QuayRegistry`. The `QuayRegistry` custom resource
definition stays too. Set the label to `'false'` once the teardown policies report Compliant. How
the teardown works: [removing an operator](../../../docs/policy-behavior.md#removing-an-operator).

## No Jobs

This chart runs no Jobs. Earlier versions shipped a bootstrap Job that created a `quayadmin` user,
a `quaydevel` user, a `devel` organization, and an `example` repository, calling the registry API
with certificate verification disabled. That Job is gone, along with the sample content and the
`quayadmin` Secret it produced.

Creating the first user is an API-only operation in Red Hat Quay, so there are two supported paths.

**OpenID Connect (recommended).** Configure a provider in `config.quay.config` and list the
administrator user names in `config.quay.superUsers`. Superusers named in `config.yaml` before
deployment receive administrative access on first login with no bootstrap step.

**Manual bootstrap (proof of concept).** Set both flags, wait for the registry to roll out, then
call the endpoint once:

```yaml
config:
  quay:
    bootstrap:
      userInitialize: true
      xhrOnly: false
```

```bash
HOST=$(oc get route registry-quay -n quay-enterprise -o jsonpath='{.spec.host}')
curl -X POST "https://${HOST}/api/v1/user/initialize" \
  -H 'Content-Type: application/json' \
  --data '{"username":"quayadmin","password":"<choose-one>","email":"quayadmin@example.com","access_token":true}'
```

Store the returned `access_token` somewhere safe. The endpoint works once: it refuses to run after
any user exists, so leaving `userInitialize` on afterward has no effect. Red Hat's suggested
configuration for automation also keeps `BROWSER_API_CALLS_XHR_ONLY` false, because `true` blocks API
calls. See
[Automation configuration options](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/configure_red_hat_quay/config-preconfigure-automation-intro).

The endpoint cannot issue another token. For a new API token, sign in as `quayadmin`, select an
organization, and open **OAuth Applications**. Create an application, open it, and under **API Access
Tokens** click **Generate New Token**. Give the token a name, an expiration, and only the scopes it
needs; the superuser API needs the superuser access scope. Copy the secret then: Red Hat Quay does
not show it again. See
[Creating an OAuth 2 access token](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/red_hat_quay_api_guide/oauth2-access-tokens).

To get a token without the console, set `config.quay.bootstrap.programmatic: true`, a Technology
Preview feature in Red Hat Quay 3.18. On each start, Red Hat Quay writes an OAuth token for the first
user in `superUsers` to the Secret `registry-bootstrap-token`, under the key `token.json`. The token
expires after one hour by default. The user must already exist, so this does not replace the
first-user step. See
[Programmatic OAuth token provisioning](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/manage_red_hat_quay/programmatic-oauth-token-provisioning).

The `access_token` expires about 150 minutes after it is issued, as recorded in the Red Hat request
for enhancement [RFE-6177](https://issues.redhat.com/browse/RFE-6177). Use it for the setup that follows right
away, or create a long-lived token as described in
[Create the organization and robot accounts](#create-the-organization-and-robot-accounts).

## Pushing to this registry

Use robot accounts rather than human accounts for automation, and give each job its own account:

| Robot account | Used by | Access |
|---|---|---|
| `autoshift+release` | `make release`, to push the AutoShift charts | Writes to every repository in the organization |
| `autoshift+argocd` | Argo CD, to pull the AutoShift charts | Reads every repository in the organization, and nothing else |

Repository permissions in Red Hat Quay are set per repository, and new charts add repositories over
time. The write account therefore gets its access at the organization level, through a team with
the `creator` role, and both accounts get organization default permissions, which Red Hat Quay
applies to every repository created later.

### Create the organization and robot accounts

Red Hat Quay never creates organizations on push, so create the organization and both robot
accounts first, in the web console or through the API.

In the web console:

1. Log in as a superuser and create or open the organization, for example **autoshift**.
2. Select Robot Accounts, then Create Robot Account, for example `release`. The resulting account
   name is `autoshift+release`. Create `argocd` the same way.
3. Grant `autoshift+release` Write on the repositories it publishes, or Admin on the organization if
   it must create repositories on first push. Grant `autoshift+argocd` Read.
4. Open a robot account and select Credentials. The panel offers a Docker login command and a
   downloadable Kubernetes Secret.

Through the API, every call needs a superuser OAuth token. The `access_token` returned when you
created the first user works until it expires, about 150 minutes after it was issued. For anything
later, create a long-lived token in the web console:

1. Log in as a superuser, open the organization, and select Applications.
2. Select Create New Application, name it, and open it.
3. Select Generate Token, select the permissions the calls need (Administer Organization, Administer
   Repositories, Create Repositories, and superuser access), and select Authorize Application.
4. Copy the token. Red Hat Quay shows it only once.

Then set `QUAY_TOKEN` to that token and run the calls:

```bash
HOST=$(oc get route registry-quay -n quay-enterprise -o jsonpath='{.spec.host}')
API="https://${HOST}/api/v1"
ORG=autoshift
QUAY_TOKEN='<superuser OAuth token>'
AUTH="Authorization: Bearer ${QUAY_TOKEN}"
JSON='Content-Type: application/json'

# Organization
curl -sf -X POST "${API}/organization/" -H "$AUTH" -H "$JSON" \
  --data "{\"name\":\"${ORG}\",\"email\":\"${ORG}@example.com\"}"

# Robot accounts
curl -sf -X PUT "${API}/organization/${ORG}/robots/release" -H "$AUTH" -H "$JSON" \
  --data '{"description":"make release: pushes AutoShift charts"}'
curl -sf -X PUT "${API}/organization/${ORG}/robots/argocd" -H "$AUTH" -H "$JSON" \
  --data '{"description":"Argo CD: pulls AutoShift charts (read only)"}'

# Write account: organization-level team that may create repositories
curl -sf -X PUT "${API}/organization/${ORG}/team/releasers" -H "$AUTH" -H "$JSON" \
  --data '{"role":"creator","description":"Creates repositories on push"}'
curl -sf -X PUT "${API}/organization/${ORG}/team/releasers/members/${ORG}+release" -H "$AUTH"

# Default permissions for every repository created from now on
curl -sf -X POST "${API}/organization/${ORG}/prototypes" -H "$AUTH" -H "$JSON" \
  --data "{\"role\":\"write\",\"delegate\":{\"kind\":\"user\",\"name\":\"${ORG}+release\"}}"
curl -sf -X POST "${API}/organization/${ORG}/prototypes" -H "$AUTH" -H "$JSON" \
  --data "{\"role\":\"read\",\"delegate\":{\"kind\":\"user\",\"name\":\"${ORG}+argocd\"}}"
```

A repository pushed by `autoshift+release` is private, the release account becomes its
administrator, and `autoshift+argocd` gets read on it. The `write` default permission covers
repositories that someone else creates first.

Default permissions apply only to repositories created after them. For a repository that already
exists, grant the account directly:

```bash
curl -sf -X PUT "${API}/repository/${ORG}/<repository>/permissions/user/${ORG}+argocd" \
  -H "$AUTH" -H "$JSON" --data '{"role":"read"}'
```

Read a robot token back at any time:

```bash
RELEASE_TOKEN=$(curl -sf "${API}/organization/${ORG}/robots/release" -H "$AUTH" | jq -r .token)
```

### Log in to Quay with Podman and Helm

Log in as the release robot account, with its own token rather than the superuser token:

```bash
podman login "$HOST" -u "${ORG}+release" -p "$RELEASE_TOKEN"
helm registry login "$HOST" -u "${ORG}+release" -p "$RELEASE_TOKEN"
```

### Let Argo CD pull the charts

Argo CD reads registry credentials from a `repo-creds` Secret whose URL starts with `oci://`. Use
the read account:

```bash
cat <<EOF | oc apply -f -
apiVersion: v1
kind: Secret
metadata:
  name: autoshift-oci-creds
  namespace: openshift-gitops
  labels:
    argocd.argoproj.io/secret-type: repo-creds
stringData:
  type: helm
  url: oci://${HOST}/${ORG}
  enableOCI: "true"
  username: ${ORG}+argocd
EOF
oc set data secret/autoshift-oci-creds -n openshift-gitops \
  --from-file=password=<(curl -sf "${API}/organization/${ORG}/robots/argocd" -H "$AUTH" | jq -j .token)
```

The registry route usually carries the cluster wildcard certificate. If that certificate comes from
a private certificate authority, Argo CD also needs it. Both steps, and the second credential that
`install-autoshift.sh` needs, are in
[Private registry authentication](../../../docs/releases.md#private-registry-authentication).

## Trusting the registry across the cluster

Pulling images from this registry on every node needs two things: credentials in the global pull
secret, and trust for the registry certificate.

**Certificate trust** is already handled when the registry is used as a mirror. The
`disconnected-mirror` policy writes `config.disconnected.mirrorRegistry.ca` into the
`autoshift-registry-ca` ConfigMap in `openshift-config` and points
`image.config.openshift.io/cluster` at it. Set `config.disconnected.mirrorRegistry.host` to the
registry route and supply the certificate authority through `ca` or `caRef`. If the registry
certificate comes from a public authority, no trust configuration is required.

**Credentials** are not managed by AutoShift. Add the robot account to the global pull secret:

```bash
HOST=$(oc get route registry-quay -n quay-enterprise -o jsonpath='{.spec.host}')
oc get secret/pull-secret -n openshift-config \
  --template='{{index .data ".dockerconfigjson" | base64decode}}' > /tmp/pull-secret.json
oc registry login --registry="$HOST" \
  --auth-basic='autoshift+argocd:<robot-token>' --to=/tmp/pull-secret.json
oc set data secret/pull-secret -n openshift-config \
  --from-file=.dockerconfigjson=/tmp/pull-secret.json
rm -f /tmp/pull-secret.json
```

The Machine Config Operator distributes the updated secret to every node. Watch the rollout and
confirm the pools settle before relying on the new credentials:

```bash
oc get mcp -w
```

> [!NOTE]
> Whether this rollout restarts nodes depends on the OpenShift version. Check the release
> documentation for your version before running it on a production cluster, and schedule it
> accordingly.

Use a robot account with read permission only for the global pull secret. The account that pushes
releases should not be the account every node authenticates with.

## Upgrading from the earlier chart

Removing a manifest from a policy does not delete the object it created, so the bootstrap Job and
its supporting resources survive an upgrade. Remove them once:

```bash
oc delete job create-admin-user -n quay-enterprise --ignore-not-found
oc delete serviceaccount create-admin-user -n quay-enterprise --ignore-not-found
oc delete role create-admin-user -n quay-enterprise --ignore-not-found
oc delete rolebinding create-admin-user -n quay-enterprise --ignore-not-found
```

The `quayadmin`, `quaydevel`, `quay-pull-secret`, and `quay-integration` Secrets that the Job
created are also left behind. Keep them if something still consumes those credentials, otherwise
delete them.

The upgrade rewrites the config bundle to the secure defaults, which disables the unauthenticated
first user endpoint. Confirm you have another way in, through OpenID Connect or an existing
account, before upgrading a registry whose only administrator was created by the old Job.

> [!IMPORTANT]
> Switching `quay-db-mode` from `bundled` to `managed` provisions empty databases. It is a
> migration, not a live cutover: Red Hat Quay will not start against an empty schema that holds no
> registry data. Move the data with PostgreSQL tooling, or make the switch on a new registry.


## Red Hat documentation

- [Deploying the Red Hat Quay Operator on OpenShift Container Platform](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/deploying_the_red_hat_quay_operator_on_openshift_container_platform/index)
- [Introduction to the Red Hat Quay Operator](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/deploying_the_red_hat_quay_operator_on_openshift_container_platform/operator-concepts), for managed compared with unmanaged components and the config bundle Secret
- [Configure Red Hat Quay](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/configure_red_hat_quay/index)
- [Required configuration fields](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/configure_red_hat_quay/config-fields-required-intro), including object storage and database fields
- [Automation configuration options](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/configure_red_hat_quay/config-preconfigure-automation-intro), for `SUPER_USERS`, `FEATURE_USER_INITIALIZE` and `BROWSER_API_CALLS_XHR_ONLY`
- [Configuring OIDC for Red Hat Quay](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/manage_red_hat_quay/configuring-oidc-authentication)
- [Manage Red Hat Quay](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/manage_red_hat_quay/index), for garbage collection, quotas, auto-pruning and other Day 2 tasks
- [Vulnerability reporting with Clair on Red Hat Quay](https://docs.redhat.com/en/documentation/red_hat_quay/3.18/html/vulnerability_reporting_with_clair_on_red_hat_quay/index)
