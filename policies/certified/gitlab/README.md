# GitLab Policy

Deploys GitLab on OpenShift with configurable backends for PostgreSQL, Redis, and object storage.

## Prerequisites

### Required Operators

| Operator | Label | Catalog | Required When |
|----------|-------|---------|---------------|
| GitLab | `gitlab: 'true'` | certified-operators | Always |
| CloudNativePG | `cloudnative-pg: 'true'` | certified-operators | db-mode: managed |
| OpenShift Data Foundation | `odf: 'true'` | redhat-operators | object-storage-mode: managed |

> **Note:** Cert-manager is not required when using edge-terminated routes (the default). OpenShift's router handles TLS termination. GitLab's `installCertmanager` is set to `false`.

> **Note:** GitLab chart 10.x (GitLab Operator 3.5) defaults to the Gateway API and disables Ingress. The policy sets `global.gatewayApi.enabled: false`, `global.ingress.enabled: true` and `global.ingress.tls.enabled: false`, so OpenShift creates edge-terminated Routes from the chart's Ingress objects. OpenShift does not install the `TCPRoute` CRD that the chart's Gateway API path requires.

### Secrets for External Mode

When using `external` mode for any service, create the corresponding secret on the target cluster before enabling.

**External PostgreSQL:**
```bash
oc create namespace gitlab-system
oc create secret generic gitlab-db-app \
  -n gitlab-system \
  --from-literal=host="my-postgres.example.com" \
  --from-literal=port="5432" \
  --from-literal=username="gitlab" \
  --from-literal=password="<password>" \
  --from-literal=dbname="gitlabhq_production"
```

**External Redis:**
```bash
oc create secret generic gitlab-redis-password \
  -n gitlab-system \
  --from-literal=redis-password="<password>"
```

Set the host via label: `gitlab-redis-host: 'my-redis.example.com'`

**External Object Storage:**
```bash
oc create secret generic gitlab-object-storage-connection \
  -n gitlab-system \
  --from-literal=connection="$(cat <<'EOF'
provider: AWS
region: us-east-1
aws_access_key_id: <key>
aws_secret_access_key: <secret>
aws_signature_version: 4
host: s3.example.com
endpoint: https://s3.example.com
path_style: true
EOF
)"

# Also create a ConfigMap with the bucket name
oc create configmap gitlab-objectstorage \
  -n gitlab-system \
  --from-literal=BUCKET_NAME="my-gitlab-bucket"
```

## Service Modes

Each backend defaults to `managed`. Override per-cluster via labels.

| Label | Values | Default | Description |
|-------|--------|---------|-------------|
| `gitlab-db-mode` | managed / external / bundled | managed | PostgreSQL backend |
| `gitlab-redis-mode` | managed / external / bundled | managed | Redis backend |
| `gitlab-object-storage-mode` | managed / external / bundled | managed | Object storage backend |

| Mode | Behavior |
|------|----------|
| **managed** | AutoShift deploys CNPG/Redis Sentinel/NooBaa (requires their operators) |
| **external** | User provides connection secrets (see above) |
| **bundled** | GitLab's built-in components (not recommended for production) |

If `managed` is set but the required operator is not enabled, GitLab falls back to bundled automatically.

## Policy Chain

```
gitlab-operator-install + cert-manager-operator-install
├── gitlab-redis (managed mode: Redis Sentinel HA, 3+3 pods)
├── cnpg-gitlab (managed mode: HA PostgreSQL)
│   └── cnpg-gitlab-pooler (PgBouncer RW + RO)
├── gitlab-object-storage (managed mode: NooBaa OBC)
└── gitlab-instance (configures GitLab CR based on mode labels)
    └── gitlab-instance-ready (inform - checks GitLab phase: Running)
```

## Labels

```yaml
# Required
gitlab: 'true'
gitlab-subscription-name: gitlab-operator-kubernetes
gitlab-channel: stable
gitlab-source: certified-operators
gitlab-source-namespace: openshift-marketplace

# Service modes (default: managed)
# gitlab-db-mode: 'managed'
# gitlab-redis-mode: 'managed'
# gitlab-object-storage-mode: 'managed'

# External mode overrides
# gitlab-db-host: 'my-postgres.example.com'
# gitlab-redis-host: 'my-redis.example.com'
# gitlab-redis-port: '6379'

# ArgoCD integration
# gitlab-argocd-integration: 'true'       # Create credential template for all GitLab repos

# Gitaly HA (Praefect)
# gitlab-gitaly-ha: 'true'              # Enable Praefect HA for git storage (default: false)
# gitlab-praefect-replicas: '3'         # Praefect proxy replicas (default: 3)
# gitlab-gitaly-replicas: '3'           # Gitaly replicas per virtual storage (default: 3)

# Storage classes (optional — omit to use cluster default)
# gitlab-gitaly-storage-class: 'ocs-storagecluster-cephfs'  # StorageClass for Gitaly PVC; use RWX class to avoid Multi-Attach errors on multi-node clusters
# gitlab-redis-storage-class: 'ocs-storagecluster-cephfs'   # StorageClass for bundled Redis PVC (only when gitlab-redis-mode: bundled)

# Database sizing
# gitlab-db-instances: '2'              # PostgreSQL replicas (default: 2)
# gitlab-db-pooler-instances: '2'       # PgBouncer replicas (default: 2)

# Component replica scaling (HPA min/max)
# gitlab-webservice-min-replicas: '2'   # default: 2
# gitlab-webservice-max-replicas: '4'   # default: 4
# gitlab-sidekiq-min-replicas: '2'      # default: 2
# gitlab-sidekiq-max-replicas: '4'      # default: 4
# gitlab-shell-min-replicas: '2'        # default: 2
# gitlab-shell-max-replicas: '4'        # default: 4

# Database backups (requires managed db mode + odf)
# gitlab-db-backups: 'true'
```

### Config (in clusterset values under `config.gitlab`)

Values that contain `/` or spaces cannot be Kubernetes labels. Set these in the `config` block:

```yaml
hubClusterSets:
  hub:
    config:
      gitlab:
        dbBackupSchedule: '0 2 * * *'              # Cron schedule for CNPG base backups
        dbBackupRetention: '30d'                   # Backup retention period
        dbImage: 'ghcr.io/cloudnative-pg/postgresql:18-system-trixie'  # required for a new database; see below
        dbPoolerImage: ''                          # PgBouncer image for both Poolers; empty = Operator default
        dbPrimaryUpdate: 'unsupervised'            # supervised = wait for a manual primary switchover
        imageTagSuffix: ''                         # '-fips' selects GitLab's FIPS images (FIPS-mode clusters)
        chartVersion: ''                           # GitLab chart version; empty = the one the Operator's CSV names
```

`dbImage` is required to create `gitlab-db`. GitLab supports PostgreSQL 17 and 18, and CloudNativePG 1.31 and later create PostgreSQL 19 when no image is named, so the policy fails with a message instead. An existing database keeps the image it was created with; change `dbImage` only in a maintenance window, because a new major runs an offline in-place upgrade.

`chartVersion` sets the GitLab chart version a new `GitLab` is created with. Left empty, the policy uses the version the installed Operator's CSV names in its `alm-examples`. GitLab Operator 3.6.4 and later leave that empty, and the Operator rejects a `GitLab` with no chart version, so on those the policy fails with a message until `chartVersion` names one the Operator supports. The policy applies that version to an existing `GitLab` too, so an Operator upgrade whose `alm-examples` names a newer chart upgrades GitLab. Each Operator release supports only its own few chart versions, so on 3.6.4 and later set `chartVersion` to a supported one with every Operator upgrade, or the existing `GitLab` stops reconciling. Move one minor at a time.

`imageTagSuffix` sets the chart's `global.image.tagSuffix`. On a cluster installed in FIPS mode, set it to `-fips` so every GitLab component runs GitLab's FIPS images. It is a config value rather than a label because label values must start with a letter or digit.

## Managed Mode Details

### Redis Sentinel HA
- 3 Redis pods (1 master + 2 replicas) with AOF persistence
- 3 Sentinel pods for automatic failover
- Uses `rhel9/redis-7` image sourced dynamically from the OpenShift GitOps operator's `ARGOCD_REDIS_IMAGE` env var. The GitOps operator ships this as a `relatedImage` in its CSV, so oc-mirror captures it automatically — no separate image mirroring config needed for disconnected environments

### CloudNativePG PostgreSQL
- HA cluster with configurable instance count (`gitlab-db-instances` label, default: 2)
- PgBouncer connection pooling (RW + RO)
- TLS enabled by default (autogenerated certificates)
- Optional scheduled backups to NooBaa S3

### NooBaa Object Storage
- Auto-provisions ObjectBucketClaim
- Injects OpenShift service CA for TLS trust
- Single bucket with per-feature prefixes

### Gitaly HA (Praefect) — `gitlab-gitaly-ha: 'true'`

By default GitLab runs a single Gitaly pod for git repository storage — a single point of failure. Enabling Praefect replaces it with a replicated setup:

- **Praefect** (`gitlab-praefect-replicas`, default 3) — gRPC proxy layer that handles write fanout and read distribution across Gitaly nodes
- **Gitaly StatefulSet** (`gitlab-gitaly-replicas`, default 3) — replicated git storage nodes, one per virtual storage replica
- **Praefect database** — a `praefect_production` database is created in the existing CNPG cluster by using the `gitlab` user. No new CNPG cluster or secrets are required.

When enabled, Praefect intercepts all git operations from GitLab Rails/Sidekiq. Writes are replicated to all healthy Gitaly nodes. If a Gitaly node fails, Praefect automatically routes to a replica. The Praefect DB tracks replication state and manages failover.

```bash
# Verify Praefect can reach all Gitaly nodes
oc exec -n gitlab-system gitlab-praefect-0 -- \
  /usr/local/bin/praefect -config /etc/gitaly/config.toml dial-nodes

# Check replication status
oc exec -n gitlab-system gitlab-praefect-0 -- \
  /usr/local/bin/praefect -config /etc/gitaly/config.toml list-storages
```

## Troubleshooting

### CNPG Backup / WAL Archiving

The `policy-cnpg-gitlab-backup` policy creates a `gitlab-db-backup-ca` Secret containing the OpenShift service-serving-signer CA. CNPG's `endpointCA` field is a `SecretKeySelector` — it can only reference a Secret, not a ConfigMap. The `openshift-service-ca` ConfigMap (injected by the service CA annotation) is used as the source and the content is copied into the Secret so CNPG can pass `--ca-certificate` to barman for S3 SSL validation.

If WAL archiving fails with `[Errno 2] No such file or directory` or SSL errors, check:
```bash
oc get secret gitlab-db-backup-ca -n gitlab-system
oc get cluster.postgresql.cnpg.io gitlab-db -n gitlab-system -o jsonpath='{.status.conditions}'
```

```bash
# Check all GitLab policies
oc get policy -A | grep gitlab

# Check GitLab CR status
oc get gitlab gitlab -n gitlab-system -o jsonpath='{.status}'

# Check pod health
oc get pods -n gitlab-system

# Check CNPG cluster
oc get cluster.postgresql.cnpg.io -n gitlab-system

# Check Redis Sentinel
oc exec -n gitlab-system gitlab-redis-sentinel-0 -- redis-cli -p 26379 sentinel masters

# Force policy re-evaluation
oc annotate policy <name> -n policies-autoshift \
  policy.open-cluster-management.io/trigger-update="$(date +%s)" --overwrite
```

## Removing the operator
Set `autoshift.io/gitlab` to `uninstall-operands` to delete the operator's top-level custom
resource instances and keep the operator, or to `uninstall` to delete them and then remove the
operator. Children that the operator's own kinds own are removed by their parent and waited for.
Instances that another operator owns or manages are left alone. `false` removes nothing. Deleting an
operand deletes what it runs, including its data.

| Policy | Runs on | Does |
|---|---|---|
| `policy-gitlab-remove-operands` | `uninstall`, `uninstall-operands` | Deletes every top-level operand |
| `policy-gitlab-operands-gone` | `uninstall`, `uninstall-operands` | Inform. NonCompliant until the top-level operands and their children are gone |
| `policy-gitlab-remove-operator` | `uninstall` | Removes the operator once `operands-gone` is Compliant |

Set the label to `false` once the teardown finishes. The custom resource definitions stay. See
[removing an operator](../../../docs/policy-behavior.md#removing-an-operator).

`tools/testdata/gitlab-uninstall.yaml` gives the validation suite an operand to
discover. Replace its placeholder kind with one this operator's cluster service version owns.
