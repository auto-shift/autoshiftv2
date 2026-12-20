# lvm AutoShift Policy

## Overview

Installs the LVM Storage (LVMS) operator and creates an `LVMCluster`, which turns local disks into
LVM thin pools and dynamically provisioned, node-local persistent volumes. Each device class
becomes a StorageClass named `lvms-<device class>`.

Enable the policy with `lvm: 'true'` on the clusterset or cluster.

| Policy | What it does |
|---|---|
| `policy-lvm-operator-install` | Namespace `openshift-storage` and the operator (`OperatorPolicy`) |
| `policy-lvmcluster` | The `LVMCluster` `lvmcluster` |
| `policy-lvmcluster-test` | Inform only: the LVMCluster and each device class report Ready |

## Two ways to configure the LVMCluster

### Labels (default)

One device class, `vg1`, that claims **every free disk on every node**. This suits single-node
clusters and nodes whose spare disks are all meant for LVMS.

```yaml
labels:
  lvm: 'true'
  lvm-default: 'true'             # lvms-vg1 becomes the default StorageClass
  lvm-fstype: xfs                 # xfs or ext4
  lvm-size-percent: 90            # share of the volume group used by the thin pool
  lvm-overprovision-ratio: 10
```

### Config: `config.lvm.lvmCluster`

The `LVMCluster` spec, passed through verbatim. When it is set, it replaces `vg1`, and the four
labels above are ignored. Use it when LVMS must not take every disk, for example on a cluster that
also runs ODF on the same nodes, or to name the device class or limit it to some nodes.

```yaml
labels:
  lvm: 'true'
config:
  lvm:
    lvmCluster:
      storage:
        deviceClasses:
          - name: local                    # StorageClass lvms-local
            default: false                 # keep another StorageClass as the default
            fstype: xfs
            deviceSelector:
              paths:
                - /dev/disk/by-path/pci-0000:04:00.0-nvme-1
            thinPoolConfig:
              name: thin-pool-1
              sizePercent: 90
              overprovisionRatio: 10
```

Notes:

- **Use stable device names.** Select disks by `/dev/disk/by-path` (the PCI slot, the same on
  identical hardware) or `/dev/disk/by-id`. Kernel names such as `/dev/nvme0n1` can change between
  boots. Paths that exist only on some nodes go in `optionalPaths`.
- **LVMS only claims empty disks.** A disk with partitions or a filesystem signature is skipped
  unless `forceWipeDevicesAndDestroyAllData: true` is set, which erases it.
- **Config mode is `mustonlyhave`.** The values own the whole spec, so removing a toleration or a
  field from `config.lvm.lvmCluster` removes it from the cluster as well.
- **Device classes are effectively immutable.** Renaming or removing one is not supported by LVMS,
  so the policy never drops one. If the live `LVMCluster` has a device class that
  `config.lvm.lvmCluster` does not declare, `policy-lvmcluster` goes NonCompliant with a message
  naming it and changes nothing. This is what happens when a cluster already running label mode,
  with its `vg1`, is switched to config mode. Either keep `vg1` in the configured device classes, or
  migrate by hand, as described in [Moving a cluster from label mode to config mode](#moving-a-cluster-from-label-mode-to-config-mode).
- **A missing rendered config fails the policy.** The mode is chosen from the cluster's
  rendered-config ConfigMap. If it is absent, the policy reports the error rather than falling back
  to label mode, whose `vg1` would claim every free disk.
- **Next to Local Storage Operator / ODF:** make sure the two never select the same disk. The LSO
  `LocalVolumeSet` filters by type, size, model and vendor only, so it can claim the disk you meant
  for LVMS if it gets there first. Give LSO explicit device paths, or exclude the LVMS disk another
  way. Check with Red Hat that LVMS and ODF on the same cluster is supported for your use case.
- `versions` and `startingCSV` under `config.lvm` pin the operator version, as for other operators.

## Moving a cluster from label mode to config mode

The policy must not be enforcing while the old `LVMCluster` is removed. Once it is deleted, the
live object has no device classes left, so the guard passes, and an enforcing policy would create
the new `LVMCluster` before the disks are wiped. Pause the policies first:

1. In the cluster's values, set the `lvm` label to `'false'`. This takes the LVM policies off the
   cluster. They use `pruneObjectBehavior: None`, so the operator, the `LVMCluster` and its volumes
   stay where they are.
2. Confirm the policies are gone before going further. On the hub,
   `oc get policy -n <cluster namespace> | grep lvm` must return nothing.
3. Move the workloads off `lvms-vg1` volumes, delete the `LVMCluster`, and wipe the disks it used.
   Check `oc get lvmvolumegroupnodestatus -n openshift-storage` returns nothing.
4. Set `config.lvm.lvmCluster` and set the `lvm` label back to `'true'`. The policy creates the
   new `LVMCluster` from the values.

## Verify

```bash
oc get lvmcluster -n openshift-storage
oc get lvmvolumegroupnodestatus -n openshift-storage
oc get storageclass | grep lvms-
```

## Removing the operator
Set `autoshift.io/lvm` to `uninstall-operands` to delete the operator's top-level custom
resource instances and keep the operator, or to `uninstall` to delete them and then remove the
operator. Children that the operator's own kinds own are removed by their parent and waited for.
Instances that another operator owns or manages are left alone. `false` removes nothing. Deleting an
operand deletes what it runs, including its data.

| Policy | Runs on | Does |
|---|---|---|
| `policy-lvm-remove-operands` | `uninstall`, `uninstall-operands` | Deletes every top-level operand |
| `policy-lvm-operands-gone` | `uninstall`, `uninstall-operands` | Inform. NonCompliant until the top-level operands and their children are gone |
| `policy-lvm-remove-operator` | `uninstall` | Removes the operator once `operands-gone` is Compliant |

Set the label to `false` once the teardown finishes. The custom resource definitions stay. See
[removing an operator](../../../docs/policy-behavior.md#removing-an-operator).

`tools/testdata/lvm-uninstall.yaml` gives the validation suite an operand to
discover. Replace its placeholder kind with one this operator's cluster service version owns.
