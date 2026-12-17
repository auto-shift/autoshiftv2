# openshift-virtualization

Installs Red Hat OpenShift Virtualization, applies the `HyperConverged` custom resource, and can
keep or remove the legacy `br-data` bridge on `bond0`.

| Policy | Remediation | What it does |
|---|---|---|
| `policy-virt-operator-install` | `${REMEDIATION}` | Creates `openshift-cnv` and installs the operator through an `OperatorPolicy` |
| `policy-virtualization-hyperconverged` | `${REMEDIATION}` | Applies the `HyperConverged` custom resource with `mustonlyhave`. Waits for the operator install |
| `policy-virtualization-br-data` | `${REMEDIATION}` | Legacy `br-data` bridge on `bond0`. `present` keeps it, `absent` removes the bridge, `remove` deletes the `NodeNetworkConfigurationPolicy` |
| `policy-virtualization-br-data-ready` | inform | `present` and `absent`: the `NodeNetworkConfigurationPolicy` has applied. `remove`: the object is gone |

## Labels

Set these in a clusterset or cluster values file, never directly on a `ManagedCluster`.

| Label | Default | Description |
|---|---|---|
| `virt` | `'false'` | Places the operator install and `HyperConverged` policies |
| `virt-br-data` | unset | `present` keeps the legacy `bond0` `br-data` bridge. `absent` removes the bridge and keeps the `NodeNetworkConfigurationPolicy`. `remove` deletes that object after `absent` has applied. `false` or unset does not place the policy. Needs `virt` and `nmstate` |
| `virt-subscription-name` | `kubevirt-hyperconverged` | Operator package name |
| `virt-channel` | `stable` | Operator channel |
| `virt-version` | none | Operator CSV to pin, when `config.virt.versions` is not set |
| `virt-source` | `redhat-operators` | Catalog source |
| `virt-source-namespace` | `openshift-marketplace` | Catalog source namespace |

## Legacy bond0 bridge

Clusters that already run virtual machines on an Open vSwitch bridge named `br-data`, with the kernel
bond `bond0` as its port, keep that bridge through `policy-virtualization-br-data`. The
`NodeNetworkConfigurationPolicy` is named `bond0-with-br-data`, which is the object those clusters
already have.

The label `virt-br-data` chooses the desired state. The policy is placed only when that label is
`present`, `absent`, or `remove`, so a cluster that does not set it is left alone. That includes a
cluster installed with `networking.brEx` (`balance-slb` or `active-backup`): the bond already sits
under `br-phy`, and this policy must not attach `bond0` to a second bridge.

| Value | What is enforced |
|---|---|
| `present` | `br-data` up, with `bond0` as a port |
| `absent` | `br-data` `state: absent`, which removes the bridge and releases `bond0`. The `NodeNetworkConfigurationPolicy` stays |
| `remove` | Deletes `bond0-with-br-data` after `absent` has applied |
| `false`, or unset | The policy is not placed. The bridge stays as it is |

Set `present` on each cluster that still uses this bridge. Without that label the policy is not
placed, and the `NodeNetworkConfigurationPolicy` already on the cluster is left unmanaged.

`present` together with `networking.brEx` is refused when the chart renders, and the policy reports
an error and does not apply the bridge if that combination reaches a cluster. Map virtual machine
localnets to `br-phy` on that layout, and leave this label unset.

To remove the bridge, set `virt-br-data: absent` while `virt` and `nmstate` stay `'true'`. Virtual
machines still attached to `br-data` lose that network. Wait until `policy-virtualization-br-data-ready`
is Compliant. That is `Available` and `SuccessfullyConfigured` on `bond0-with-br-data`, and the
bridge is gone. The `NodeNetworkConfigurationPolicy` is still there, with `br-data` `state: absent`,
so the bridge does not come back.

Set `virt-br-data: remove` to delete that object. `remove` refuses while the object still brings
`br-data` up, or while the absent change has not finished. Wait until
`policy-virtualization-br-data-ready` is Compliant again: for `remove` that means the object is
gone. `networking.brEx` can be added once the label is `absent` or `remove`.

Deleting the policy, or deleting `bond0-with-br-data` by hand before `absent` has applied, does not
remove the bridge. NMState leaves the node network as it is when a `NodeNetworkConfigurationPolicy`
goes away. `absent` is the removal. `remove` only deletes the object.

The policy waits on `policy-nmstate` and `policy-nmstate-test`. On a cluster moving onto `br-ex`,
remove `br-data` before a host is migrated.
