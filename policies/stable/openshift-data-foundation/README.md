# openshift-data-foundation

Installs Red Hat OpenShift Data Foundation (ODF) and creates its `StorageCluster`: full Ceph block,
file and object storage, or the Multicloud Object Gateway alone (the standalone configuration). On bare metal,
Ceph can run on dedicated Multus networks instead of the pod network.

## Policies

| Policy | Mode | Placed on | What it does |
|---|---|---|---|
| `policy-odf-operator-install` | enforce | `odf` | The `openshift-storage` namespace and the `odf-operator` subscription |
| `policy-storage-cluster` | enforce | standard, not `odf-multus` | The `StorageCluster` and the Ceph CSI tolerations. Waits for the Operator and the storage nodes |
| `policy-odf-multus-networks` | enforce | standard, `odf-multus` | One NetworkAttachmentDefinition per entry in `config.odf.networks` |
| `policy-storage-cluster-multus` | enforce | standard, `odf-multus` | The same `StorageCluster`, on the Multus networks. Also waits for `policy-odf-multus-networks` |
| `policy-storage-cluster-standalone` | enforce | standalone | A Multicloud Object Gateway only `StorageCluster` |
| `policy-storage-cluster-test` | inform | `odf` | The `StorageCluster` reports `Available` |
| `policy-default-storageclass` | enforce | standard | Makes `odf-default-storageclass` the default StorageClass |
| `policy-noobaa-backing-store` | enforce | `odf-noobaa-pvpool` | A PV pool backing store for NooBaa |
| `policy-noobaa-pdb-alert` | enforce | `odf` | Silences the NooBaa PodDisruptionBudget-at-limit alert |
| `policy-odf-console-plugin` | enforce | `odf` | Enables the ODF console plugin |

Standard means `odf-multi-cloud-gateway` is anything but `standalone`.

## Enabling

```yaml
clusters:
  my-cluster:
    labels:
      odf: 'true'
      odf-multi-cloud-gateway: 'standard'
```

Every label is listed in the
[values reference](../../../docs/values-reference.md#openshift-data-foundation).

## The StorageCluster spec

Without configuration, the policy builds the `StorageCluster` from the `odf-ocs-*` labels. Set
`config.odf.storageCluster` to write the whole spec yourself instead: it replaces the label-built
spec, field for field. `clustersets/non-ha-acps-odf-custom-example.yaml` shows one.

## Multus networks

By default Ceph traffic runs on the OpenShift pod network. On bare metal, ODF can put it on
dedicated networks through Multus:

- **public**: Ceph clients and every Ceph daemon. Moves storage traffic off the pod network.
- **cluster**: OSD replication and recovery only. Optional.

ODF recommends starting with the public network alone. A separate cluster network pays off only on
separate links: two networks sharing one NIC split the same bandwidth. The networks are chosen when
the `StorageCluster` is created, and ODF does not support moving a running cluster onto Multus or
between networks, so decide before the first install. The policy enforces this: if `odf-multus` is
set to `'true'` on a cluster whose `StorageCluster` already exists without Multus,
`policy-storage-cluster-multus` goes NonCompliant with a message saying so, and leaves the
`StorageCluster` unchanged.

### What the policies do

Set `odf-multus: 'true'` and describe the networks under `config.odf.networks`:

1. `policy-odf-multus-networks` creates one NetworkAttachmentDefinition per network in
   `openshift-storage`, named `public-net` and `cluster-net` unless `name` is set.
2. `policy-storage-cluster-multus` creates the `StorageCluster` only once those exist, because ODF
   requires the NADs before the `StorageCluster`. It sets `spec.network.provider: multus` and
   `spec.network.selectors` to `openshift-storage/<name>`.
3. `policy-storage-cluster` is not placed on the cluster. A policy dependency cannot be
   conditional, so the `StorageCluster` comes from one of two placements, as the standalone configuration does.

The label switches Multus on and `config.odf.networks` holds the data. Without the label, the
config is ignored, so the `StorageCluster` never selects NADs that no policy created. With the label
and no networks, `policy-odf-multus-networks` fails with a message that names the missing key,
and the `StorageCluster` waits.

With `config.odf.storageCluster`, the policy fills in `spec.network` where your spec leaves it unset
or empty: `provider`, `selectors` and `addressRanges`, each only when absent. Anything you write
there wins. The alternative, leaving the passthrough alone, would create the NADs and then a
`StorageCluster` that ignores them, which nothing would report.

### Network configuration

```yaml
clusters:
  my-cluster:
    labels:
      odf: 'true'
      odf-multi-cloud-gateway: 'standard'
      odf-multus: 'true'
    config:
      odf:
        networks:
          public:
            type: macvlan                # default
            master: eno8403              # parent interface, the same name on every node
            mode: bridge                 # default for macvlan
            ipam:                        # copied as written; type defaults to whereabouts
              range: 10.10.30.0/24
              exclude:
                - 10.10.30.0/26          # gateway and node shim addresses
              routes:
                - dst: 10.10.30.0/26     # pods reach the node shims
```

Each network is either structured, as above, or a raw CNI `config`, as a map or a JSON string, which
replaces `type`, `master`, `bridge`, `mode`, `mtu` and `ipam`. Every field is in the
[values reference](../../../docs/values-reference.md#openshift-data-foundation).

ODF's requirements for the NADs:

- **macvlan with whereabouts IPAM.** ODF supports no other CNI or IPAM without a support exception.
  The policy also accepts `ipvlan` and `bridge`, for clusters that have one.
- **One IP family.** IPv4 or IPv6, not both.
- **No address overlap.** No node address may fall in the pod range. Keep the node shim addresses
  out of it with `exclude`, or with a `range` that does not contain them.
- **A route to the nodes on the public network.** Its `ipam.routes` must cover the node shim
  addresses. The cluster network takes no routes: hosts never attach to it.
- **No address on the parent.** With whereabouts, the parent NIC, bond or VLAN needs none.

Clusterset and cluster config merge map by map. A cluster that inherits a `cluster` network from its
clusterset drops it with `cluster: null`.

If Rook cannot detect the networks' CIDRs, set `addressRanges` on an entry. It becomes
`spec.network.addressRanges.public` or `.cluster`, and Ceph's `public_network` or
`cluster_network`.

### The node shim

The public network needs every node to reach the Ceph pods on it, and a macvlan pod cannot talk to
its own host through the parent interface. ODF therefore requires a shim on each node: a `mac-vlan`
host interface on the same parent, with a static address on the public network. Without it, ODF does
not work.

The [nmstate policy](../nmstate/README.md#mac-vlan-interfaces) renders it. Give the parent no
address and the shim one address per host:

```yaml
    labels:
      nmstate: 'true'
    config:
      networking:
        interfaces:
          storage-nic:
            type: ethernet
            name: eno8403
            ipv4: disabled
            ipv6: disabled
          odf-public-shim:
            type: mac-vlan
            name: odf-pub-shim
            base: eno8403
            mode: bridge                 # default
            promiscuous: true            # default
            ipv4: static
            ipv6: disabled
      hosts:
        master-0:
          networking:
            interfaces:
              odf-public-shim:
                ipv4:
                  addresses:
                    - ip: 10.10.30.41
                      prefixLength: 24
```

Repeat the `hosts` entry for every node that runs Ceph or mounts ODF volumes. Each entry selects
its node as `<key>.<base domain>`; set `hostname` on the entry when the node name differs. Size the
shim's prefix to cover the pod range, as here, so the host reaches the pods without a route.
`networking.routes` always renders a next hop, so it cannot add the on-link route a smaller shim
block would need.

Apply the shim before ODF: the policies do not wait for nmstate.

### Before the StorageCluster

- **The whereabouts reconciler.** OpenShift does not deploy it for NADs created from YAML, and
  without it addresses from deleted pods are never released. Add the `whereabouts-shim` network to
  the cluster Network operator, as described in the OpenShift
  [secondary networks](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/html/multiple_networks/secondary-networks)
  documentation.
- **Validate the networks.** ODF ships a Multus validation tool, meant to run after the NADs exist
  and before the `StorageCluster` does. The policies create the `StorageCluster` as soon as the
  NADs are in place, so run the tool before enabling ODF on the cluster, against NADs created by
  hand from the same configuration.

## Removing the operator
Set `autoshift.io/odf` to `uninstall-operands` to delete the operator's top-level custom
resource instances and keep the operator, or to `uninstall` to delete them and then remove the
operator. Children that the operator's own kinds own are removed by their parent and waited for.
Instances that another operator owns or manages are left alone. `false` removes nothing. Deleting an
operand deletes what it runs, including its data.

| Policy | Runs on | Does |
|---|---|---|
| `policy-odf-remove-operands` | `uninstall`, `uninstall-operands` | Deletes every top-level operand |
| `policy-odf-operands-gone` | `uninstall`, `uninstall-operands` | Inform. NonCompliant until the top-level operands and their children are gone |
| `policy-odf-remove-operator` | `uninstall` | Removes the operator once `operands-gone` is Compliant |

Set the label to `false` once the teardown finishes. The custom resource definitions stay. See
[removing an operator](../../../docs/policy-behavior.md#removing-an-operator).

`tools/testdata/openshift-data-foundation-uninstall.yaml` gives the validation suite an operand to
discover. Replace its placeholder kind with one this operator's cluster service version owns.
