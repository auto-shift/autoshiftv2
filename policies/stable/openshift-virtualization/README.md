# openshift-virtualization

Installs Red Hat OpenShift Virtualization, applies the `HyperConverged` custom resource, can
keep or remove the legacy `br-data` bridge on `bond0`, and optionally creates the localnet
secondary networks that virtual machines attach to.

| Policy | Remediation | What it does |
|---|---|---|
| `policy-virt-operator-install` | `${REMEDIATION}` | Creates `openshift-cnv` and installs the operator through an `OperatorPolicy` |
| `policy-virtualization-hyperconverged` | `${REMEDIATION}` | Applies the `HyperConverged` custom resource with `mustonlyhave`. Waits for the operator install |
| `policy-virtualization-networks` | `${REMEDIATION}` | One localnet `ClusterUserDefinedNetwork` per entry in `config.networking.cudn.vlans` |
| `policy-virtualization-networks-ready` | inform | Reports a configured `ClusterUserDefinedNetwork` that is missing or not `NetworkCreated` |
| `policy-virtualization-bridge-map` | `${REMEDIATION}` | One OVN bridge-mapping `NodeNetworkConfigurationPolicy` per tagged VLAN. Placed only while `virt-br-data` is `present` |
| `policy-virtualization-bridge-map-ready` | inform | Reports a configured bridge-mapping `NodeNetworkConfigurationPolicy` that is missing |
| `policy-virtualization-br-data` | `${REMEDIATION}` | Legacy `br-data` bridge on `bond0`. `present` keeps it, `absent` removes the bridge, `remove` deletes the `NodeNetworkConfigurationPolicy` |
| `policy-virtualization-br-data-ready` | inform | `present` and `absent`: the `NodeNetworkConfigurationPolicy` has applied. `remove`: the object is gone |

## Labels

Set these in a clusterset or cluster values file, never directly on a `ManagedCluster`.

| Label | Default | Description |
|---|---|---|
| `virt` | `'false'` | Places the operator install and `HyperConverged` policies |
| `virt-networks` | `'false'` | Places the network policies, where `virt` is also `'true'` |
| `virt-br-data` | unset | `present` keeps the legacy `bond0` `br-data` bridge and places one bridge-mapping `NodeNetworkConfigurationPolicy` per tagged VLAN. `absent` removes the bridge and keeps `bond0-with-br-data`. `remove` deletes that object after `absent` has applied. `false` or unset does not place these policies. Needs `virt` and `nmstate` |
| `virt-subscription-name` | `kubevirt-hyperconverged` | Operator package name |
| `virt-channel` | `stable` | Operator channel |
| `virt-version` | none | Operator CSV to pin, when `config.virt.versions` is not set |
| `virt-source` | `redhat-operators` | Catalog source |
| `virt-source-namespace` | `openshift-marketplace` | Catalog source namespace |

## Virtual machine networks

A localnet network connects virtual machines to a physical network through an Open vSwitch bridge
on each node, such as a bridge on a bond. It takes two parts:

1. **The bridge and its OVN bridge mapping on the nodes**, from the nmstate policy:
   `config.networking.ovsBridges` builds the bridge on the bond, and `config.networking.ovnMappings`
   maps a localnet name to it. See the [nmstate README](../nmstate/README.md).
2. **A `ClusterUserDefinedNetwork` per VLAN**, from this policy, naming that localnet in
   `physicalNetworkName`.

```yaml
labels:
  nmstate: 'true'
  virt: 'true'
  virt-networks: 'true'
config:
  networking:
    ovsBridges:
      vmbr:
        name: br-vm
        ports:
          - bond1
    ovnMappings:
      vm:
        localnet: physnet-vm
        bridge: br-vm
    cudn:
      physicalNetworkName: physnet-vm   # default for every entry
      vlans:
        - id: 100                       # ClusterUserDefinedNetwork vlan-100, Namespace label vlan-100
        - id: 200
          name: storage-200
          mtu: 9000
        - name: flat-net                # untagged
          selectorKey: example.com/flat-net
```

| Key | Where | Default | Notes |
|---|---|---|---|
| `physicalNetworkName` | `cudn` or entry | none, required | An `ovnMappings` localnet. 1-253 characters, without `,` or `:` |
| `mtu` | `cudn` or entry | the OVN-Kubernetes default | 576-65536 |
| `id` | entry | none | VLAN ID, 1-4094, in access mode. Omit for an untagged network |
| `name` | entry | `vlan-<id>` | The `ClusterUserDefinedNetwork` name, and the attachment name a virtual machine references. Required without `id` |
| `selectorKey` | entry | `vlan-<id>`, or `name` without `id` | A Namespace that carries this label, with any value, joins the network |
| `env` | entry | none | Optional string. The network policy does not apply it. A tagged VLAN needs it when `virt-br-data` is `present` |
| `subnet` | entry | none | Optional string. Not part of the network spec. With `env`, it forms the default bridge-mapping name. Set `mappingName` instead to name that object exactly |
| `bridge` | `cudn` or entry | `br-data` | Bridge in the OVN mapping. Used only by the bridge-mapping policy |
| `mappingName` | entry | `<env>-<id>-vm-general-<subnet>` | `NodeNetworkConfigurationPolicy` name. A slash in `subnet` is written as a hyphen |

On a cluster installed with a custom `br-ex` on an OVS bond (`networking.brEx` in cluster-install),
the bond already sits under `br-phy`, a trunk. Do not build another bridge on it. Map the localnet to
`br-phy` and leave `ovsBridges` unset:

```yaml
config:
  networking:
    ovnMappings:
      vm:
        localnet: physnet-vm
        bridge: br-phy
    cudn:
      physicalNetworkName: physnet-vm
      vlans:
        - id: 300
```

With `brEx.vlan` unset the machine network is untagged on the trunk, and `br-ex` also works as the
bridge.

IP address management is always `Disabled`, because OpenShift Virtualization does not support it
on localnet networks for virtual machines. Addresses come from the physical network or the guest.
`env` and `subnet` are optional strings on a VLAN entry. The network policy does not copy them
onto the `ClusterUserDefinedNetwork`. While `virt-br-data` is `present`, each tagged VLAN also gets
a `NodeNetworkConfigurationPolicy` that maps its `physicalNetworkName` onto `bridge` (default
`br-data`). An entry with no `id` is untagged and gets no mapping. A tagged entry needs `env`, and
`subnet` or `mappingName`. `absent` and `remove` do not create those mappings.

When the `autoshift` chart renders, `autoshift/templates/_validate-virt-networks.tpl` checks the
shape of each `cudn` block where it is set: field names, types, VLAN ID and MTU ranges, and names.
A cluster inherits clusterset and global config that the chart cannot see, so the merged values are
checked by the policy on the managed cluster's rendered config: with no `vlans`, or an entry with no
`physicalNetworkName` on the entry or on `cudn`, the policy reports `NonCompliant` and applies
nothing.

### Join a network

Label the Namespace with the entry's `selectorKey`, for example `vlan-100: 'true'`.
OVN-Kubernetes then creates a `NetworkAttachmentDefinition` named after the network in that
Namespace. The selector must not match `default` or an `openshift-*` Namespace.

### Change or remove a network

The network spec of a `ClusterUserDefinedNetwork` cannot be changed after it is created. Changing
or removing `physicalNetworkName`, `mtu` or `id` for an existing entry is rejected by the API, and
`policy-virtualization-networks` reports `NonCompliant`. The policy does not re-create the network:
OVN-Kubernetes holds the delete while virtual machines use it. To change one, stop or move the
virtual machines on it, delete the `ClusterUserDefinedNetwork`, and let the policy create it again.

Changing `selectorKey` on an existing entry replaces the network's namespace selector, because the
policy enforces the spec exactly. Namespaces that carry only the old label leave the network, so
relabel them first.

Removing an entry from `vlans` leaves its `ClusterUserDefinedNetwork` in place. Delete it by hand
once nothing uses it.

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
| `present` | `br-data` up, with `bond0` as a port. Also places one bridge-mapping `NodeNetworkConfigurationPolicy` per tagged VLAN |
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

## Verify

```bash
oc get clusteruserdefinednetwork -l autoshift.io/managed-by=openshift-virtualization
oc get network-attachment-definitions -A
```
