# Hub Backup and Restore Policy

Red Hat Advanced Cluster Management hub disaster recovery, from the version 2.17 *Business continuity*
guide. The cluster backup and restore operator runs on the hub, backed by OpenShift APIs for Data
Protection and Velero, and writes the hub's managed clusters, applications, policies and
credentials to an object store on a cron schedule. A standby hub reads the same store continuously,
so it is warm when the active hub is lost.

This policy covers **hub** loss only. It does not protect anything running on a managed cluster:
see [`vm-backup`](../vm-backup/README.md) for virtual machines. Orchestrated application failover
and persistent volume replication are not implemented yet.

## Mode

The `autoshift.io/acm-failover` label carries the mode, and its values are the keys of the
mode-specific blocks in `config.acm-failover`:

| Label value | Role | Gets | Reads |
|---|---|---|---|
| `active` | Writes the backups | `BackupSchedule` | `config.acm-failover.active` |
| `passive` | Standby, continuously syncing | `Restore` | `config.acm-failover.passive` |
| `promote` | Standby taking over | activation `Restore`, then `BackupSchedule` | `config.acm-failover.passive.scope`, `config.acm-failover.promote.backupTimestamp`, `config.acm-failover.active` |
| `false` | No hub disaster recovery | nothing | none |

Every mode gets the object store and the `DataProtectionApplication`, because the standby restores
from the same bucket the active hub writes.

Mode is enforced at the **placement**, never inside a template. A template conditional that renders
nothing leaves an empty `ConfigurationPolicy`, and an empty `ConfigurationPolicy` reports
Compliant, which for a backup policy means a hub that reports healthy while backing up nothing.

The values are exact and lowercase. Any other value, such as `Active`, matches no placement and
would leave hub disaster recovery silently off, so the AutoShift chart refuses to render it, and
refuses `active`, `passive` or `promote` on a managed clusterset.

## Policies

| Policy | Runs on | Description |
|--------|---------|-------------|
| `policy-acm-failover-credentials-copy` | All modes | `sourceSecretRef` only: copies the named hub Secret to this hub as `acm-failover-s3-source`. Renders nothing in the other credential modes |
| `policy-acm-failover-stage-test` | All modes | Inform: the staged copy arrived. Gates the storage policy, which reads it |
| `policy-acm-failover-storage` | All modes | The `ObjectBucketClaim` (`obc` backend only) and the `DataProtectionApplication` that points Velero at the bucket |
| `policy-acm-failover-credentials-test` | All modes | Inform: the credentials Secret Velero opens exists. Existence only, never contents |
| `policy-acm-failover-exclusions-test` | All modes | Inform: the root AutoShift Application carries `velero.io/exclude-from-backup: "true"`. Reported, not enforced |
| `policy-acm-failover-storage-test` | All modes | Inform: the `DataProtectionApplication` is Reconciled and the `BackupStorageLocation` is Available |
| `policy-acm-failover-schedule` | `active`, `promote` | The `BackupSchedule`. On `promote`, written once the activation `Restore` has finished |
| `policy-acm-failover-schedule-test` | `active`, `promote` | Inform: the schedule phase is `Enabled` |
| `policy-acm-failover-restore` | `passive` | The continuously syncing `Restore`, after deleting any `BackupSchedule` and activation `Restore` left from an earlier active role |
| `policy-acm-failover-restore-test` | `passive` | Inform: the restore phase is `Enabled` |
| `policy-acm-failover-activate` | `promote` | Deletes the sync `Restore`, then writes the activation `Restore` that takes the managed clusters |
| `policy-acm-failover-activate-test` | `promote` | Inform: the activation `Restore` phase is `Finished` |

## Placement

| Placement | Criteria |
|-----------|----------|
| `placement-policy-acm-failover` | `cluster-type: 'hub'` AND `acm-failover` in (`active`, `passive`, `promote`) |
| `placement-policy-acm-failover-active` | `cluster-type: 'hub'` AND `acm-failover` in (`active`, `promote`) |
| `placement-policy-acm-failover-passive` | `cluster-type: 'hub'` AND `acm-failover: 'passive'` |
| `placement-policy-acm-failover-promote` | `cluster-type: 'hub'` AND `acm-failover: 'promote'` |

## Dependencies

`policy-acm-failover-storage` depends on `policy-acm-mch-install`, because enabling the
`cluster-backup` component on the `MultiClusterHub` is what creates the
`open-cluster-management-backup` namespace and installs OpenShift APIs for Data Protection.
`policy-acm-failover-storage` also depends on `policy-acm-failover-stage-test`, so with a
`sourceSecretRef` it reads the staged copy only once it exists.

Copying and reading are separate policies on purpose. Template resolution is all-or-nothing, so a
policy that failed on the copy's contents would also stop refreshing the copy, and a corrected Secret
on the hub would never arrive. Kept apart, a corrected Secret always lands and the storage policy
recovers on its own.

Everything else chains off the storage readiness gate, so no schedule or restore is created
against a storage location that does not work.

## Storage backends

`config.acm-failover.storage.type` picks the backend.

### `s3`

Amazon Simple Storage Service, or **any S3-compatible object store** reached through
`storage.endpoint`: NetApp StorageGRID, Pure Storage FlashBlade, Dell ECS, MinIO, Ceph RADOS
Gateway, Wasabi. Setting `endpoint` also turns on path-style addressing, which on-site
appliances need because virtual-host style addressing requires wildcard DNS.

A bucket outside the fleet is the only correct choice for real hub recovery: backup storage has to
outlive the hub it protects.

Credentials are never in values. Create the Secret out of band:

```bash
oc create secret generic cloud-credentials -n open-cluster-management-backup \
  --from-file=cloud=./credentials-velero
```

where `credentials-velero` is a Velero credentials file:

```ini
[default]
aws_access_key_id=<key>
aws_secret_access_key=<secret>
```

Point `config.acm-failover.storage.configSecretRef` at it. Set `endpoint` for an S3-compatible store
such as MinIO or Ceph RADOS Gateway; leave it blank for AWS S3. The endpoint must be https unless
`storage.allowInsecureEndpoint` is `true`. A private endpoint's trust bundle comes from a ConfigMap
named by `caRef`, read on each hub the policy configures, so create it on both hubs of the pair.

If `bucket` is empty, and the `sourceSecretRef` Secret has no `bucketnames` key, the policy fails with an explicit message rather than creating a
`DataProtectionApplication` with no bucket.

### `azure` and `gcp`

Azure Blob Storage and Google Cloud Storage. `azure` additionally needs
`storage.azure.resourceGroup`, `.storageAccount` and `.subscriptionId`; the policy fails loudly if
any is missing.

### Object stores this policy has never heard of

The backends above are conveniences, not a closed list. Three escape hatches keep an unforeseen
appliance configurable from values alone, with no change to this policy:

| Key | Effect |
|---|---|
| `storage.config` | Free-form map merged **last** into the Velero configuration, so it wins over everything derived |
| `storage.provider` | Overrides the Velero provider derived from `type` |
| `storage.plugins` | Overrides the derived `defaultPlugins` list |

The case that comes up most: several S3-compatible appliances reject the newer checksum headers
Velero sends, and need `checksumAlgorithm` set to an empty string.

```yaml
storage:
  type: s3
  bucket: acm-hub-backups
  region: us-east-1
  endpoint: https://storagegrid.example.com:8082
  caRef:
    name: storagegrid-ca
    namespace: open-cluster-management-backup
    key: ca-bundle.crt
  config:
    checksumAlgorithm: ''
```

### `obc`

An `ObjectBucketClaim` against the local NooBaa from Red Hat OpenShift Data Foundation, wired up automatically: the policy derives the
Velero credentials Secret from the claim's generated Secret and trusts the in-cluster endpoint
through the service CA.

**Lab and sandbox only.** A bucket that lives on the hub cannot survive the hub, which is the exact
failure this policy exists to cover. It is useful for exercising the workflow before a real bucket
exists.

While the claim is still binding the policy emits the claim but no `DataProtectionApplication`,
rather than one pointing at an empty bucket. `policy-acm-failover-storage-test` reports the
not-ready state.

## OpenShift APIs for Data Protection, and disconnected

This policy does not install OADP. Enabling the `cluster-backup` component on the `MultiClusterHub`
installs it, into `open-cluster-management-backup`, and creating a second Subscription for the same
package would collide with it.

Two consequences:

**Disconnected deployments must still mirror it.** `generate-imageset-config.sh` discovers operators
from `{operator}-subscription-name` labels, so a clusterset that enables `acm-failover` must also
carry `acm-failover-subscription-name: redhat-oadp-operator`. Those labels create no Subscription;
they exist so the mirror contains OADP. Without them a disconnected hub cannot install it.

**OADP allows one DataProtectionApplication per installation namespace.** A second one reports
`only one DPA CR can exist per OADP installation namespace` and does nothing. This policy therefore owns
the `DataProtectionApplication` in `open-cluster-management-backup`, and nothing else can create one
there. The `vm-backup` policy uses `openshift-adp` on managed clusters for that reason.

A hub can carry both installations. `oadp` and `vm-backup` install OpenShift APIs for Data
Protection again in `openshift-adp`, with its own `OperatorGroup` scoped to that namespace, and
neither installation reconciles anything in the other's namespace.

## Nothing is allowed to fail quietly

Every input that the policy cannot do without stops it loudly rather than rendering something
harmless. An empty `ConfigurationPolicy` reports Compliant, so silence is the failure mode this
policy set is built to avoid.

| Missing or wrong | What happens |
|---|---|
| `storage.type` not one of the four | Template fails, naming the value it got |
| `storage.bucket` empty on any backend but `obc`, with no `bucketnames` key in the `sourceSecretRef` Secret | Template fails rather than configure Velero with no bucket |
| The S3 URL is not https | Template fails, wherever the URL came from, unless `storage.allowInsecureEndpoint` is `true` |
| `storage.config.publicUrl` is not https | Template fails unless `storage.allowInsecureEndpoint` is `true`: signed download URLs carry backup contents |
| `sourceSecretRef` with a provider other than `aws` | Template fails: the file it builds is an AWS credentials file. Use `configSecretRef` with a file in the provider's own format |
| `caRef` set with no `name` | Template fails rather than write a `DataProtectionApplication` with no `caCert` |
| The `sourceSecretRef` Secret is missing on the hub | `policy-acm-failover-credentials-copy` fails, naming it |
| The staged copy is empty or lacks `access_key_id` or `access_key_secret` | Template fails. Correcting the Secret on the hub is enough: the copy is a separate policy, so it still refreshes |
| `storage.endpoint` set but `storage.region` empty | Template fails. OpenShift APIs for Data Protection requires a region whenever an S3 URL is configured, and without one it creates no `BackupStorageLocation` while this policy still reports Compliant. The `obc` backend is unaffected: it always sets a region |
| `storage.azure.*` incomplete | Template fails, naming the missing field |
| `caRef` set but the ConfigMap is absent or the key empty | Template fails; omitting `caCert` would leave Velero unable to verify the endpoint while the policy looked healthy |
| The credentials Secret is absent | `policy-acm-failover-credentials-test` reports it by name |
| `active.veleroSchedule` empty | Template fails; a schedule with no cron never produces a backup |
| `passive.cleanupBeforeRestore` invalid | Template fails, listing the accepted values |
| `promote.backupTimestamp` not 14 digits, or no backup of a type within a minute of it is visible on the hub | Template fails, naming the backup, rather than writing a `Restore` that fails for good |
| The `ObjectBucketClaim` has not bound | No `DataProtectionApplication` is written, and the claim itself keeps the policy non-empty so it cannot report Compliant having done nothing |

The remaining defaults are genuine documented fallbacks (`veleroTtl`, `restoreSyncInterval`, the
conventional Secret name and key), each with a check behind it.

## Promotion is a push to Git

The standby's `Restore` sets `veleroManagedClustersBackupName: skip`. It keeps pulling credentials
and hub resources so it stays warm, but it never restores the managed-cluster activation data, so
it never tries to take the fleet from a healthy active hub.

Promotion is the label value `promote`, never `active`, so a standby that restored the active hub's
configuration cannot take its fleet. The cluster backup operator runs one `Restore` at a time and
rejects a `BackupSchedule` while a `Restore` runs, so each step waits on the one before it:
`policy-acm-failover-activate` deletes the sync `Restore`, then writes the activation `Restore`, and
`policy-acm-failover-schedule` writes the `BackupSchedule` once that `Restore` is `Finished`. A hub
set back to `passive` has its `BackupSchedule` deleted before its sync `Restore` is written, and its
activation `Restore` deleted, so a later promotion runs a fresh restore. See
[Promoting the standby](../../../docs/disaster-recovery.md#promoting-the-standby).

## AutoShift excludes itself from backups

`autoshift/templates/autoshift-app-set.yaml`, `cluster-config-configmaps.yaml` and
`cluster-labels-configmaps.yaml` all label their Argo CD objects
`velero.io/exclude-from-backup: "true"`. A restored hub therefore rebuilds AutoShift from Git
rather than from a Velero snapshot, which is what you want: the snapshot would carry the old hub's
Application state. Do not remove those labels, and add the same label to any new Argo CD object.

## Known limitation: enabling a MultiClusterHub component is not reversible from values

Enabling this policy adds `cluster-backup` to `spec.overrides.components` on the `MultiClusterHub`,
alongside `siteconfig` from the cluster provisioning flow.

`musthave` does not remove list entries, so setting `acm-failover` back to `false` leaves the
component enabled and the policy still reports Compliant. Disable it by editing the
`MultiClusterHub` directly.

This is pre-existing behaviour rather than something this policy introduced: `siteconfig` has the
same property. Making it reversible needs the read-modify-write plus `mustonlyhave` pattern that
`policy-acm-addon-tuning` already uses on `ClusterManagementAddOn`, which is a change to the most
load-bearing object on the hub and belongs in its own review.

## Verification

```bash
oc get schedules -A | grep acm
oc get backupschedule -n open-cluster-management-backup
oc get restore -n open-cluster-management-backup
oc get backupstoragelocation -n open-cluster-management-backup
```

A healthy active hub on Red Hat Advanced Cluster Management 2.17 produces five
`schedule.velero.io` resources, not the four the product documentation lists: credentials,
resources, generic resources, managed clusters, and validation policy.

A `BackupSchedule` phase of `BackupCollision` means a second hub is writing to the same storage
location and backups have stopped on both.
