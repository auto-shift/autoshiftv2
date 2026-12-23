# local-storage AutoShift Policy

## Overview

Installs the Local Storage Operator (LSO) and turns local disks into persistent volumes, most often
for a Red Hat OpenShift Data Foundation `StorageCluster` built on local disks. Enable it with `local-storage: 'true'`.

`policy-local-volume-set` also waits for `policy-storage-nodes-test`, so set the `storage-nodes` label too.
Without it the policy stays Pending and no volumes are created.

| Policy | What it does |
|---|---|
| `policy-local-storage-operator-install` | Namespace `openshift-local-storage` and the operator (`OperatorPolicy`) |
| `policy-local-volume-set` | `LocalVolumeDiscovery`, `LocalVolumeSet`s and `LocalVolume`s from `config.localStorage` |

## Choosing disks

All of it lives under `config.localStorage`. A full commented example is in
`autoshift/values/clustersets/_example.yaml`.

| Key | Creates | Selects disks by |
|---|---|---|
| `localVolumeDiscovery` | `LocalVolumeDiscovery` `auto-discover-devices` (inventory only) | |
| `localVolumeSets.<id>` | `LocalVolumeSet` `<id>-localvolumeset` | `deviceInclusionSpec`: device type, size, model, vendor, rotational |
| `localVolumes.<id>` | `LocalVolume` `<id>-localvolume` | `devicePaths`: exact disks |
| neither of the two above | `LocalVolumeSet` `nvme-localvolumeset` | every disk ≥ 200G on nodes labeled `cluster.ocs.openshift.io/openshift-storage` |

Defaults for both `localVolumeSets` and `localVolumes` entries:

| Key | Default |
|---|---|
| `storageClassName` | `nvme-storageclass` (what the default Red Hat OpenShift Data Foundation `StorageCluster` consumes) |
| `volumeMode` | `Block` |
| `nodeSelector` | `cluster.ocs.openshift.io/openshift-storage: Exists` |
| `tolerations` | `node.ocs.openshift.io/storage`, `NoSchedule` |

### When to use `localVolumes`

A `LocalVolumeSet` claims every matching free disk. If some disks on a node must stay out of it,
for example one NVMe per node kept for LVM Storage, and they are the same model and size as the
others, no `deviceInclusionSpec` can tell them apart. List the disks you want instead:

```yaml
config:
  localStorage:
    localVolumes:
      odf:
        devicePaths:
          - /dev/disk/by-path/pci-0000:01:00.0-nvme-1
          - /dev/disk/by-path/pci-0000:02:00.0-nvme-1
          - /dev/disk/by-path/pci-0000:03:00.0-nvme-1
```

- Use stable names: `/dev/disk/by-path` (the PCI slot, the same across identical servers) or
  `/dev/disk/by-id`. Names that the kernel assigns, such as `/dev/nvme0n1`, can change between boots.
- One entry applies to every node its `nodeSelector` matches. If the paths differ between nodes,
  use one entry per group of nodes, each with its own `nodeSelector`.
- `devicePaths` is required. The policy fails with a message naming the entry if it is empty.
- Give a `LocalVolume` its own `storageClassName` when a `LocalVolumeSet` also exists. Two objects
  sharing `nvme-storageclass` means two controllers managing one StorageClass.
- Setting `localVolumes` (or `localVolumeSets`) stops the policy from creating the default
  `nvme-localvolumeset`. On a new cluster that is all it takes. On a cluster where
  `nvme-localvolumeset` already exists, the policy stops managing it but does not delete it
  (`pruneObjectBehavior: None`), and it has already claimed every disk of 200G or more, including
  the one you meant to keep free. Remove it by hand:
  1. Delete the `nvme-localvolumeset` LocalVolumeSet in `openshift-local-storage`.
  2. For each disk that must leave Local Storage Operator, such as the one meant for LVM Storage,
     make sure no PVC uses its PV, delete the PV, and wipe the disk (`wipefs -a` from a debug pod
     on the node).
  3. Disks that stay with Local Storage Operator are claimed again by the `LocalVolume`.

## Verify

```bash
oc get localvolumeset,localvolume -n openshift-local-storage
oc get pv -l storage.openshift.com/owner-kind
```
