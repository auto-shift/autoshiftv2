# AutoShift values reference

## Values file architecture

AutoShift uses a **composable values file** pattern. Instead of a single monolithic values file, configuration is split into focused files under `autoshift/values/` that you combine in your ArgoCD Application:

```
autoshift/values/
  global.yaml                        # Shared config: git repo, branch, dryRun
  clustersets/
    _example.yaml                    # Reference: ALL clusterset options (hub and managed)
    hub.yaml                         # Hub clusterset: full enterprise profile
    hub-hardened.yaml                # Layered on top of hub.yaml: compliance posture applied rather than only reported
    hub-ambient.yaml                 # Hub clusterset: minimal plus the servicemesh3-ambient policy and its dependencies
    hub-minimal.yaml                 # Hub clusterset: minimal (GitOps + ACM only)
    hub-baremetal-sno.yaml           # Hub clusterset: baremetal single-node
    hub-baremetal-compact.yaml       # Hub clusterset: baremetal compact (3 node)
    hub-disconnected.yaml            # Hub clusterset: disconnected, mirror and update service at the hub site
    hubofhubs.yaml                   # Hub-of-hubs clusterset
    hub1.yaml                        # Spoke hub (managed by hub-of-hubs)
    hub2.yaml                        # Spoke hub (managed by hub-of-hubs)
    managed.yaml                     # Managed spoke clusterset: full enterprise
    managed-disconnected.yaml        # Managed spoke clusterset: disconnected, own site mirror
    sbx.yaml                         # Managed spoke clusterset: sandbox
    non-ha-acps-odf-custom-example.yaml  # Managed spoke clusterset: ODF and local-storage config override example
  clusters/
    _example.yaml                    # Reference: ALL per-cluster override options
    _example-cluster-install-*.yaml  # Reference: cluster provisioning (AWS, bare metal, VMware, VMware static IP)
```

### How composition works

Helm **deep-merges** multiple `-f` value files in order. Each clusterset file defines a unique key (e.g., `hubClusterSets.hub`, `managedClusterSets.managed`), so they combine without conflict:

```yaml
# hub.yaml defines hubClusterSets.hub
# managed.yaml defines managedClusterSets.managed
# Result: both .hubClusterSets.hub and .managedClusterSets.managed exist
```

### Precedence

Labels follow this override precedence (highest to lowest):

1. **Per-cluster overrides** (`values/clusters/my-cluster.yaml`)
2. **Clusterset labels** (`values/clustersets/hub.yaml`)
3. **Policy defaults** (the fallback in each policy template)

### Creating custom profiles

Copy `_example.yaml` and make two edits (top-level key and clusterset name):

```bash
# Create a custom hub profile
cp autoshift/values/clustersets/_example.yaml autoshift/values/clustersets/my-hub.yaml
# Keep hubClusterSets, change "hub" to your clusterset name

# Create a custom managed profile
cp autoshift/values/clustersets/_example.yaml autoshift/values/clustersets/my-managed.yaml
# Change hubClusterSets → managedClusterSets, change "hub" to your clusterset name
# Remove labels marked "# hub only"

# Create per-cluster overrides
cp autoshift/values/clusters/_example.yaml autoshift/values/clusters/my-cluster.yaml
```

See `autoshift/README.md` for detailed chart documentation.

## Cluster labels

Values can be set on a per cluster and clusterset level to decide what features of AutoShift will be applied to each cluster. Precedence is **cluster > clusterset > policy default**.

Most policies are PolicyGenerator directories (no `values.yaml`); their configurable labels and default values are documented in `autoshift/values/clustersets/_example.yaml`, the canonical label catalog. The few policies that remain Helm charts (e.g. `policies/stable/openshift-gitops/`) also carry a `values.yaml` with chart defaults. Either way, values are set through clusterset labels in your `autoshift/values/clustersets/` files and further overridden by per-cluster labels in `autoshift/values/clusters/`.

### Operator on and off labels

An operator policy's `autoshift.io/<component>` label takes four values:

| Value | Result |
|---|---|
| `'true'` | Install and configure the operator |
| `'false'`, or not set | Leave the operator alone. Nothing is removed |
| `'uninstall-operands'` | Delete the operator's top-level custom resource instances, wait for their children to go, and keep the operator. Instances that another operator owns or manages are left alone |
| `'uninstall'` | Delete the operands, wait until they are gone, then remove the operator |

The two uninstall values apply to operator policies that carry teardown policies, which
`generate-operator-policy.sh` scaffolds by default. Deleting an operand deletes what it runs,
including its data. Set the label to `'false'` once the teardown finishes. How the teardown works and
what it leaves behind: [removing an operator](policy-behavior.md#removing-an-operator).

```yaml
# autoshift/values/clusters/my-cluster.yaml
clusters:
  my-cluster:
    labels:
      quay: 'uninstall'
```

## Operator version control

AutoShift v2 provides comprehensive version control for all managed operators through cluster labels. With this feature, you can pin operators to specific versions while maintaining automatic upgrade capabilities when needed.

### Version control behavior

When you specify a version for an operator:
- **Manual Install Plan Approval**: The operator subscription is automatically set to manual approval mode
- **Version Pinning**: Red Hat Advanced Cluster Management for Kubernetes will only approve install plans for the exact CSV (`ClusterServiceVersion`) specified
- **Controlled Upgrades**: Operators will not automatically upgrade beyond the specified version

When no version is specified:
- **Automatic Upgrades**: Operators use automatic install plan approval and follow normal upgrade paths
- **Channel-based Updates**: Operators receive updates based on their configured channel (stable, latest, and so on)

### Setting operator versions

Operator versions are controlled through the AutoShift values files (e.g., `autoshift/values/clustersets/hub.yaml`, `autoshift/values/clustersets/sbx.yaml`, and so on) using cluster labels with the pattern `autoshift.io/OPERATOR_NAME-version`:

```yaml
# Example: Pin Advanced Cluster Security to specific version and channel
hubClusterSets:
  hub:
    labels:
      acs: 'true'
      acs-channel: 'stable'
      acs-version: 'rhacs-operator.v4.11.2'

# Example: Pin OpenShift Pipelines to specific version and channel
managedClusterSets:
  managed:
    labels:
      pipelines: 'true'
      pipelines-channel: 'pipelines-1.18'
      pipelines-version: 'openshift-pipelines-operator-rh.v1.18.1'

# Example: Remove version pinning (enables automatic upgrades)
# Simply remove or comment out the version label
# acs-version: 'rhacs-operator.v4.6.1'
```

Labels can also be set at the individual cluster level in the `clusters:` section to override cluster set defaults.

### Available version labels

Every managed operator supports version control through its own label:

| Operator                    | Version Label           | Example CSV                                        |
| --------------------------- | ----------------------- | -------------------------------------------------- |
| Red Hat Advanced Cluster Management | `acm-version`           | `advanced-cluster-management.v5.0.1`               |
| Advanced Cluster Security   | `acs-version`           | `rhacs-operator.v5.0.2`                            |
| OpenShift GitOps            | `gitops-version`        | `openshift-gitops-operator.v1.22.6`                |
| OpenShift Pipelines         | `pipelines-version`     | `openshift-pipelines-operator-rh.v1.24.4`          |
| OpenShift Data Foundation   | `odf-version`           | `odf-operator.v4.22.12-rhodf`                      |
| MetalLB                     | `metallb-version`       | `metallb-operator.v4.22.0-202612090832`            |
| Quay                        | `quay-version`          | `quay-operator.v5.0.0`                             |
| Developer Hub               | `dev-hub-version`       | `rhdh-operator.v2.1.0`                             |
| Developer Spaces            | `dev-spaces-version`    | `devspacesoperator.v3.32.0`                        |
| Trusted Artifact Signer     | `tas-version`           | `rhtas-operator.v1.5.2`                            |
| Loki                        | `loki-version`          | `loki-operator.v6.7.0`                             |
| OpenShift Logging           | `logging-version`       | `cluster-logging.v6.7.0`                           |
| Cluster Observability       | `coo-version`           | `cluster-observability-operator.v1.5.6`            |
| Compliance Operator         | `compliance-version`    | `compliance-operator.v1.10.1`                      |
| LVM Storage                 | `lvm-version`           | `lvms-operator.v4.22.1`                            |
| Local Storage               | `local-storage-version` | `local-storage-operator.v4.22.0-202612081239`      |
| NMState                     | `nmstate-version`       | `kubernetes-nmstate-operator.4.22.0-202612090832`  |
| OpenShift Virtualization    | `virt-version`          | `kubevirt-hyperconverged-operator.v4.22.18`        |
| Multicluster Global Hub     | `global-hub-version`    | `multicluster-global-hub-operator-rh.v5.0.1`       |

### Finding available CSV versions

To find available CSV versions for operators, use the OpenShift CLI:

```bash
# List available CSV versions for an operator
oc get packagemanifests rhacs-operator -o jsonpath='{.status.channels[*].currentCSV}'

# Get all available versions in a channel
oc get packagemanifests openshift-pipelines-operator-rh -o yaml | grep currentCSV
```

> **Note**: Version control removes the need for install-plan-approval labels, as version specification automatically handles install plan management through Red Hat Advanced Cluster Management governance.

---

## Policy label reference

### Red Hat Advanced Cluster Management

> [!WARNING]
> Hub Clusters Only

| Variable                    | Type      | Default Value             | Notes |
|-----------------------------|-----------|---------------------------|-------|
| `self-managed`              | bool      | `true` or `false`         |       |
| `acm-enable-provisioning`   | bool      | `false`                   | Configures Red Hat Advanced Cluster Management to provision clusters |
| `acm-provisioning-storage-class` | string |                         | Deprecated: set `config.acm.provisioning.storageClass`, which wins when set. (optional) name of `StorageClass` to use if non default is needed |
| `acm-provisioning-database-size` | string | `10Gi`                  | Deprecated: set `config.acm.provisioning.databaseSize`, which wins when set. `DatabaseStorage` defines the spec of the `PersistentVolumeClaim` to be created for the database's filesystem. Minimum 10GiB is recommended. |
| `acm-provisioning-filesystem-storage-size` | string | `100Gi`       | Deprecated: set `config.acm.provisioning.filesystemStorageSize`, which wins when set. `FileSystemStorage` defines the spec of the `PersistentVolumeClaim` to be created for the assisted-service's filesystem (logs and so on). Minimum 100GiB recommended |
| `acm-provisioning-image-storage-size` | string | `100Gi`            | Deprecated: set `config.acm.provisioning.imageStorageSize`, which wins when set. `ImageStorage` defines the spec of the `PersistentVolumeClaim` to be created for each replica of the image service. Sized to hold the image catalog: 2GiB per `OSImage` entry. Red Hat recommends `100Gi` when the list is not pinned. Pin `config.acm.provisioning.osImages` to run a smaller volume. |
| `acm-channel`               | string    | `release-5.0`             |       |
| `acm-version`               | string    | (optional)                | Specific CSV version for controlled upgrades |
| `acm-source`                | string    | `redhat-operators`        |       |
| `acm-source-namespace`      | string    | `openshift-marketplace`   |       |
| `acm-availability-config`   | string    | `Basic` or `High`         |       |
| `acm-observability`         | bool      | `true` or `false`         | Enable Red Hat Advanced Cluster Management observability on a hub. Where metrics are stored is `acm-observability-storage` |
| `acm-observability-storage` | string    | `noobaa`                  | `noobaa` creates a NooBaa bucket and requires Red Hat OpenShift Data Foundation. `external-s3` reads `config.acm.observability.thanosStorage` and does not require OpenShift Data Foundation |
| `acm-observability-custom-metrics` | bool | `false` | Collect metrics beyond the default allowlist. Requires `config.acm.observability.customMetrics` |
| `acm-search-storage`        | bool      | `true` or `false`         | Enable persistent storage for Red Hat Advanced Cluster Management Search (recommended for production) |
| `acm-search-storage-class`  | string    | cluster default           | Storage class for Search database. Unset uses the cluster's default `StorageClass`; with no default, a Search resource that has no storage class yet falls back to `emptyDir`. A class already set stays, because the policy never removes the field |
| `acm-search-storage-size`   | string    | `100Gi`                   | Storage size for Search database. Sizing: Small (<50 clusters): 20Gi, Medium (50-200): 50Gi, Large (200-500): 100Gi, Very Large (500+): 200Gi+ |
| `acm-addon-tuning`          | bool      | `true` or `false`         | Enable add-on tuning for governance controllers. Recommended for 50+ managed clusters. See the sizing guidelines that follow. |
| `acm-addon-cpc-eval-concurrency` | string | `5`                  | config-policy-controller concurrent policy evaluations (default: 2) |
| `acm-addon-cpc-client-qps`  | string    | `75`                     | config-policy-controller K8s API client queries per second (QPS) (default: 30) |
| `acm-addon-cpc-client-burst` | string   | `100`                    | config-policy-controller K8s API client burst (default: 45) |
| `acm-addon-cpc-mem-request`  | string   | `256Mi`                  | config-policy-controller memory request |
| `acm-addon-cpc-cpu-request`  | string   | `150m`                   | config-policy-controller CPU request |
| `acm-addon-cpc-mem-limit`    | string   | `1Gi`                    | config-policy-controller memory limit |
| `acm-addon-gpf-eval-concurrency` | string | `5`                  | governance-policy-framework concurrent policy evaluations (default: 2) |
| `acm-addon-gpf-client-qps`  | string    | `75`                     | governance-policy-framework K8s API client QPS (default: 30) |
| `acm-addon-gpf-client-burst` | string   | `100`                    | governance-policy-framework K8s API client burst (default: 45) |
| `acm-addon-gpf-mem-request`  | string   | `256Mi`                  | governance-policy-framework memory request |
| `acm-addon-gpf-cpu-request`  | string   | `100m`                   | governance-policy-framework CPU request |
| `acm-addon-gpf-mem-limit`    | string   | `1Gi`                    | governance-policy-framework memory limit. The add-on delivers its own tuning, so an OOMKilled one has to be patched by hand |
| `acm-failover`                | string    | `active`, `passive`, `promote` or `false` | Hub disaster recovery mode. `active` writes the backups, `passive` keeps a standby hub syncing from the same object store, and `promote` makes a standby take the managed clusters and then write the backups. Settings live in `config.acm-failover`. See the [acm-failover policy](../policies/stable/acm-failover/README.md) |

**Config block** (`config.acm-failover`):

The label value is the mode, and the mode names are the keys of the mode-specific blocks below.

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `storage.type` | string | `s3` | Names the object store; the Velero provider and plugin follow from it. `s3` covers Amazon Simple Storage Service and any S3-compatible appliance reached through `endpoint` (NetApp StorageGRID, Pure Storage FlashBlade, Dell ECS, MinIO, Ceph RADOS Gateway). `azure` and `gcp` use their own providers. `obc` is an `ObjectBucketClaim` against the local NooBaa from Red Hat OpenShift Data Foundation and is lab-only: backup storage has to outlive the hub it protects |
| `storage.bucket` | string | | Bucket name. Required for every backend but `obc`, unless the `sourceSecretRef` Secret carries `bucketnames`; the policy fails rather than configure Velero with no bucket |
| `storage.prefix` | string | | Optional key prefix inside the bucket |
| `storage.region` | string | | Bucket region. Required whenever an S3 URL is in use, whether it comes from `endpoint`, `config.s3Url` or the `endpoint` key of the `sourceSecretRef` Secret: OpenShift APIs for Data Protection creates no storage location for an S3 URL without a region, so the policy fails instead. An appliance with no real region still needs a placeholder |
| `storage.endpoint` | string | | Endpoint URL for an S3-compatible store. Leave blank for AWS S3. Setting it also turns on path-style addressing, which on-site appliances need because virtual-host style requires wildcard DNS. Must be https |
| `storage.allowInsecureEndpoint` | bool | `false` | Accept a plain HTTP S3 URL, for an object store on a trusted network. Without it any non-https URL, from any source, fails the policy |
| `storage.azure` | map | | `azure` only: `resourceGroup`, `storageAccount` and `subscriptionId`. All three are required and the policy fails loudly without them |
| `storage.provider` | string | | Overrides the Velero provider derived from `type` |
| `storage.plugins` | list | | Overrides the derived `defaultPlugins` list |
| `storage.config` | map | | Free-form keys merged last into the Velero configuration, so they win over everything derived. This is the escape hatch for an object store the policy does not know about. Several S3-compatible appliances reject Velero's newer checksum headers and need `checksumAlgorithm` set to an empty string |
| `storage.caRef` | map | | Optional trust bundle for a private endpoint, as `name`, `namespace` and `key` of a ConfigMap. The policy reads it on each hub it configures, next to the credentials Velero opens, so create it on every hub in the pair. In a hub-of-hubs, that is the managed hub, not the hub that placed the policy |
| `storage.configSecretRef` | map | `cloud-credentials` / `cloud` | Name and key of the Velero credentials Secret, which an administrator creates out of band in `open-cluster-management-backup`. Credentials are never in values files |
| `storage.sourceSecretRef` | map | | Alternative to `configSecretRef`, and easier to operate: names a Secret on the hub holding a plain key pair, from which the policy builds the Velero credentials file. That Secret can also carry `bucketnames` and `endpoint`, so the bucket and the S3 URL come from one place rather than being restated here |
| `storage.profile` | string | | Velero credentials profile name. Set it when the object store entry expects a named profile rather than `[default]` |
| `storage.nodeAgent` | bool | `true` | Runs the Velero node agent. Named for the field it sets, `configuration.nodeAgent.enable`, as in `config.oadp.storage.nodeAgent` |
| `storage.storageClassName` | string | `openshift-storage.noobaa.io` | The `obc` backend only: the storage class the claim is made against |
| `active.veleroSchedule` | string | `0 */2 * * *` | Backup cron. Quote it: a value starting with an asterisk is a YAML alias when unquoted |
| `active.veleroTtl` | string | `720h` | How long each backup is kept |
| `active.useManagedServiceAccount` | bool | `true` | Reconnect managed clusters automatically during a restore |
| `promote.backupTimestamp` | string | latest | The backup run a hub labeled `promote` restores, as the 14-digit timestamp in its backup names, such as `20260101020000` from `acm-managed-clusters-schedule-20260101020000`. Each type restores its newest backup within a minute of it, since one run's backups can start a second or two apart. Set it when the latest backup is suspect. The policy fails if this hub sees no backup of a type in that window |
| `passive.restoreSyncInterval` | string | `30m` | How often the standby checks for a new backup |
| `passive.scope` | string | `full` | How much the standby keeps warm. `full` restores credentials and hub resources; `hive-secrets` restores only the Hive cluster Secrets. Managed cluster activation data is skipped in both. A hub configured through the older `config.acm.failover` block keeps the Hive Secrets warm, as `hive-secrets` does. Promotion from `hive-secrets` restores credentials and resources as well; see [Disaster recovery](disaster-recovery.md#promoting-the-standby) |
| `passive.cleanupBeforeRestore` | string | `CleanupRestored`, or `None` with `hive-secrets` | `None`, `CleanupRestored` or `CleanupAll`. With `scope: hive-secrets` only `None` is accepted, because cleanup would delete every hub resource outside the restored Secrets. `CleanupAll` additionally needs the `cluster.open-cluster-management.io/restore-cleanup-all-confirmed` annotation |

For `external-s3`, set `config.acm.observability.thanosStorage` on each hub clusterset. Create a Secret on that hub, in `source.namespace` and named `source.secretName`, with data keys `access-key` and `secret-key`. The policy looks those keys up. They are not config.

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `bucket` | string | | S3 bucket name |
| `endpoint` | string | | S3 endpoint, including the port (`s3.example.com:443`) |
| `insecure` | bool | `false` | Connect over plain HTTP instead of HTTPS. Certificate verification is never skipped; to trust the cluster CA use `useClusterCA` |
| `useClusterCA` | bool | `false` | Verify the endpoint with the hub cluster CA (`/var/run/secrets/kubernetes.io/serviceaccount/ca.crt`) |
| `source.namespace` | string | | Namespace of the credentials Secret on this hub |
| `source.secretName` | string | | Name of the credentials Secret |

`bucket`, `endpoint`, `source.namespace`, and `source.secretName` are required when `acm-observability-storage` is `external-s3`. A missing one fails the policy instead of writing an empty Secret.

The global-observability policy reads `scrapeInterval` (default `300s`), `logLevel` (default `warn`), and `additionalRemoteWrites` from `config.globalObservability`. `policy-acm-observability` applies MCOA `capabilities` from `config.acm.observability.capabilities`: metrics and right-sizing default to on, while log collection, traces, the metrics UI (`platformMetricsUI`) and `incidentDetection` default to off.

**Config block** (`config.acm.provisioning`):

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `storageClass` | string | | `StorageClass` for the `AgentServiceConfig` volumes. Unset falls back to the `acm-provisioning-storage-class` label, then the cluster default |
| `databaseSize` | string | `10Gi` | `DatabaseStorage` size. Unset falls back to the `acm-provisioning-database-size` label |
| `filesystemStorageSize` | string | `100Gi` | `FileSystemStorage` size. Unset falls back to the `acm-provisioning-filesystem-storage-size` label |
| `imageStorageSize` | string | `100Gi` | `ImageStorage` size. Unset falls back to the `acm-provisioning-image-storage-size` label |
| `osImages` | list | | Red Hat Enterprise Linux CoreOS images the hub offers to the Assisted Installer. Each entry takes `openshiftVersion`, `version`, `cpuArchitecture` and `url`, plus an optional `rootFSUrl` |
| `provisioningIP` | string | | Sets `provisioningIP` on the metal3 `Provisioning` CR. Ironic only puts an IP SAN in its TLS certificate when this is set, so BMCs that require HTTPS with a valid certificate need it to mount virtual-media ISOs from `https://<ip>:6183`. With `provisioningNetwork: Disabled`, metal3 does not assign this address to any interface, so it must be an IP the node already has. On single-node hubs, use the node IP. A value that is not an IPv4 or IPv6 address fails the policy. Removing the key leaves the last value on the CR; clear it there by hand |
| `annotations` | map of strings | | Annotations added to the `AgentServiceConfig`. Values must be quoted strings. Write the full annotation name as one key: the dots in it do not nest. The operator does not allow the `assisted-service-pvc-prefix`, `assisted-service-secrets-prefix` and `enable-image-service` annotations to be added, changed or removed after the `AgentServiceConfig` exists. Removing an entry from the values leaves the annotation on the object; except for those three, remove it there by hand |
| `assistedServiceConfig` | map of strings | | Environment variables for the `assisted-service` container. They override the ones in the ConfigMap that the operator generates. Values must be quoted strings. See **Assisted service environment variables** |

With `osImages` unset, Red Hat Advanced Cluster Management offers its full default image catalog: every
supported Red Hat OpenShift Container Platform version for x86_64, arm64, s390x and ppc64le. That
catalog grows as releases are added, so Red Hat recommends `100Gi` of image storage to hold it,
which is what `imageStorageSize` (and the deprecated `acm-provisioning-image-storage-size` label) defaults to. Pin `osImages` to the
architectures and versions you provision to run a smaller volume. The image service downloads
every entry it is offered before it reports ready, so a volume smaller than the catalog it is
given leaves `assisted-image-service` unable to start.

`osImages` is the canonical path for every hub, connected or disconnected. A disconnected deployment
points the `url` of each entry at its mirror rather than at `mirror.openshift.com`.

`disconnected.osImages` is the earlier location for the same list. It is deprecated and still read,
but only when `config.acm.provisioning.osImages` is absent. Both paths are schema checked at
template time, so a misspelled field fails the build rather than being ignored.

**Assisted service environment variables:**

`config.acm.provisioning.assistedServiceConfig` creates the `assisted-service-config` ConfigMap in the
`multicluster-engine` namespace and sets the
`unsupported.agent-install.openshift.io/assisted-service-configmap` annotation on the
`AgentServiceConfig`, so the operator reads it. It applies only to hubs where
`acm-enable-provisioning` is `'true'`. For example:

```yaml
config:
  acm:
    provisioning:
      assistedServiceConfig:
        DISABLED_HOST_VALIDATIONS: 'container-images-available'
        ISO_IMAGE_TYPE: 'full-iso'
        LOG_LEVEL: 'debug'
```

Other variables that `assisted-service` reads can be set the same way, except the database and
signing key variables, which the operator sets directly. The ones in the example are:

| Variable | Operator default | Description |
|---|---|---|
| `DISABLED_HOST_VALIDATIONS` | | Comma-separated IDs of the host validations to skip, such as `container-images-available,ntp-synced`. An unknown ID or an empty entry, such as a trailing comma, stops `assisted-service` from starting. AutoShift does not check the IDs. A skipped validation no longer protects the installation from the problem it detects |
| `ISO_IMAGE_TYPE` | `minimal-iso` | Default discovery image type, `minimal-iso` or `full-iso`. An `InfraEnv` that sets `imageType` overrides it |
| `LOG_LEVEL` | `info` | Log level of `assisted-service`, such as `debug` |

- The annotation prefix is `unsupported`. Confirm with Red Hat support before you use it in production.
- AutoShift owns every key in the ConfigMap. If a ConfigMap with this name exists, copy the keys you
  need into the values first, because the policy removes any key that is not listed.
- A per-cluster value of `''` does not clear a value set on the cluster set, because the merge treats
  an empty value as unset.
- The operator does not watch this ConfigMap. After you change a value and the policy applies it,
  restart the service: `oc rollout restart deployment/assisted-service -n multicluster-engine`.
- Removing `assistedServiceConfig` from the values leaves the ConfigMap and the annotation in place.
  After the policy applies that change, remove the annotation first and then the ConfigMap, because
  the operator cannot reconcile the Deployment while the annotation names a missing ConfigMap.
- Do not put credentials here. The values are stored in Git and in a ConfigMap.

To use a ConfigMap that you manage instead, create it in `multicluster-engine`, leave
`assistedServiceConfig` unset, and name the ConfigMap in the annotation. Naming another ConfigMap there
while `assistedServiceConfig` is set fails validation:

```yaml
config:
  acm:
    provisioning:
      annotations:
        unsupported.agent-install.openshift.io/assisted-service-configmap: 'my-assisted-service-config'
```

**Red Hat Advanced Cluster Management Default compared to AutoShift Tuned Values:**

| Parameter | Red Hat Advanced Cluster Management Default | AutoShift Tuned |
|---|---|---|
| config-policy-controller eval-concurrency | 2 | 5 |
| config-policy-controller client-qps | 30 | 75 |
| config-policy-controller client-burst | 45 | 100 |
| config-policy-controller memory limit | 512Mi | 1Gi |
| governance-policy-framework eval-concurrency | 2 | 5 |
| governance-policy-framework client-qps | 30 | 75 |
| governance-policy-framework client-burst | 45 | 100 |
| governance-policy-framework memory limit | 256Mi | 1Gi |

**Add-on Tuning Sizing Guidelines:**
- **Small (< 50 clusters)**: Red Hat Advanced Cluster Management defaults are sufficient, tuning not needed
- **Medium (50-200 clusters)**: Enable tuning with AutoShift defaults
- **Large (200-500 clusters)**: Consider `acm-addon-cpc-eval-concurrency: '10'`, `acm-addon-cpc-mem-limit: '2Gi'`
- **Very Large (500+ clusters)**: Consider `acm-addon-cpc-eval-concurrency: '15'`, `acm-addon-cpc-client-qps: '150'`, `acm-addon-cpc-mem-limit: '4Gi'`

> **Note:** Increased concurrency and QPS increase CPU and memory on the controller pods, the Kubernetes API server, and the OpenShift API server. Concurrency, QPS, and burst are set through `ManagedClusterAddOn` annotations per the Red Hat Advanced Cluster Management documentation. Resource limits are set through `AddOnDeploymentConfig`.


For choosing metrics, cardinality cost, recording rules and storage sizing, see
[Observability metrics](observability-metrics.md).

**Config block** (`config.acm`):

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `versions` | list | | Permitted CSVs for the operator. Overrides the `acm-version` label |
| `startingCSV` | string | | Starting CSV for the subscription |
| `observability.customMetrics.platform` | map | | Metrics collected from platform monitoring |
| `observability.customMetrics.userWorkload` | map | | Metrics collected from user workload monitoring |

Each of `platform` and `userWorkload` accepts `names` (metric names) and `matches` (label selectors,
written verbatim). The classic path also accepts `renames`, `recording_rules` and `collect_rules`,
which are Red Hat Advanced Cluster Management's own schema and pass through unchanged.

There are two delivery mechanisms, and which is live depends on the collector the hub runs:

| Collector | Mechanism |
|---|---|
| Classic MultiCluster Observability | `observability-metrics-custom-allowlist` config map |
| Multicluster observability add-on | `ScrapeConfig` federated by the `PrometheusAgent`, referenced from the `ClusterManagementAddOn` |

Both are rendered from the same config, so the same values work either way and the inactive one has
no effect. The add-on replaces the legacy collector, so where it is enabled the config map is
written and read by nothing. If a metric does not arrive, check which collector the hub runs first.

`recording_rules` work on both paths. On the classic path they go into the config map; with the
add-on they become a `PrometheusRule` on the managed cluster, and each `record` name is added to the
`ScrapeConfig` selectors automatically so the computed metric is federated without naming it twice.
A recording rule aggregates on the managed cluster before anything crosses the network, which is the
only effective control on cardinality for pod-scoped and virtual machine metrics.

In a multitiered rollup a metric is only forwarded if it is allowed on the hub whose collectors
gather it. Set this on every participating hub cluster set, not only the top one.

```yaml
config:
  acm:
    observability:
      customMetrics:
        platform:
          names:
            - node_vmstat_pgfault
```

### Data protection and virtual machine backup

| Label | Type | Default | Description |
|-------|------|---------|-------------|
| `oadp` | bool | `false` | OpenShift APIs for Data Protection on a managed cluster: the operator, one `DataProtectionApplication` and one `BackupStorageLocation` in `openshift-adp`, and nothing that takes a backup. Set it to protect applications AutoShift does not manage, driving Velero `Schedule` resources from elsewhere. See the [`oadp` policy](../policies/stable/oadp/README.md) |
| `oadp-subscription-name` | string | `redhat-oadp-operator` | Operator package |
| `oadp-channel` | string | `stable` | Subscription channel |
| `oadp-source` | string | `redhat-operators` | Catalog source. Gains the `mirror-catalog-suffix` when `disconnected-mirror` is `true` |
| `oadp-source-namespace` | string | `openshift-marketplace` | Catalog source namespace |
| `oadp-version` | string | | Pin a cluster service version; blank tracks the channel |
| `vm-backup` | bool | `false` | Velero `Schedule` resources for Red Hat OpenShift Virtualization virtual machines. Needs `virt: 'true'` as well. The operator and the object store come from `oadp`, which this label places automatically, so there is no second label to set. Schedules live in `config.vm-backup`. See the [vm-backup policy](../policies/stable/vm-backup/README.md) |

**Config block** (`config.oadp`):

OpenShift APIs for Data Protection permits one `DataProtectionApplication` per installation namespace
and supports the `OwnNamespace` install mode only, so a managed cluster has one Velero installation
that every consumer shares. This block configures it. Hub backup is separate and uses
`config.acm-failover`: the `cluster-backup` MultiClusterHub component brings its own copy of the
operator in `open-cluster-management-backup`, which nothing here affects.

`storage` takes the same shape as `config.acm-failover.storage`, with two differences: there is no
`obc` backend, because a claim against the cluster's own storage would not survive that cluster, and
`credentialsFrom` is available.

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `storage.type` | string | `s3` | `s3` (including any S3-compatible appliance reached through `endpoint`), `azure` or `gcp` |
| `storage.bucket` | string | | Bucket name. Required unless the `sourceSecretRef` Secret carries `bucketnames`; the policy fails rather than configure Velero with no bucket |
| `storage.prefix` | string | | Optional key prefix inside the bucket |
| `storage.region` | string | | Bucket region. Required whenever an S3 URL is in use, whether it comes from `endpoint`, `config.s3Url` or the `endpoint` key of the `sourceSecretRef` Secret: OpenShift APIs for Data Protection creates no storage location for an S3 URL without a region, so the policy fails instead. An appliance with no real region still needs a placeholder |
| `storage.endpoint` | string | | Endpoint URL for an S3-compatible store. Leave blank for AWS S3. Setting it also turns on path-style addressing. Must be https |
| `storage.allowInsecureEndpoint` | bool | `false` | Accept a plain HTTP S3 URL, for an object store on a trusted network. Without it any non-https URL, from any source, fails the policy |
| `storage.kubevirt` | bool | `true` | Adds the kubevirt Velero plugin. Leave it on wherever virtual machines are backed up: a `VirtualMachine`'s disks do not carry its `backup-vm` label, and this plugin is what adds them to the backup. Without it a virtual machine backup succeeds and holds no disk data |
| `storage.nodeAgent` | bool | `true` | Runs the Velero node agent, which moves CSI snapshot contents into the object store and carries file system backup. Leave it on: a bare CSI snapshot lives in the cluster's own storage system and is lost with it. A `Schedule` setting `snapshotMoveData` needs this agent running. Named for the field it sets, `configuration.nodeAgent.enable`, as in `config.acm-failover.storage.nodeAgent` |
| `storage.credentialsFrom` | map | | Recommended. Names a Secret on the **hub** as `name`, `namespace`, `key` and `targetName`, which the policy copies to every selected cluster, so one Secret serves the fleet. Still created out of band |
| `storage.configSecretRef` | map | `cloud-credentials` / `cloud` | Alternative to `credentialsFrom`: a Secret created separately on each cluster, in `openshift-adp` |
| `storage.sourceSecretRef` | map | | Alternative to `credentialsFrom`, and easier to operate: names a Secret on the **hub** holding a plain key pair, from which the policy builds the Velero credentials file on every selected cluster. That Secret can also carry `bucketnames` and `endpoint`. Mutually exclusive with `credentialsFrom`: both build the same Secret, so setting both fails the policy rather than letting one silently win |
| `storage.profile` | string | | Velero credentials profile name. Set it when the object store entry expects a named profile rather than `[default]` |
| `storage.caRef` | map | | Optional trust bundle for a private endpoint, as `name`, `namespace` and `key` of a ConfigMap on the **managed** cluster |
| `storage.azure` | map | | `azure` only: `resourceGroup`, `storageAccount` and `subscriptionId`. All three are required |
| `storage.provider` | string | | Overrides the Velero provider derived from `type` |
| `storage.plugins` | list | | Overrides the derived `defaultPlugins` list |
| `storage.config` | map | | Free-form keys merged last into the Velero configuration, so they win over everything derived |

**Config block** (`config.vm-backup`):

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `schedules` | list | | One Velero `Schedule` per entry, as `name`, `cron`, `ttl` and an optional `namespaces` list. `name` is what a `VirtualMachine` references in its `cluster.open-cluster-management.io/backup-vm` label; an unlabelled virtual machine is never backed up. The policy fails when the list is empty, or when an entry has no `name` or no `cron` |

### Managed AutoShift

> [!WARNING]
> Hub Clusters Only

Deploys a nested AutoShift onto each managed hub. The policy runs on that hub and creates an Argo CD
Application in the hub's own GitOps instance, so the hub goes on to configure its own spokes. A hub
whose infra agent runs managed (`gitops-infra: 'agent-managed'`) gets the same Application from the
hub above instead, written into its `<cluster>-infra` namespace there and delivered by the infra
principal. See
[`policies/stable/managed-autoshift`](../policies/stable/managed-autoshift/README.md) and
[Hub of hubs](hub-of-hubs.md).

| Variable | Type | Default Value | Notes |
|----------|------|---------------|-------|
| `autoshift-enable-install` | bool | `false` | Opt this hub in. Requires `self-managed: 'false'`: `'true'` marks the hub the current AutoShift instance runs on, which is already deployed |

**Config block** (`config.managedAutoshift`), a list with one entry per deployment:

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `appName` | string | the hub's cluster name | Argo CD Application name, and the `Release.Name` of the nested AutoShift. Max 11 characters, since it becomes `policies-<appName>` and that namespace is capped at 20. Never `autoshift`, which belongs to the top-level deployment |
| `repoUrl` | string | | Git repository holding the chart. Required in git mode, with `targetRevision` |
| `targetRevision` | string | `main` | Git branch or tag |
| `ociRepo` | string | | Registry namespace, for example `quay.io/autoshift`, **without** the `oci://` scheme. Setting it selects OCI mode instead of git. Policy charts are read from `<ociRepo>/policies` |
| `ociVersion` | string | | Chart version. Required whenever `ociRepo` is set |
| `gitopsNamespace` | string | the managed hub's `gitops-namespace` label, else `openshift-gitops` | Namespace on the managed hub for the Application and repository Secrets. It must be where that hub's infra Argo CD runs |
| `argoProject` | string | `default` | Argo CD project |
| `argoServer` | string | `https://kubernetes.default.svc` | Destination server, the managed hub itself |
| `valuesFiles` | list | `["values.<clusterName>.yaml"]` | Values files passed to the chart |
| `valuesRepoUrl` | string | | Keep values in their own repository, mounted as a second Argo CD source |
| `valuesTargetRevision` | string | `main` | Branch or tag of the values repository |
| `versionedClusterSets` | string | `'false'` | Suffix clusterset names with the version tag. Quote the value: an unquoted `true` fails the policy |
| `useRepoSecret` | bool | `false` | Copy a repository Secret into the hub's Argo CD namespace, for private repositories |
| `repoSecretRef` | map | name `autoshift-repo-secret`, namespace `<policy namespace>` | Source Secret to copy |
| `valuesRepoSecretRef` | map | name `autoshift-values-repo-secret`, namespace `<policy namespace>` | Source Secret for the values repository |
| `helmValues` | map | | Values merged into the generated Application's `helm.values`, for anything the fields in this table do not cover, such as `autoshift.dryRun` |

An entry that names a reserved or over-long `appName`, or that sets `ociRepo` without `ociVersion`,
creates no Application rather than a broken one.

### Cluster labels

Manages the automated cluster labeling system that applies `autoshift.io/` prefixed labels to clusters and cluster sets. This policy automatically propagates labels from cluster sets to individual clusters and manages the label hierarchy.

### MetalLB

| Variable                            | Type              | Default Value             | Notes |
|-------------------------------------|-------------------|---------------------------|-------|
| `metallb`                           | bool              | `true` or `false`         | If not set MetalLB will not be managed |
| `metallb-source`                    | string            | redhat-operators          |  |
| `metallb-source-namespace`          | string            | openshift-marketplace     |  |
| `metallb-version`                   | string            | (optional)                | Specific CSV version for controlled upgrades |
| `metallb-channel`                   | string            | stable                    |  |
| `metallb-quota`                     | bool              | `false`                   | Enable resource quotas for MetalLB namespace |
| `metallb-quota-cpu`                 | string            | `100m`                    | Number of cpu for Resource Quota on namespace |
| `metallb-quota-memory`              | string            | `256Mi`                   | Amount of memory for Resource Quota on namespace (example: 2Gi or 512Mi) |
| `metallb-ippool-1`                  | string            |                           | Name of config file for IP Pool (copy this value if more than one, increasing number each time) |
| `metallb-l2-1`                      | string            |                           | Name of config file for L2 Advertisement (copy this value if more than one, increasing number each time) |
| `metallb-bgp-1`                     | string            |                           | Name of config file for Border Gateway Protocol (BGP) Advertisement (copy this value if more than one, increasing number each time) |
| `metallb-peer-1`                    | string            |                           | Name of config file for BGP Peer (copy this value if more than one, increasing number each time) |

### OpenShift GitOps

Manages the OpenShift GitOps operator installation and systems ArgoCD instance. This policy ensures the GitOps operator is installed and creates the main ArgoCD instance used by AutoShift to declaratively manage all cluster configurations.

| Variable                        | Type      | Default Value             | Notes |
|---------------------------------|-----------|---------------------------|-------|
| `gitops`                        | bool      |                           | If not set to `true`, OpenShift GitOps will not be managed |
| `gitops-channel`                | string    | `gitops-1.22`             | Operator channel for GitOps updates |
| `gitops-version`                | string    | (optional)                | Specific CSV version for controlled upgrades |
| `gitops-source`                 | string    | `redhat-operators`        | Operator catalog source |
| `gitops-source-namespace`       | string    | `openshift-marketplace`   | Namespace for operator catalog |
| `gitops-cluster-ca-bundle`      | bool      | `false`                   | Inject cluster trusted CA bundle into ArgoCD repo server |
| `gitops-namespace`              | string    | (`gitopsNamespace`)       | Per-cluster override of the ArgoCD namespace, e.g. in hub-of-hubs setups |
| `gitops-disable-default-argocd` | bool      | `true`                    | Controls `DISABLE_DEFAULT_ARGOCD_INSTANCE` on the operator Subscription |
| `gitops-infra`                  | string    | `hub` on a hub, else `push` | The shape of infra Argo CD on this cluster: `hub`, `push`, `standalone`, `agent`, `agent-autonomous`, `agent-managed`, or `uninstall` to tear down its agent. See [Argo CD agent](gitops-agent.md) |
| `gitops-agent`                  | bool      | `false`                   | Hub label. Run AutoShift's infra Argo CD Agent principal on this hub. Settings are in `config.gitops.infra.agent`. Independent of this hub's own `gitops-infra` mode. `uninstall` tears the principal down |
| `gitops-agent-teams`            | bool      | `false`                   | Hub label. Run a principal here for each team with `config.gitops.teams.<team>.agent.enabled` in this hub's config, whether or not this hub carries that team's `gitops-dev-team-<team>` label |
| `gitops-agent-enrolled`         | bool      | `false`                   | Cluster label. Place the spoke agent policy here, for clusters whose `gitops-dev-team-<team>` label carries an agent mode |

**Config block** (`config.gitops`):

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `namespace` | string | (`gitopsNamespace`) | Argo CD namespace for the whole deployment. Overrides `gitopsNamespace` |
| `defaultInstance` | bool | `false` | Keep the operator default Argo CD instance in `openshift-gitops`. Drives `gitops-disable-default-argocd` |
| `clusterScopedNamespaces` | list | `[]` (`gitops.clusterScopedNamespaces`) | Namespaces of existing Argo CD instances that keep cluster scope next to the AutoShift instance. They are appended to `ARGOCD_CLUSTER_CONFIG_NAMESPACES` after the namespaces AutoShift already lists, skipping any already present. An instance left out loses its cluster-wide permissions. Set it on a cluster set or a cluster. The bootstrap chart reads `gitops.clusterScopedNamespaces` at installation. Whether the default instance exists is controlled separately by `defaultInstance` |
| `policyGenerator` | bool | (deployment flag) | Install the PolicyGenerator plugin sidecar in the infra repo server. Git and source hubs must set `true`. Each hub cluster set can override it; the render-time check for Git mode reads only the self-managed one |
| `teams` | map | | Developer Argo CD instances, one entry per team. See [Developer OpenShift gitops](#developer-openshift-gitops) |
| `infra` | map | | Tuning for the infra Argo CD instance, plus `infra.agent`. See the tables below |

**Config block** (`config.gitops.infra.agent`):

Settings for AutoShift's own infra agent, which the `gitops-agent` label switches on. It takes the
same keys as `config.gitops.teams.<team>.agent` except `enabled`, which the label replaces. Two
defaults differ, because infra Applications configure the cluster itself: `destinationNamespaces`
defaults to `*` and `clusterResources` to every group and kind. The principal namespace is
`config.gitops.infra.agentNamespace`, default `openshift-gitops-infra-agent`.

**Config block** (`config.gitops.infra`):

Every field is optional. A field left unset falls back to the chart default in
`policies/stable/openshift-gitops/values.yaml`, which is the same file the bootstrap chart reads, so
bootstrap and Day 2 agree. Set a field here to override it for one cluster or cluster set.

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `name` | string | `infra-gitops` | Name of the infra Argo CD instance. Every policy that targets the instance by name reads it: the instance itself, its cluster-admin binding, the console link, and the infra agent that attaches to it on a hub. On the self-managed hub the bootstrap chart creates the instance as its `gitops.argoName`, so keep the two equal there. The namespace is the cluster's `gitops-namespace` label |
| `rbac_policies` | list | admin for `system:cluster-admins`, `cluster-admins` and `openshift-systems` | The complete Argo CD RBAC policy. Setting it replaces the default list rather than appending. A `g` line assigns a subject to a role and accepts a user or a group, but OpenShift login identifies users by an opaque Dex `sub` claim rather than a username, so name OpenShift Groups here. `defaultPolicy` is empty, so an empty list leaves no access apart from the built-in admin account |
| `disableAdmin` | bool | `false` | Disable the Argo CD built-in admin account |
| `server.limits` | map | cpu `500m`, memory `256Mi` | Argo CD server resource limits |
| `server.requests` | map | cpu `125m`, memory `128Mi` | Argo CD server resource requests |
| `server.autoscale.enabled` | bool | `true` | Horizontal pod autoscaling for the server |
| `server.autoscale.maxReplicas` | int | `5` | Upper bound for server autoscaling |
| `server.autoscale.targetCPUUtilizationPercentage` | int | `50` | CPU target that triggers server autoscaling |
| `repo.replicas` | int | `1` | Repo server replicas. One is enough once `useManifestGeneratePaths` scopes each render to a single policy directory. Raise for availability or a much larger policy set |
| `repo.limits` | map | cpu `2000m`, memory `2048Mi` | Repo server resource limits |
| `repo.requests` | map | cpu `500m`, memory `512Mi` | Repo server resource requests |
| `repo.cluster_ca_bundle` | bool | `false` | Inject the cluster trusted certificate authority bundle into the repo server. The `gitops-cluster-ca-bundle` label overrides this |
| `controller.statusProcessors` | int | `20` | Concurrent status reconciliations. AutoShift creates an Application per policy, so even a small hub carries dozens. This is the main lever on how fast the fleet converges, and also on peak memory, because each in-flight comparison holds an Application's rendered and live state at once. Raise `controller.limits.memory` with it |
| `controller.operationProcessors` | int | `10` | Concurrent sync operations |
| `controller.goMemLimitPercent` | int | `85` | Soft ceiling for the Go runtime, as a percentage of `controller.limits.memory`. The runtime does not read the container memory limit, so without this a refresh storm is terminated before garbage collection runs. Argo CD recommends 80-90%. Derived, so the two cannot drift |
| `controller.goMemLimit` | string | `''` | Explicit override for the derived ceiling, for memory limits not expressed in `Gi` or `Mi`. When neither this nor the derivation yields a value, the variable is omitted rather than guessed |
| `controller.respectRBAC` | string | `normal` | `normal` or `strict`. Stops the controller watching resource kinds it has no permission to list |
| `resourceExclusions` | string | Event, PackageManifest, compliance results | Kinds kept out of the cluster cache, which is the controller's largest allocation. Replaces the list rather than adding to it. A kind listed here cannot be deployed by this instance, so restrict it to generated resources |
| `controller.limits` | map | cpu `2000m`, memory `8Gi` | Application controller resource limits, sized for a full refresh storm rather than steady state |
| `controller.requests` | map | cpu `250m`, memory `1Gi` | Application controller resource requests. Requests are deliberately below limits so the pod is Burstable and does not reserve the ceiling |
| `ha.enabled` | bool | `false` | Run Argo CD in high availability mode |
| `ha.limits` | map | cpu `500m`, memory `256Mi` | High availability resource limits |
| `ha.requests` | map | cpu `250m`, memory `128Mi` | High availability resource requests |
| `redis.limits` | map | cpu `500m`, memory `256Mi` | Redis resource limits |
| `redis.requests` | map | cpu `250m`, memory `128Mi` | Redis resource requests |
| `dex.limits` | map | cpu `500m`, memory `256Mi` | Dex resource limits |
| `dex.requests` | map | cpu `250m`, memory `128Mi` | Dex resource requests |
| `policyGenerator.limits` | map | cpu `2000m`, memory `2048Mi` | PolicyGenerator plugin sidecar resource limits. Present only when the plugin is enabled |
| `policyGenerator.tarExclusions` | list | `.git/*` | Paths excluded from the repository tar file the repo server streams to a plugin sidecar. This setting is repo server wide, so it affects every plugin rendered Application on this Argo CD. Only `.git` is listed because no repository serves manifests from it. Adding generic names such as `docs/` risks silently emptying another team's Application |
| `policyGenerator.useManifestGeneratePaths` | bool | `true` | Honour the `argocd.argoproj.io/manifest-generate-paths` annotation that the AutoShift `ApplicationSet` stamps on each generated policy Application, so a policy ships only its own directory and `components/`. The flag has no effect on Applications without the annotation |
| `policyGenerator.requests` | map | cpu `500m`, memory `512Mi` | PolicyGenerator plugin sidecar resource requests. This container runs the render, so it is the one to raise when manifest generation times out |
| `applicationSet.limits` | map | cpu `2`, memory `1Gi` | ApplicationSet controller resource limits |
| `applicationSet.requests` | map | cpu `250m`, memory `512Mi` | ApplicationSet controller resource requests |

```yaml
hubClusterSets:
  hub:
    config:
      gitops:
        infra:
          controller:
            statusProcessors: 20
            operationProcessors: 10
          repo:
            replicas: 5
```

#### Using a custom ArgoCD namespace

The ArgoCD namespace comes from `gitopsNamespace` in `autoshift/values/global.yaml` (default
`openshift-gitops`). Override it there or with `--set gitopsNamespace=<ns>`, and point the ArgoCD
Application that deploys AutoShift at the same namespace:

```yaml
# autoshift/values/global.yaml
gitopsNamespace: custom-gitops

# ArgoCD Application
spec:
  destination:
    namespace: custom-gitops    # match gitopsNamespace
    server: https://kubernetes.default.svc
```

With a custom namespace the operator's default ArgoCD instance in `openshift-gitops` is disabled.
To keep it running alongside yours:

```yaml
hubClusterSets:
  hub:
    labels:
      gitops-disable-default-argocd: 'false'
```

#### Changing the infra Argo CD name or namespace on a running cluster

Per cluster, the namespace is the `gitops-namespace` label and the name is
`config.gitops.infra.name`. Changing either builds a new instance and leaves the old one running,
because nothing is removed automatically. Two AutoShift Applications then reconcile the same
objects until you remove the old instance:

1. Change the label, the name, or both, and wait until the new instance is up and
   `policy-gitops-systems-argocd` reports Compliant.
2. Delete the old top-level AutoShift `Application` in the old namespace. Check it has no
   `resources-finalizer.argocd.argoproj.io` first, or its resources are deleted with it.
3. Delete the old `ApplicationSet` with `--cascade=orphan`. Otherwise it keeps restoring the
   finalizer on the `Application` objects it generated.
4. Remove the finalizer from each remaining `Application` in the old namespace, then delete them.
   The new instance adopts their resources.
5. Delete the old `ArgoCD` and its `cluster-admin-<old-name>-argocd-application-controller`
   binding. When the name and namespace change together, also look for an instance with the NEW
   name in the OLD namespace: the name can reach the policy before the label does, and it builds
   one there for that interval.


### Unschedulable Control Plane

Taints the control-plane nodes listed in `config.unschedulableControlPlane.nodes` with `autoshift.io/unschedulable-control-plane:NoSchedule`, so pods without a matching toleration cannot schedule there. Once the pods already running are moved, only pods that tolerate the taint can run there: the control-plane static pods (etcd, API server, controllers, scheduler), the DaemonSets, and any other pod with a matching toleration. Designed for compact clusters where most masters should remain schedulable but one or more should be marked unschedulable.

**Why a custom taint key?** On compact clusters, the OpenShift scheduler operator has `mastersSchedulable: true` and actively removes the standard `node-role.kubernetes.io/control-plane:NoSchedule` taint. Using the standard key would create a reconciliation loop between the policy and the scheduler operator. The custom key `autoshift.io/unschedulable-control-plane` avoids this conflict entirely.

**Impact on workloads:**
- **Application workloads**: No changes needed for new pods: pods without a toleration for the custom taint will not schedule on the dedicated node. `NoSchedule` does not evict pods that are already running there, so move them once after the taint is applied: `oc adm drain <node> --ignore-daemonsets --delete-emptydir-data`, then, once the drain has finished successfully, `oc adm uncordon <node>`. The drain stops on a pod that no controller manages and waits on PodDisruptionBudgets, so uncordoning early leaves pods on the node; the policy README has the details. Static control-plane pods and DaemonSets stay, and after the uncordon the taint keeps off any pod without a matching toleration.
- **System DaemonSets** (OVN-Kubernetes, CSI plugins, machine-config-daemon, and so on): Unaffected. These use `operator: Exists` tolerations that tolerate all taints.
- **Control plane components** (etcd, API server, scheduler, controllers): Unaffected. These run as static pods with all-taint tolerations.

| Variable | Type | Default | Notes |
|---|---|---|---|
| `unschedulable-control-plane` (label) | bool | `false` | Enables the policy |
| `config.unschedulableControlPlane.nodes` | list | | Required when enabled, unless `releaseAll` is set. Node names to taint, for example `master-4.my-cluster.example.com`. Each must be an existing control-plane node |
| `config.unschedulableControlPlane.releaseAll` | bool | `false` | Ignore `nodes` and remove the taint from every node that carries it. Use it to release the last tainted node before disabling the policy |

Node names live in config rather than labels: a label value is limited to 63 characters, which a node
hostname can exceed. Node names are usually specific to one cluster, so set the list in
`clusters/<name>.yaml`.

**Behavior:**
- A node named in the list must exist and carry `node-role.kubernetes.io/control-plane` or
  `node-role.kubernetes.io/master`; otherwise the policy fails with a message naming it. It never creates
  a Node.
- Removing a node from the list removes the taint from that node. Other taints on the node are kept.
- An empty `nodes` list fails, so the last tainted node is released with `releaseAll: true` instead. It overrides an inherited `nodes` list, because config is deep-merged and an empty list at the cluster level does not replace the clusterset's.
- To stop using the policy: set `releaseAll: true`, wait for the taints to be removed, then set the `unschedulable-control-plane` label to `'false'` and remove the config. Disabling the policy first leaves the taints in place.
- On a cluster with no non-control-plane node, the policy refuses to taint every control-plane node,
  because that would leave nowhere to schedule application workloads.

**Example: 5-node compact cluster with 1 unschedulable control plane node**

Install the cluster as a compact 5-node topology (`controlPlaneAgents: 5`, `workerAgents: 0`) so all masters are schedulable. Then use this policy to taint the node that should be dedicated:

```yaml
# autoshift/values/clusters/my-cluster.yaml
clusters:
  my-cluster:
    labels:
      unschedulable-control-plane: 'true'
    config:
      unschedulableControlPlane:
        nodes:
          - 'master-4.my-cluster.example.com'
```

To also run Red Hat OpenShift Data Foundation on the 4 schedulable nodes, combine with `storage-nodes` (baremetal) to label them explicitly:

```yaml
clusters:
  my-cluster:
    labels:
      # Dedicated control plane
      unschedulable-control-plane: 'true'
      # Storage nodes (exclude the dedicated CP node)
      storage-nodes: '4'
      storage-nodes-provider: 'baremetal'
      storage-nodes-node-1: 'master-0.my-cluster.example.com'
      storage-nodes-node-2: 'master-1.my-cluster.example.com'
      storage-nodes-node-3: 'master-2.my-cluster.example.com'
      storage-nodes-node-4: 'master-3.my-cluster.example.com'
      # Local storage + ODF
      local-storage: 'true'
      odf: 'true'
      odf-resource-profile: 'lean'
    config:
      unschedulableControlPlane:
        nodes:
          - 'master-4.my-cluster.example.com'
```

Red Hat OpenShift Data Foundation auto-enables `flexibleScaling` for 4 nodes (not a multiple of 3) and distributes OSDs across all 4 hosts.

### Master Nodes

Single Node OpenShift clusters and Compact Clusters have to rely on their master nodes to handle workloads. You might have to increase the number of pods per node in these resource constrained environments.

**Label:**

| Variable                          | Type              | Default Value             | Notes |
|-----------------------------------|-------------------|---------------------------|-------|
| `master-nodes`                    | bool              | `false`                   | Enables the master kubelet override policy |

**Config block** (`config.masterNodes`):

Every field is optional. Set only the settings you want the policy to enforce. When `master-nodes` is `true`, at least one field is required. Clusterset and cluster config deep-merge, so unused keys at the clusterset layer still land on every cluster.

| Field | Type | Description |
|-------|------|-------------|
| `maxPods` | int | Maximum pods per master node (up to 2500, hardware dependent). Also drives `podsPerCore` when master CPU capacity is known |
| `autoSizingReserved` | bool | When `true`, sets `spec.autoSizingReserved` so the kubelet sizes system and kube reserved resources |
| `systemReserved.memory` | string | Memory reserved for operating system processes, including etcd (for example `3Gi`) |
| `systemReserved.cpu` | string | CPU reserved for operating system processes (for example `500m`) |
| `kubeReserved.memory` | string | Memory reserved for kubelet and CRI-O (for example `1536Mi`) |
| `kubeReserved.cpu` | string | CPU reserved for kubelet and CRI-O (for example `500m`) |
| `evictionHard.memoryAvailable` | string | `memory.available` threshold (for example `500Mi`), written together with the disk thresholds |

`autoSizingReserved` is `spec.autoSizingReserved` on the `KubeletConfig`. It is not a `kubeletConfig` key. The policy fails when it is set together with any `systemReserved` or `kubeReserved` value, including values inherited from a clusterset deep-merge: the Machine Config Operator rejects that combination while a matching object would still report Compliant.

#### Migrating from the old `master-*` labels

Settings used to live on labels (`master-max-pods`, `master-system-reserved-memory`,
`master-system-reserved-cpu`, `master-kube-reserved-memory`, `master-kube-reserved-cpu`). Move them
into `config.masterNodes` and remove the labels. Until you do, the policy still reads each label when
the matching config field is empty, so an upgrade does not hit the "no settings" failure for clusters
that still carry those labels. There is no silent default when both config and label are unset: set
at least one field, or the policy fails with that message.

`evictionHard` replaces the kubelet default set, so `memory.available` is written with the disk thresholds (`imagefs.available` `15%`, `imagefs.inodesFree` `5%`, `nodefs.available` `10%`, `nodefs.inodesFree` `5%`). `policy-kubelet-eviction` stops asserting the master pool while `master-nodes` is enabled and this field is set. It does not delete a leftover `autoshift-eviction-master`. Leave the field unset to keep that policy, including `overrides.master`, as the writer.

#### Ownership transfer for master evictionHard

If `policy-kubelet-eviction` already created `autoshift-eviction-master`, enabling
`config.masterNodes.evictionHard.memoryAvailable` leaves that object on the cluster. The controller
does not prune unreferenced templates, and this policy does not tear the object down on the mode
change. Complete the transfer by hand after GitOps has applied the new config:

1. Confirm `master-nodes` is `'true'` and `config.masterNodes.evictionHard.memoryAvailable` is set on
   the target cluster.
2. Confirm `KubeletConfig/master-node-config` exists and carries `spec.kubeletConfig.evictionHard`
   with the disk thresholds and that memory value.
3. Wait until the rendered `policy-kubelet-eviction` no longer contains a `musthave` template for
   `autoshift-eviction-master`. Do not delete while that assertion is still present, or the policy
   recreates the object on the next reconcile.
4. Delete the previous writer on the spoke:

   ```bash
   oc delete kubeletconfig.machineconfiguration.openshift.io autoshift-eviction-master
   ```

5. After the next `policy-kubelet-eviction` reconciliation, confirm `autoshift-eviction-master` is
   still absent (`NotFound`).
6. Inspect every `KubeletConfig` pool selector, so any additional writer for the master pool shows
   up. Do not filter to expected names:

   ```bash
   oc get kubeletconfig.machineconfiguration.openshift.io \
     -o custom-columns=NAME:.metadata.name,POOL:.spec.machineConfigPoolSelector.matchLabels
   ```

   Expect only `master-node-config` to carry
   `pools.operator.machineconfiguration.openshift.io/master`. Changing a `KubeletConfig` rolls the
   master pool.

### Worker node kubelet

Same settings as [Master Nodes](#master-nodes), written to `KubeletConfig/worker-node-config` for the worker pool. `podsPerCore` uses the CPU capacity of the first worker that is not also a master or infra node.

**Label:** `worker-node-config` (bool, default `false`) enables this policy. It does not create MachineSets. The replica count is [`worker-nodes`](#worker-nodes).

**Config block** (`config.workerNodes`):

Every field is optional. Set only the settings you want the policy to enforce. When `worker-node-config` is `true`, at least one field is required. Clusterset and cluster config deep-merge, so unused keys at the clusterset layer still land on every cluster. The fields match `config.masterNodes`: `maxPods`, `autoSizingReserved`, `systemReserved.memory`, `systemReserved.cpu`, `kubeReserved.memory`, `kubeReserved.cpu`, and `evictionHard.memoryAvailable`.

`autoSizingReserved` is `spec.autoSizingReserved` on the `KubeletConfig`. It is not a `kubeletConfig` key. The policy fails when `autoSizingReserved` is `true` together with any `systemReserved` or `kubeReserved` value, including values inherited from a clusterset deep-merge. `false` leaves those reservations in place.

#### Migrating from the old `worker-*` labels

A missing `config` key in the rendered-config ConfigMap fails the policy. When that key is present and a `config.workerNodes` field is empty, the policy reads the matching label: `worker-max-pods`, `worker-system-reserved-memory`, `worker-system-reserved-cpu`, `worker-kube-reserved-memory`, or `worker-kube-reserved-cpu`. Set the config field and remove the label. There is no built-in default when both are unset: set at least one field, or the policy fails with that message.

`evictionHard` replaces the kubelet default set, so `memory.available` is written with the disk thresholds (`imagefs.available` `15%`, `imagefs.inodesFree` `5%`, `nodefs.available` `10%`, `nodefs.inodesFree` `5%`). `policy-kubelet-eviction` stops asserting the worker pool while `worker-node-config` is enabled and this field is set. It does not delete a leftover `autoshift-eviction-worker`. Leave the field unset to keep that policy, including `overrides.worker`, as the writer.

The hand-off matches [Ownership transfer for master evictionHard](#ownership-transfer-for-master-evictionhard). Use `worker-node-config`, `config.workerNodes.evictionHard.memoryAvailable`, `KubeletConfig/worker-node-config`, and `autoshift-eviction-worker`. Expect only `worker-node-config` to carry `pools.operator.machineconfiguration.openshift.io/worker`.

### Workload partitioning

CPU isolation through PerformanceProfile. Dedicates CPUs to the control plane (reserved) and makes the rest available for user workloads (isolated). See [workload-partitioning.md](workload-partitioning.md) for sizing guidelines, Non-Uniform Memory Access topology, and examples.

**Label:**

| Variable                          | Type              | Default Value             | Notes |
|-----------------------------------|-------------------|---------------------------|-------|
| `workload-partitioning`           | bool              | `false`                   | Enable the workload partitioning policy |

**Config block** (`config.workloadPartitioning`):

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `reservedCpus` | string | **(required)** | CPU set for control plane / operating system / platform (e.g., `0-11,60-71`) |
| `isolatedCpus` | string | **(required)** | CPU set for user workloads (e.g., `12-59,72-119`) |
| `nodeSelector` | map | `node-role.kubernetes.io/master: ''` | Which nodes the `PerformanceProfile` targets |
| `numaTopology` | string | | `single-numa-node`, `best-effort`, or `restricted` |
| `realTimeKernel` | bool | `false` | Enable the real-time kernel |
| `globallyDisableIrqLoadBalancing` | bool | `false` | Disable interrupt request load balancing on isolated CPUs |
| `hugepages.defaultSize` | string | | Default huge page size (`1G`, `2M`) |
| `hugepages.pages` | list | | List of `{size, count, node}` allocations |
| `machineConfigPoolSelector` | map | derived from the `node-role.kubernetes.io/<role>` key in `nodeSelector` | `MachineConfigPool` the profile targets |
| `performanceProfile` | map | | Full mode: `spec` (and optional `annotations`) passed through as the `PerformanceProfile` spec, which then needs `cpu.reserved`, `cpu.isolated` and `nodeSelector`. Wins over the fields in this table, which are then not required |

### Machine health checks

Automated node health monitoring and remediation.

| Variable                          | Type   | Default | Notes |
|-----------------------------------|--------|---------|-------|
| `machine-health-checks`           | bool   |         | Enable the `MachineHealthCheck` policy |
| `machine-health-checks-worker`    | bool   |         | Enable `MachineHealthCheck` (MHC) for all worker `MachineSets` (timeout=300s, `maxUnhealthy`=40%) |
| `machine-health-checks-infra`     | bool   |         | Enable MHC for all infra `MachineSets` (timeout=300s, `maxUnhealthy`=40%) |
| `machine-health-checks-storage`   | bool   |         | Enable MHC for storage `MachineSets` (timeout=600s, `maxUnhealthy`=1) |

**Notes:**
- Storage nodes are identified by `cluster.ocs.openshift.io/openshift-storage` label (same as OpenShift Data Foundation)
- Storage uses longer timeouts and `maxUnhealthy`=1 to allow Ceph recovery
- Never create `MachineHealthChecks` for control plane nodes

### Infra nodes

| Variable                            | Type              | Default Value             | Notes |
|-------------------------------------|-------------------|---------------------------|-------|
| `infra-nodes`                       | int               |                           | Number of infra nodes. If not set infra nodes are not managed, if 0 infra nodes will be deleted |
| `infra-nodes-provider`              | string            |                           | Provider type: `aws`, `vmware`, or `baremetal`. Bare metal reads the nodes from `config.infraNodes.nodes`, see [Bare-metal nodes](#bare-metal-nodes) |
| `infra-nodes-instance-type`         | string            |                           | AWS instance type |
| `infra-nodes-volume-size`           | int               |                           | AWS root volume size in GiB. Unset keeps the volume size of the worker `MachineSet` it copies |
| `infra-nodes-numcpu`                | int               |                           | Number of cpu per infra node |
| `infra-nodes-memory-mib`            | int               |                           | Memory mib per infra node |
| `infra-nodes-numcores-per-socket`   | int               |                           | Number of CPU Cores per socket |
| `infra-nodes-zone-[number]`         | string            |                           | Availability zone (e.g., infra-nodes-zone-1: 'us-east-2a') |



### Worker nodes

| Variable                            | Type              | Default Value             | Notes |
|-------------------------------------|-------------------|---------------------------|-------|
| `worker-nodes`                      | int               |                           | Number of worker nodes min if autoscale. If not set, worker MachineSets are not managed. A blank value removes the label and stops managing them. It does not delete existing MachineSets, because the AWS and VMware policies set pruneObjectBehavior to None |
| `worker-nodes-provider`             | string            |                           | Provider type: `aws` or `vmware`. Required: the worker `MachineSet` policies are placed only on clusters with one of these values |
| `worker-nodes-instance-type`        | string            |                           | AWS instance type |
| `worker-nodes-numcpu`               | int               |                           | Number of cpu per worker node |
| `worker-nodes-memory-mib`           | int               |                           | Memory mib per worker node |
| `worker-nodes-numcores-per-socket`  | int               |                           | Number of CPU Cores per socket |
| `worker-nodes-zone-[number]`        | string            |                           | Availability zone (e.g., worker-nodes-zone-1: 'us-east-2a') |

### Storage nodes

| Variable                            | Type           | Default Value | Notes |
| ----------------------------------- | -------------- | ------------- | ----- |
| `storage-nodes`                     | int            |               | Number of storage nodes min if autoscale. If not set, or blank, storage nodes are not managed. Existing storage `MachineSets` are not deleted, because the storage node policies set pruneObjectBehavior to None. The Local Storage Operator is not installed by this label: set `local-storage: 'true'` as well |
| `storage-nodes-numcpu`              | int            |               | Number of cpu per storage node  |
| `storage-nodes-memory-mib`          | int            |               | Memory mib per storage node |
| `storage-nodes-numcores-per-socket` | int            |               | Number of CPU Cores per socket |
| `storage-nodes-zone-[number]`       | string         |               | Availability zone (e.g., storage-nodes-zone-1: 'us-east-2a') |
| `storage-nodes-instance-type`       | string         |               | Instance type for cloud provider |
| `storage-nodes-region`              | string         |               | AWS region. Unset keeps the region of the worker `MachineSet` it copies |
| `storage-nodes-provider`            | string         |               | Provider type; valid choices: aws, vmware, baremetal |
| `storage-nodes-node-[iterator]`     | <list<String>> |               | List of node names to apply storage label to. Used for baremetal where `MachineSets` are not used. `config.storageNodes.nodes` takes precedence when set |

### Bare-metal nodes

Bare metal has no `MachineSet`, so AutoShift labels and taints existing nodes in place. List them
by Node name, as `oc get nodes` shows it, in the cluster's `config`. Placement still comes from the
labels: set `infra-nodes-provider` or `storage-nodes-provider` to `baremetal`, and `infra-nodes` or
`storage-nodes` to a count other than `0`. For infra the count only switches the policy on. For
storage it must equal the number of listed nodes, because the storage readiness check compares the
two.

```yaml
clusters:
  my-cluster:
    config:
      infraNodes:
        nodes:
          - name: 'infra-0.example.com'      # no taints key: the default infra taints
          - name: 'infra-1.example.com'
            taints:                          # replaces the defaults; [] means no taints
              - key: 'node-role.kubernetes.io/infra'
                effect: 'NoSchedule'
          - name: 'infra-2.example.com'
            removeTaints:                    # default taints minus NoExecute
              - key: 'node-role.kubernetes.io/infra'
                effect: 'NoExecute'
      storageNodes:
        infraRole: false                     # default true
        nodes:
          - name: 'storage-0.example.com'
            taints:
              - key: 'node.ocs.openshift.io/storage'
                value: 'true'
                effect: 'NoSchedule'
```

| Key | Type | Default | Notes |
|---|---|---|---|
| `infraNodes.nodes[].name` | string | | Node name. Required. A name with no matching Node fails the policy rather than creating one |
| `infraNodes.nodes[].taints` | list | `node-role.kubernetes.io/infra` with `NoSchedule` and `NoExecute` | Taints for this node, in Kubernetes `taints` form. The defaults match the infra `MachineSets`. `[]` adds no taints |
| `infraNodes.nodes[].removeTaints` | list | | Taints to remove, each a `key` with an optional `effect`. Without `effect` it matches every effect of the key. Wins over `taints` and the defaults |
| `storageNodes.infraRole` | bool | `true` | Whether storage nodes also get `node-role.kubernetes.io/infra`. `false` keeps them out of the infra role, and so out of the infra `MachineConfigPool` and the infra workload node selectors. Applies to the label-listed nodes too |
| `storageNodes.nodes[].name` | string | | Node name. Required. Wins over the `storage-nodes-node-[iterator]` labels |
| `storageNodes.nodes[].taints` | list | none | Taints for this node. Red Hat OpenShift Data Foundation tolerates `node.ocs.openshift.io/storage=true:NoSchedule` |
| `storageNodes.nodes[].removeTaints` | list | | Taints to remove, as for `infraNodes.nodes[].removeTaints`. Wins over `taints` |

The infra readiness check tests each listed node: the workload moves for ingress, monitoring, the image
registry and GitOps wait until every listed node is Ready with the infra role. Those workloads
tolerate only the `node-role.kubernetes.io/infra` taints, so any other taint on an infra node keeps
them off it.

A taint leaves a node only through `removeTaints`. Taking a taint out of `taints`, or a node out of
the list, leaves the node as it was, because the policies add and never subtract. While a taint
named in `removeTaints` is on a node, the policy rewrites that node once: the live `spec`, minus the
removed taints, plus any wanted taint it lacks. Labels merge as usual. After the taint is gone, the
entry can stay or go. Changing the `value` of a listed taint works the same way: the rewrite
replaces the taint with the same `key` and `effect`, since Kubernetes allows only one.

A cordoned node gets its labels but no taint change. The policy reports Compliant while it waits,
and the taints change on the first evaluation after the node is uncordoned.

Labels are never removed. Removing a node from a list or setting `infraRole: false` later leaves its
labels in place. Clean them up by hand:

```bash
oc label node <name> node-role.kubernetes.io/infra-
oc label node <name> cluster.ocs.openshift.io/openshift-storage-
```

### Red Hat Advanced Cluster Security

Container security across build, deploy, and runtime. Central and its configuration run on hub
clusters; every selected cluster runs `SecuredCluster`. Day 2 settings live in a `config.acs` block;
labels are reserved for the operator subscription and for choices that decide which policies are
placed on a cluster.

Three settings are labels rather than config, because each one selects which policies a cluster
receives: the authentication provider is `acs-auth-provider`, whether this cluster runs Central is
`acs-central`, and the baseline policies are `acs-default-policies`. Earlier releases took these as
`config.acs.auth.provider`, `config.acs.central.deploy` and `config.acs.defaultPolicies`; those keys
are no longer read and setting them has no effect.

**Labels:**

| Variable                          | Type              | Default Value             | Notes |
|-----------------------------------|-------------------|---------------------------|-------|
| `acs`                             | bool              |                           | If not set Advanced Cluster Security will not be managed |
| `acs-central`                     | bool              | `true`                    | Deploys Central on this hub. Opt out with `false`; a cluster with no such label still gets Central |
| `acs-default-policies`            | bool              | off                       | Deploy the baseline `SecurityPolicy` resources. Hub only, and requires the Config-as-Code component |
| `acs-auth-provider`               | string            | (unset)                   | Identity provider for Central. `openshift` configures OpenShift auth, which grants Admin to `config.acs.auth.adminGroup`. A cluster with no such label gets no auth configuration at all |
| `acs-registration`                | string            | `crs`                     | How secured clusters first authenticate to Central: `crs`, `manual`, or `initBundle` (legacy). Selects which registration policies are placed. Clusters with no such label get `crs` |
| `acs-subscription-name`           | string            | `rhacs-operator`          |       |
| `acs-channel`                     | string            | `stable`                  |       |
| `acs-version`                     | string            | (optional)                | Specific CSV version for controlled upgrades |
| `acs-source`                      | string            | `redhat-operators`        |       |
| `acs-source-namespace`            | string            | `openshift-marketplace`   |       |

**Config block** (`config.acs`):

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `egressConnectivity` | string | `Online` | `Online` or `Offline`; use `Offline` when disconnected |
| `scannerV4` | string | `Enabled` | Scanner V4 state. `SecuredCluster` maps `Enabled` to `AutoSense` |
| `scanner` | string | `AutoSense` | `SecuredCluster` Scanner v2: `AutoSense` or `Disabled` |
| `monitoring` | bool | `true` | OpenShift monitoring integration |
| `exposeMetrics` | string | | `Enabled` or `Disabled`; Prometheus endpoint on Central, Scanner and Scanner V4 |
| `networkPolicies` | string | | Network policy generation (`Enabled` or `Disabled`); omit to leave the default |
| `vmScanning` | bool | `false` | Technology Preview. Sets `ROX_VIRTUAL_MACHINES`; scanning also needs an agent inside each guest, which AutoShift does not manage |
| `configAsCode` | string | | `Enabled` or `Disabled`. Deploys the component that reconciles `SecurityPolicy` resources into Central. Disabling it silently stops `acs-default-policies` from taking effect |
| `telemetry` | bool | Operator default, enabled | Central telemetry reporting |
| `notifierSecretsEncryption` | bool | `false` | Encrypt notifier secrets at rest |
| `registryOverride` | string | | Override the image registry, for disconnected mirrors |
| `auditLogs` | string | `Auto` | OpenShift audit log collection: `Auto`, `Enabled`, `Disabled` |
| `fileActivityMonitoring` | string | `Disabled` | Technology Preview. Per-node file activity monitoring |
| `additionalCAs` | list | | Extra trusted root certificate authorities, as `{name, content}` entries |
| `pinToNodes` | string | | `None` or `InfraRole`. Shorthand that sets `nodeSelector` and `tolerations` itself; cannot be combined with them |
| `nodeSelector` | map | | Custom placement for Deployment-based components; ignored when `pinToNodes` is set |
| `tolerations` | list | | Custom taints to tolerate; ignored when `pinToNodes` is set |
| `db.size` | string | | Central database volume size, for example `100Gi` |
| `db.storageClassName` | string | | Blank uses the cluster default storage class |
| `db.claimName` | string | `central-db` | The Central database claim. Blank uses the Operator's own name. Naming a second claim leaves Central `Irreconcilable` while still reporting `Available` |
| `collector.collection` | string | `CORE_BPF` | `CORE_BPF` is recommended; `EBPF` is deprecated |
| `processBaselines.autoLock` | string | `Disabled` | Lock process baselines when the observation period ends |
| `processIndicators.persistence` | string | `Enabled` | Persist process indicators |
| `processIndicators.excludeOpenshiftNs` | string | `Disabled` | Drop indicators originating in OpenShift namespaces |
| `processIndicators.excludeNamespaceRegex` | string | | Additional namespaces to exclude |
| `admissionControl.enabled` | bool | `false` | Sets `enforcement`. The older `listenOn*` and `contactImageScanners` fields are deprecated |
| `admissionControl.bypass` | string | `BreakGlassAnnotation` | `BreakGlassAnnotation` or `Disabled` |
| `admissionControl.replicas` | int | `3` | Admission control pod replicas |
| `admissionControl.failurePolicy` | string | `Ignore` | `Ignore` fails open; `Fail` fails closed |
| `auth.minimumRole` | string | `None` | Minimum role for authenticated users. Hub only |
| `auth.adminGroup` | string | `cluster-admins` | Group mapped to the Admin role. Hub only |
| `central.endpoint` | string | | Blank discovers Central's route on this hub |
| `registration.validFor` | string | `168h` | Cluster registration secret lifetime. It only has to cover mint through registration, not the life of the cluster |
| `registration.maxClusters` | int | `1` | Clusters one secret can register. One secret is minted per secured cluster, so a leaked token registers exactly one cluster. Set a higher number to allow more |
| `registration.roxctlImage` | string | | Blank uses the image Central is running, which includes `roxctl`. If Central cannot be found, it falls back to `registry.redhat.io/advanced-cluster-security/rhacs-roxctl-rhel9` at the installed operator version, a tag that a disconnected mirror needs an `ImageTagMirrorSet` to resolve |

See the [policy README](../policies/stable/advanced-cluster-security/README.md) for the registration
modes and for where Central runs.

### Developer spaces

| Variable                              | Type              | Default Value             | Notes |
|---------------------------------------|-------------------|---------------------------|-------|
| `dev-spaces`                          | bool              |                           | If not set Developer Spaces will not be managed |
| `dev-spaces-channel`                  | string            | `stable`                  |       |
| `dev-spaces-version`                  | string            | (optional)                | Specific CSV version for controlled upgrades |
| `dev-spaces-source`                   | string            | `redhat-operators`        |       |
| `dev-spaces-source-namespace`         | string            | `openshift-marketplace`   |       |

### Developer hub

| Variable                          | Type              | Default Value             | Notes |
|-----------------------------------|-------------------|---------------------------|-------|
| `dev-hub`                         | bool              |                           | If not set Developer Hub will not be managed |
| `dev-hub-channel`                 | string            | `fast-1.9`                | The policy fallback when the label is unset. The `_example.yaml` label contract sets `fast-2.1` |
| `dev-hub-version`                 | string            | (optional)                | Specific CSV version for controlled upgrades |
| `dev-hub-source`                  | string            | `redhat-operators`        |       |
| `dev-hub-source-namespace`        | string            | `openshift-marketplace`   |       |

### OpenShift pipelines

| Variable                          | Type              | Default Value             | Notes |
|-----------------------------------|-------------------|---------------------------|-------|
| `pipelines`                       | bool              |                           | If not set OpenShift Pipelines will not be managed |
| `pipelines-channel`               | string            | `pipelines-1.21`          | The policy fallback when the label is unset. The `_example.yaml` label contract sets `pipelines-1.24` |
| `pipelines-version`               | string            | (optional)                | Specific CSV version for controlled upgrades |
| `pipelines-source`                | string            | `redhat-operators`        |       |
| `pipelines-source-namespace`      | string            | `openshift-marketplace`   |       |

### Trusted artifact signer

| Variable                          | Type              | Default Value             | Notes |
|-----------------------------------|-------------------|---------------------------|-------|
| `tas`                             | bool              |                           | If not set Trusted Artifact Signer will not be managed |
| `tas-channel`                     | string            | `stable`                  |       |
| `tas-version`                     | string            | (optional)                | Specific CSV version for controlled upgrades |
| `tas-source`                      | string            | `redhat-operators`        |       |
| `tas-source-namespace`            | string            | `openshift-marketplace`   |       |

### Quay

Red Hat Quay is a container registry. The policy installs the operator, deploys a `QuayRegistry`,
and optionally provisions its databases through CloudNativePG.

| Variable                          | Type              | Default Value             | Notes |
|-----------------------------------|-------------------|---------------------------|-------|
| `quay`                            | bool              |                           | If not set Quay will not be managed |
| `quay-channel`                    | string            | `stable-5.0`              |       |
| `quay-version`                    | string            | (optional)                | Specific CSV version for controlled upgrades |
| `quay-source`                     | string            | `redhat-operators`        |       |
| `quay-source-namespace`           | string            | `openshift-marketplace`   |       |
| `quay-db-mode`                    | string            | `bundled`                 | `bundled`, `managed`, or `external`. Set it before first deployment: changing it moves no data. See the following table |
| `quay-db-instances`               | int               | `2`                       | CloudNativePG replicas for the Quay database |
| `quay-clair-db-instances`         | int               | `2`                       | CloudNativePG replicas for the Clair database |
| `quay-db-backups`                 | bool              | `false`                   | Scheduled database backups. Requires `quay-db-mode: managed` and `odf` |
| `quay-dashboard`                  | bool              | `false`                   | Red Hat Quay health dashboard under **Observe** > **Dashboards (Perses)**. Requires `coo`. See [Dashboard](../policies/stable/quay/README.md#dashboard) |

**Database modes** (`quay-db-mode`):

| Mode | Behavior |
|------|----------|
| `bundled` | The Quay Operator runs its own PostgreSQL deployments. The shipped default, and appropriate for proof of concept clusters |
| `managed` | AutoShift provisions two CloudNativePG clusters, `quay-db` and `clair-db`. Requires `cloudnative-pg: 'true'` on the same cluster |
| `external` | You run both databases. Supply `DB_URI` and a `clair-config.yaml` in the `configSecretRef` Secret. See [External PostgreSQL](../policies/stable/quay/README.md#external-postgresql) |

> [!NOTE]
> Red Hat Quay and Clair must not share a database, so `managed` mode creates two separate
> CloudNativePG clusters. PgBouncer is not supported with Red Hat Quay or Clair, so neither
> database gets a connection pooler.

**Config block** (`config.quay`):

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `versions` | list | | Permitted operator CSV versions |
| `startingCSV` | string | | Initial install pin. An empty value lets Operator Lifecycle Manager choose |
| `superUsers` | list | `[quayadmin]` | Registry superusers. With OpenID Connect these are the OpenID Connect user names |
| `components.<kind>` | bool | `true` | Per component `managed` flag. Omit a component to leave it managed by the operator |
| `overrides.<kind>` | map | | Passed through to `spec.components[].overrides`. Accepts `affinity`, `annotations`, `env`, `labels`, `replicas`, `resources`, `securityContext`, `storageClassName`, `tls`, and `volumeSize`. See the warning that follows about `replicas` |
| `zoneSpread` | bool | `false` | Prefers separate zones and separate nodes for the `quay`, `clair`, and `mirror` pods. An explicit `overrides.<kind>.affinity` replaces it for that component |
| `infraNodes` | bool | `false` | Runs every pod in `quay-enterprise` on infra nodes through namespace annotations. The annotations are added only while `infra-nodes` is set to a count other than `'0'` and an infra node is Ready. Once added they stay, even if those conditions later stop holding or it is turned off, and keep pods off other nodes until removed by hand. See [Infra nodes](../policies/stable/quay/README.md#infra-nodes) |
| `alerts.enabled` | bool | `true` | Alerts for garbage collection that does not drain, repositories that do not finish mirroring, and pushed images that are not scanned. Needs the `monitoring` component managed. See [Alerts](../policies/stable/quay/README.md#alerts) |
| `alerts.severity` | string | `warning` | `severity` label on every alert |
| `alerts.garbageCollectionStalledFor` | duration | `6h` | How long a garbage collection queue must hold items before `QuayGarbageCollectionStalled` fires |
| `alerts.mirrorUnsyncedFor` | duration | `2h` | How long repositories configured for mirroring can stay out of sync before `QuayMirrorNotSynced` fires |
| `alerts.scanStalledFor` | duration | `1h` | The window for `QuaySecurityScanStalled`: it fires when images were pushed in this window and none were scanned. The alert waits 15 minutes before firing, so set more than `15m`: at `15m` a single push leaves the window as the wait ends |
| `clair` | map | | Non-sensitive Clair settings layered over the Clair configuration, such as `indexer.airgap` and `matcher.disable_updaters`. The Secret's `clair-config.yaml` wins over it. See [Clair settings](../policies/stable/quay/README.md#clair-settings) |
| `bootstrap.userInitialize` | bool | `false` | `FEATURE_USER_INITIALIZE`. Enables the unauthenticated first user endpoint, which works once: it refuses to run after any user exists |
| `bootstrap.xhrOnly` | bool | `true` | `BROWSER_API_CALLS_XHR_ONLY`. Restricts the registry API to browser calls |
| `bootstrap.userCreation` | bool | `false` | `FEATURE_USER_CREATION`. When false, only superusers create users |
| `bootstrap.programmatic` | bool | `false` | `FEATURE_PROGRAMMATIC_BOOTSTRAP`. Technology Preview in Red Hat Quay 3.18 |
| `tls.secretName` | string | | Name of a `kubernetes.io/tls` Secret for the registry certificate |
| `tls.certificate.issuerRef` | map | | Optional. Creates a cert-manager `Certificate` from this issuer |
| `tls.certificate.dnsNames` | list | | Optional. Defaults to the registry route host |
| `config` | map | | Extra `config.yaml` keys, merged after the preceding fields. Non-sensitive values only |
| `configSecretRef` | map | | `{name, namespace, key}` of a Secret holding sensitive `config.yaml` keys. AutoShift copies its `extra_ca_cert_*` keys into the config bundle as files, and layers its `clair-config.yaml` over the Clair configuration in every mode. In `managed` mode the CloudNativePG connection wins. See [Clair settings](../policies/stable/quay/README.md#clair-settings) |
| `dbBackupSchedule` | string | `0 4 * * *` | Cron schedule for database backups |
| `dbBackupRetention` | string | `30d` | Backup retention period |
| `dbImage` | string | | `quay-db-mode` `managed` only. PostgreSQL image for `quay-db` and `clair-db`. Empty means the CloudNativePG Operator default |
| `dbPrimaryUpdate` | string | `unsupervised` | `quay-db-mode` `managed` only. `supervised` updates the replicas and waits for a manual switchover of the primary. Needs two or more instances |

> [!WARNING]
> Setting `overrides.<kind>.replicas` while the horizontal pod autoscaler is managed is rejected by
> Red Hat Quay with `cannot override replicas with managed HPA`. This blocks the whole rollout: the
> `QuayRegistry` reports `RolloutBlocked` and no registry pods are created, even though the custom
> resource itself is valid. To pin replica counts, also set
> `components.horizontalpodautoscaler: false` in the same `config.quay` block.

> [!IMPORTANT]
> Values files are stored in Git, so credentials must never appear in `config.quay.config`. Put
> object storage keys, `DB_URI` for `external` mode, and OpenID Connect client secrets in a Secret
> that you create on the cluster, and reference it with `configSecretRef`. That Secret is merged
> last, so it overrides everything else.

The default configuration is secure: the unauthenticated first user endpoint is disabled and the
registry API is restricted to browser calls. A cluster with no OpenID Connect provider therefore has
no interactive administrator until you either configure OpenID Connect and list administrators in `superUsers`, or set
`bootstrap.userInitialize` and `bootstrap.xhrOnly` to bootstrap a local account by hand.

### OpenShift virtualization

| Variable                          | Type              | Default Value             | Notes |
|-----------------------------------|-------------------|---------------------------|-------|
| `virt`                            | bool              |                           | If not set OpenShift Virtualization will not be managed |
| `virt-channel`                    | string            | `stable`                  | KubeVirt-based virtualization platform for running VMs on OpenShift |
| `virt-version`                    | string            | (optional)                | Specific CSV version for controlled upgrades |
| `virt-source`                     | string            | `redhat-operators`        |       |
| `virt-source-namespace`           | string            | `openshift-marketplace`   |       |

### Developer OpenShift gitops

| Variable                              | Type              | Default Value             | Notes |
|---------------------------------------|-------------------|---------------------------|-------|
| `gitops-dev`                          | bool              |                           | If not set Developer OpenShift GitOps instances will not be managed |
| `gitops-dev-team-{INSERT_TEAM_NAME}`  | string        |                           | Team that can deploy onto cluster from dev team gitops. Must match a team in `config.gitops.teams` |

**Config block** (`config.gitops.teams.<team>.projects`):

AppProjects for the team, keyed by name. Each entry is the `AppProject` spec as written, created
where the team's Argo CD reads it and enforced exactly. With an agent, `default` is derived from the
agent settings and an entry named `default` replaces it. See
[Argo CD agent: Projects](gitops-agent.md#projects), which also covers labeling the namespaces a
team deploys into.

### Loki

| Variable                          | Type              | Default Value             | Notes |
|-----------------------------------|-------------------|---------------------------|-------|
| `loki`                            | bool              |                           | If not set Loki will not be managed. Dependent on OpenShift Data Foundation Multi Object Gateway |
| `loki-channel`                    | string            | `stable-6.7`              |       |
| `loki-version`                    | string            | (optional)                | Specific CSV version for controlled upgrades |
| `loki-source`                     | string            | `redhat-operators`        |       |
| `loki-source-namespace`           | string            | `openshift-marketplace`   |       |
| `loki-size`                       | string            | `1x.extra-small`          |       |
| `loki-storageclass`               | string            | `gp3-csi`                 |       |
| `loki-lokistack-name`             | string            | `logging-lokistack`       |       |

### OpenShift logging

| Variable                          | Type              | Default Value             | Notes |
|-----------------------------------|-------------------|---------------------------|-------|
| `logging`                         | bool              |                           | If not set OpenShift Logging will not be managed, Dependent on Loki and Cluster Observability Operator |
| `logging-channel`                 | string            | `stable-6.7`              |       |
| `logging-version`                 | string            | (optional)                | Specific CSV version for controlled upgrades |
| `logging-source`                  | string            | `redhat-operators`        |       |
| `logging-source-namespace`        | string            | `openshift-marketplace`   |       |

### Cluster Observability Operator

| Variable                          | Type              | Default Value             | Notes |
|-----------------------------------|-------------------|---------------------------|-------|
| `coo`                             | bool              |                           | If not set Cluster Observability Operator will not be managed |
| `coo-channel`                     | string            | `stable`                  |       |
| `coo-version`                     | string            | (optional)                | Specific CSV version for controlled upgrades |
| `coo-source`                      | string            | `redhat-operators`        |       |
| `coo-source-namespace`            | string            | `openshift-marketplace`   |       |

### Compliance Operator: apply a Security Technical Implementation Guide

| Variable                              | Type              | Default Value             | Notes |
|---------------------------------------|-------------------|---------------------------|-------|
| `compliance`                          | bool              |                           | If not set Compliance Operator will not be managed. Scans, pinned profiles and the remediation reject list are set in `config.compliance`; see [Compliance and STIG](compliance.md) |
| `compliance-auto-remediate`           | bool              | `true`                    |       |
| `compliance-storage-class`            | string            |                           | `StorageClass` for compliance scan raw results. Use when default `StorageClass` is not available on master nodes (e.g., Ceph RBD) |
| `compliance-subscription-name`        | string            | `compliance-operator`     |       |
| `compliance-version`                  | string            | (optional)                | Specific CSV version for controlled upgrades |
| `compliance-source`                   | string            | `redhat-operators`        |       |
| `compliance-source-namespace`         | string            | `openshift-marketplace`   |       |
| `compliance-channel`                  | string            | `stable`                  |       |

### LVM Storage Operator

| Variable                              | Type              | Default Value             | Notes |
|---------------------------------------|-------------------|---------------------------|-------|
| `lvm`                                 | bool              | `false`                   | If not set the LVM Operator will not be managed |
| `lvm-channel`                         | string            | `stable-4.22`             | Operator channel |
| `lvm-version`                         | string            | (optional)                | Specific CSV version for controlled upgrades |
| `lvm-source`                          | string            | `redhat-operators`        | Operator catalog source |
| `lvm-source-namespace`                | string            | `openshift-marketplace`   | Catalog namespace |
| `lvm-default`                         | bool              | `true`                    | Sets the lvm-operator as the default Storage Class |
| `lvm-fstype`                          | string            | `xfs`                     | Options `xfs` `ext4` |
| `lvm-size-percent`                    | int               | `90`                      | Percentage of the Volume Group to use for the thinpool |
| `lvm-overprovision-ratio`             | int               | `10`                      |       |

`lvm-default`, `lvm-fstype`, `lvm-size-percent` and `lvm-overprovision-ratio` shape the single `vg1`
device class, which claims every free disk on every node. To choose the disks, name the device
classes or limit them to some nodes, set `config.lvm.lvmCluster` instead: it is the LVMCluster
spec, passed through verbatim, and replaces `vg1` and those four labels. See
[the lvm policy README](../policies/stable/lvm/README.md).

### Local Storage Operator

| Variable                              | Type              | Default Value             | Notes |
|---------------------------------------|-------------------|---------------------------|-------|
| `local-storage`                       | bool              |                           | if not set to true, local storage will not be managed or deployed. |
| `local-storage-channel`               | string            | `stable`                  | Operator channel |
| `local-storage-version`               | string            | (optional)                | Specific CSV version for controlled upgrades |
| `local-storage-source`                | string            | `redhat-operators`        | Operator catalog source |
| `local-storage-source-namespace`      | string            | `openshift-marketplace`   | Catalog namespace |

Disks are selected in `config.localStorage`: `localVolumeSets` (LocalVolumeSet, filtered by type,
size, model and vendor) and `localVolumes` (LocalVolume, exact `devicePaths`). With neither set, one
default `nvme-localvolumeset` claims every disk of at least 200G on the Red Hat OpenShift Data Foundation storage nodes. See
[the local-storage policy README](../policies/stable/local-storage/README.md).

### Ansible automation platform

Labels install the operator and select modes. Instance settings live in `config.aap.instance`.

| Variable                         | Type      | Default Value              | Notes |
|----------------------------------|-----------|----------------------------|-------|
| `aap`                            | bool      | `true` or `false`          |  |
| `aap-channel`                    | string    | `stable-2.7`               |  |
| `aap-install-plan-approval`      | string    | `Automatic`                | Not read by the `aap` policy. Pin a version with `aap-version` instead |
| `aap-source`                     | string    | `redhat-operators`         |  |
| `aap-version`                    | string    | (optional)                 | Specific CSV version for controlled upgrades |
| `aap-noobaa-s3-storage`          | bool      | `false`                    | 'true' creates an OpenShift Data Foundation NooBaa bucket and backs Hub content with it. |
| `aap-custom-cabundle`            | bool      | `false`                    | 'true' injects the cluster CA bundle into the instance through the `user-ca-bundle` Secret. |

**Config block** (`config.aap`):

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `versions` | list | | Permitted operator CSV versions |
| `startingCSV` | string | | Initial install pin. An empty value lets Operator Lifecycle Manager choose |
| `instance` | map | | `AnsibleAutomationPlatform` spec fields. Any field of the spec is accepted |

Fields in `instance` use the custom resource's own names, which are snake_case, such as
`file_storage_size`, rather than the lowerCamelCase of AutoShift's own keys. List them with
`oc explain ansibleautomationplatform.spec --recursive`. A misspelled top-level field is rejected:
`policy-aap-instance` reports NonCompliant with `unknown field` and applies nothing. A misspelled
field inside a component block such as `hub`, `controller`, or `eda` is accepted and stored, but the
operator ignores it and every policy stays Compliant.

`policy-aap-ready-test` reports NonCompliant until the instance reconciles successfully, which covers
every enabled component. Check it after changing `instance`, because `policy-aap-instance` confirms
only that the spec was applied. Disabling a component that is already deployed does not remove its
custom resource, so a leftover failing `AutomationHub`, for example, keeps the check NonCompliant
until you delete it.

The instance spec starts from a base of the controller and Hub enabled, Event-Driven Ansible and
Red Hat Ansible Lightspeed disabled, and `redis_mode: standalone`. The mode labels add their fields,
and `instance` is merged last. The merge is key by key and a value in `instance` wins, including
`false`, `0`, and an empty string. A list replaces the default list whole. A field an earlier layer
adds cannot be removed from `instance`, only changed.

Hub content needs storage. Set `aap-noobaa-s3-storage`, or set it in `instance.hub`:

```yaml
config:
  aap:
    instance:
      eda:
        disabled: false
      hub:
        storage_type: file
        file_storage_size: 10Gi
        file_storage_storage_class: ocs-storagecluster-cephfs  # must support ReadWriteMany
```

To use your own S3 bucket, create a Secret in `ansible-automation-platform` on the cluster with
`s3-access-key-id`, `s3-secret-access-key`, and `s3-bucket-name`, plus `s3-region` or `s3-endpoint`,
then name it in the configuration. Credentials never go in a values file. `policy-aap-hub-s3-test`
reports when the Secret or one of its keys is missing.

```yaml
config:
  aap:
    instance:
      hub:
        storage_type: S3
        object_storage_s3_secret: aap-s3
```

**Deprecated labels.** These are still applied when set, and `config.aap.instance` wins over them.
Move each to the field shown.

| Label | Replacement in `config.aap.instance` |
|-------|--------------------------------------|
| `aap-hub-disabled` | `hub.disabled` |
| `aap-eda-disabled` | `eda.disabled` |
| `aap-lightspeed-disabled` | `lightspeed.disabled` |
| `aap-file-storage: 'true'` | `hub.storage_type: file` |
| `aap-storage-type` | `hub.storage_type` |
| `aap-file_storage_size` | `hub.file_storage_size` |
| `aap-file_storage_storage_class` | `hub.file_storage_storage_class` |

### OpenShift data foundation

| Variable                          | Type              | Default Value             | Notes |
|-----------------------------------|-------------------|---------------------------|-------|
| `odf`                             | bool              |                           | If not set OpenShift Data Foundation will not be managed. Uses local storage (`nvme-storageclass`) when `local-storage` is `'true'`, otherwise `odf-ocs-storage-class-name` |
| `odf-multi-cloud-gateway`         | string            |                           | values `standalone` or `standard`. Install OpenShift Data Foundation with only the NooBaa object gateway, or the full product |
| `odf-noobaa-pvpool`                | bool              |                           | if not set noobaa will be deployed with default settings. Recommended do not set for cloud providers. Use a persistent volume pool for storage |
| `odf-noobaa-store-size`            | string            |                           | example `500Gi`. if pvpool set. Size of noobaa backing store |
| `odf-noobaa-store-num-volumes`     | string            |                           | example `1`. if pvpool set. number of volumes |
| `odf-ocs-storage-class-name`      | string            |                           | if not using local-storage, storage class to use for Red Hat OpenShift Data Foundation |
| `odf-ocs-storage-size`            | string            |                           | storage size per nvme |
| `odf-ocs-storage-count`           | string            |                           | number of replica sets of nvme drives, note total amount will count * replicas |
| `odf-ocs-storage-replicas`        | string            |                           | replicas, `3` is recommended; if using `flexibleScaling` use `1` |
| `odf-ocs-flexible-scaling`        | bool              | `false`*                  | Sets failure domain to host and evenly spreads Object Storage Daemons over hosts. Defaults to true on baremetal with several storage nodes that is not a multiple of 3 |
| `odf-resource-profile`            | string            | `balanced`                | `lean`: suitable for clusters with limited resources, `balanced`: suitable for most use cases, `performance`: suitable for clusters with high amount of resources |
| `odf-default-storageclass`        | string            | `ocs-storagecluster-ceph-rbd` | Sets specified storage class as default and all others as non-default |
| `odf-csi-all-nodes`              | bool              | `false`                   | `true` tolerates every taint, so CSI plugins run on all nodes. `false` tolerates only the storage taint, so plugins run on untainted and storage nodes but not on nodes with other taints |
| `odf-multus`                     | bool              | `false`                   | `true` runs Ceph on the Multus networks in `config.odf.networks`: their NetworkAttachmentDefinitions are created first, and the StorageCluster selects them. Bare metal. See [Multus networks](../policies/stable/openshift-data-foundation/README.md#multus-networks) |
| `odf-channel`                     | string            | `stable-4.22`             |       |
| `odf-version`                     | string            | (optional)                | Specific CSV version for controlled upgrades |
| `odf-source`                      | string            | `redhat-operators`        |       |
| `odf-source-namespace`            | string            | `openshift-marketplace`   |       |

**Config block** (`config.odf.networks`, read only with `odf-multus: 'true'`): `public` and `cluster`, each optional, at least one required.

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `name` | string | `public-net` / `cluster-net` | NetworkAttachmentDefinition name in `openshift-storage` |
| `type` | string | `macvlan` | `macvlan`, `ipvlan` or `bridge`. Red Hat OpenShift Data Foundation supports only `macvlan` without a support exception |
| `master` | string | **(required for macvlan, ipvlan)** | Parent interface, the same name on every node |
| `bridge` | string | **(required for bridge)** | Host Linux bridge |
| `mode` | string | `bridge` (macvlan), `l2` (ipvlan) | CNI mode |
| `mtu` | int | | CNI MTU |
| `ipam` | map | **(required)** | Copied into the CNI config as written, with `type: whereabouts` when it has no type: `range`, `range_start`, `range_end`, `exclude`, `routes` |
| `config` | map or string | | Raw CNI config. Replaces `type`, `master`, `bridge`, `mode`, `mtu` and `ipam` |
| `addressRanges` | list | | CIDRs for StorageCluster `spec.network.addressRanges`, when Rook cannot detect them |

### OpenShift internal registry

| Variable                          | Type              | Default Value             | Notes |
|-----------------------------------|-------------------|---------------------------|-------|
| `imageregistry`                   | bool              | `false`                   | If not set OpenShift Internal Image Registry will not be managed |
| `imageregistry-management-state`  | string            | `Managed`                 | Can be set to `Managed` and `Unmanaged`, though only `Managed` is supported |
| `imageregistry-replicas`          | int               |                           | Need at least `2`, and read write many storage or object (S3) storage to support HA and Rolling Updates |
| `imageregistry-storage-type`      | string            |                           | Supported `s3` or `pvc`, s3 only supports NooBaa |
| `imageregistry-s3-region`         | string            |                           | If type is `s3` you can specify a region |
| `imageregistry-pvc-access-mode`   | string            |                           | Example `ReadWriteMany` |
| `imageregistry-pvc-size`          | string            | `100Gi`                   | PVC size (default: '100Gi') |
| `imageregistry-pvc-storage-class` | string            |                           | Example `ocs-storagecluster-ceph-rbd` |
| `imageregistry-pvc-volume-mode`   | string            | `Filesystem`              | Example `Block` or `Filesystem` |
| `imageregistry-rollout-strategy`  | string            | `Recreate`                | Example `RollingUpdate` if at least 2 or `Recreate` if only 1 |

### OpenShift DNS

The `openshift-dns` policy has no labels. It is placed on every cluster in the bound cluster sets and sets
`nodePlacement.tolerations` on the default `DNS` operator configuration to `operator: Exists`, so DNS pods
tolerate every taint.

### Project onboarding

Creates project Namespaces with their labels and RoleBindings to existing ClusterRoles or Roles, and
removes a Namespace or RoleBinding marked `state: absent`. Projects are declared under
`config.projectOnboarding.projects`, keyed by Namespace name, and validated when the `autoshift`
chart renders. A Namespace joins a network through an ordinary label that the network's
`namespaceSelector` matches. See `policies/stable/project-onboarding/README.md` for the full
reference, the deletion safeguard and a `ClusterUserDefinedNetwork` example.

> [!WARNING]
> `state: absent` on a project deletes the Namespace and everything in it, including virtual
> machines and PersistentVolumeClaims, on every cluster that config applies to. Only a Namespace the
> policy created is deleted. Removing an entry from config deletes nothing.

| Variable | Type | Default Value | Notes |
|----------|------|---------------|-------|
| `project-onboarding` | bool | `false` | Enables the policy. Requires at least one entry in `config.projectOnboarding.projects`, set on the clusterset, in the global config, or on a cluster that sets no `config.clusterSet` or names this clusterset in it |

| Config key | Type | Notes |
|------------|------|-------|
| `projectOnboarding.projects.<name>` | map | Namespace name, a DNS-1123 label. Platform namespaces such as `default`, `kube-*` and `openshift-*` are refused |
| `projectOnboarding.projects.<name>.displayName` | string | Optional `openshift.io/display-name` annotation |
| `projectOnboarding.projects.<name>.description` | string | Optional `openshift.io/description` annotation |
| `projectOnboarding.projects.<name>.labels` | map | Namespace labels with string values. The `autoshift.io`, `k8s.ovn.org`, `kubernetes.io`, `k8s.io` and `openshift.io` prefixes are reserved |
| `projectOnboarding.projects.<name>.state` | string | `present` (default) or `absent`. `absent` deletes the Namespace, only when the policy created it |
| `projectOnboarding.projects.<name>.roleBindings.<binding>.clusterRole` | string | An existing ClusterRole. Exactly one of `clusterRole` and `role`; the RoleBinding is named `autoshift-<binding>` |
| `projectOnboarding.projects.<name>.roleBindings.<binding>.role` | string | An existing Role in the project Namespace. No Role is created |
| `projectOnboarding.projects.<name>.roleBindings.<binding>.groups` | list | Group subjects. At least one subject across groups, users and ServiceAccounts per binding |
| `projectOnboarding.projects.<name>.roleBindings.<binding>.users` | list | User subjects |
| `projectOnboarding.projects.<name>.roleBindings.<binding>.serviceAccounts` | list | ServiceAccount subjects, each `name` and an optional `namespace` that defaults to the project |
| `projectOnboarding.projects.<name>.roleBindings.<binding>.state` | string | `present` (default) or `absent`. `absent` deletes the RoleBinding and needs no role or subjects |

### Kubernetes NMState Operator

The Kubernetes NMState Operator declaratively configures Red Hat CoreOS network settings including bonds, virtual local area networks, static routes, and DNS. Network configuration is defined through structured YAML under `config.networking` in clusterset or cluster values files.

See `policies/stable/nmstate/README.md` for detailed documentation and examples.

#### Operator labels

| Label                           | Type           | Default Value         | Notes                                                                             |
| ------------------------------- | -------------- | --------------------- | --------------------------------------------------------------------------------- |
| `nmstate`                       | bool           | `false`               | Enable or disable the NMState Operator                                               |
| `nmstate-channel`               | string         | `stable`              | Operator channel                                                                  |
| `nmstate-version`               | string         | (optional)            | Specific CSV version for controlled upgrades                                      |
| `nmstate-source`                | string         | `redhat-operators`    | Operator catalog source                                                           |
| `nmstate-source-namespace`      | string         | `openshift-marketplace` | Catalog namespace                                                               |

#### NNCP configuration

NNCPs are generated from `config.networking` in values files. Each interface gets its own NNCP for fault isolation.

| Config Path | Generated NNCP | Notes |
|---|---|---|
| `networking.interfaces.{id}` (bond) | `nmstate-bond-{id}` | One per bond |
| `networking.interfaces.{id}` (VLAN) | `nmstate-vlan-{id}` | One per VLAN |
| `networking.interfaces.{id}` (ethernet) | `nmstate-ethernet-{id}` | One per ethernet |
| `networking.interfaces.{id}` (`linux-bridge`) | `nmstate-linux-bridge-{id}` | One per Linux bridge. Day 2 only: left out of the install-time network |
| `networking.interfaces.{id}` (MAC VLAN) | `nmstate-mac-vlan-{id}` | One per MAC VLAN |
| `networking.ovsBridges.{id}` | `nmstate-ovs-bridge-{id}` | One per OVS bridge |
| routes + DNS + `ovnMappings` | `nmstate-network-config` | Combined |
| `hosts.{name}.networking` | `nmstate-host-{name}` | Per-host `nodeSelector` |

#### Interface properties

| Property | Type | Required | Notes |
|----------|------|----------|-------|
| `type` | string | Yes | `bond`, `vlan`, `ethernet`, `linux-bridge`, or `mac-vlan` |
| `base` | string | VLAN, MAC VLAN | Parent interface |
| `mode` | string | No | Bond mode (default `802.3ad`), or MAC VLAN mode (default `bridge`) |
| `promiscuous` | bool | No | MAC VLAN only. Default `true` |
| `name` | string | Yes | nmstate interface name (e.g., `bond0`) |
| `state` | string | No | `up` (default), `down` |
| `mtu` | int | No | maximum transmission unit size |
| `mac` | string | No | MAC address. When set, adds `identifier: mac-address` to NNCP (nmstate matches by MAC instead of name) |
| `ipv4` | string | No | `disabled` (default), `dhcp`, `static` |
| `ipv6` | string | No | `disabled` (default), `dhcp`, `autoconf`, `static` |
| `ports` | list | Bond, `linux-bridge` | Member interfaces. For a `linux-bridge`, each port is a name or a map with `name` plus nmstate port settings such as `vlan` |
| `miimon` | int | No | Media Independent Interface monitoring interval (bond only) |
| `id` | int | VLAN only | VLAN ID |
| `stp` | bool | No | `linux-bridge` only. Spanning Tree Protocol, default `false` |
| `mcastSnooping` | bool | No | `linux-bridge` only. Multicast snooping; omit to keep the kernel default (on) |
| `options` | map | No | `linux-bridge` only. Passed through to nmstate `bridge.options`; set `stp` and `mcastSnooping` with their own keys |
| `ethtool` | map | No | Passed through verbatim to nmstate, for example `ring` and `coalesce`. A host's `ethtool` block replaces the topology block; an empty block removes it |

#### NMState example: bond + VLAN with static IPs

```yaml
config:
  networking:
    interfaces:
      mgmt:
        type: bond
        name: bond0
        mode: 802.3ad
        ports: [eno1, eno2]
        ipv4: disabled
        ipv6: disabled
      mgmt-vlan:
        type: vlan
        name: bond0.100
        id: 100
        base: bond0
        ipv4: static
        ipv6: disabled
    routes:
      default:
        destination: 0.0.0.0/0
        gateway: 10.0.0.1
        interface: bond0.100
    dns:
      servers: [10.0.0.53]
  hosts:
    master-0:
      networking:
        interfaces:
          mgmt-vlan:
            ipv4:
              addresses:
                - ip: 10.0.0.10
                  prefixLength: 25
```

### Manual remediations

One policy per Security Technical Implementation Guide finding the Compliance Operator ships no automatic remediation for, because each needs a site decision: permitted registries, banner text, audit log destination.

| Variable                          | Type              | Default Value             | Notes |
|-----------------------------------|-------------------|---------------------------|-------|
| `manual-remediations`             | bool              |                           | Set gate. Places nothing on its own: each remediation also needs its own `manual-remediations-<name>: 'true'` label. Settings are under `config.manualRemediations`, and some members apply defaults when their key is unset; see [Compliance and STIG](compliance.md) |

### Helper job images

AutoShift runs a small number of its own Jobs that need only the `oc` command, such as the Red Hat
Advanced Cluster Security registration Job and the Vault initialization Job. Each resolves its image
at runtime, highest priority first:

1. `config.images.cli`, if set.
2. The cluster's own `openshift/cli` ImageStream. That entry is a digest against the release payload,
   so an ImageDigestMirrorSet rewrites it in a disconnected deployment and no ImageTagMirrorSet is
   required.
3. The in-cluster registry, which is the last resort and is absent wherever the registry Operator is
   set to `Removed`, as on bare metal and in most disconnected deployments.

Set the value only to pin a specific mirrored image. It belongs in `config`, not in a label: an image
reference contains characters that are not legal in a Kubernetes label value.

| Variable | Type | Default Value | Notes |
|----------|------|---------------|-------|
| `images.cli` | string | | Image for AutoShift helper Jobs. Blank resolves from the `openshift/cli` ImageStream |
