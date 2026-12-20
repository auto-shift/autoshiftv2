# nvidia-gpu-operator

Installs the NVIDIA GPU Operator from the certified catalog and creates its `ClusterPolicy`, which
builds and loads the driver and makes each GPU node advertise `nvidia.com/gpu` capacity. The
directory is under `policies/certified/` because the Operator ships in `certified-operators`.

## Policies

| Policy | Mode | What it does |
|---|---|---|
| `policy-nvidia-gpu-operator-install` | enforce | The `nvidia-gpu-operator` namespace, an OwnNamespace OperatorGroup and the `gpu-operator-certified` subscription |
| `policy-nvidia-gpu-cluster-policy` | enforce | `ClusterPolicy` `gpu-cluster-policy`: driver, container toolkit, device plugin, DCGM, GPU feature discovery, with `config.nvidia-gpu-operator.clusterPolicy` merged over the base. Waits for the Operator |
| `policy-nvidia-gpu-ready` | inform | The `ClusterPolicy` reports `Ready` with reason `Reconciled` |

## Enabling

```yaml
hubClusterSets:
  hub:
    labels:
      node-feature-discovery: 'true'
      nvidia-gpu-operator: 'true'
      nvidia-gpu-operator-subscription-name: gpu-operator-certified
      nvidia-gpu-operator-channel: v25.3
      nvidia-gpu-operator-source: certified-operators
      nvidia-gpu-operator-source-namespace: openshift-marketplace
      # nvidia-gpu-operator-version: 'gpu-operator-certified.v25.3.4'   # optional CSV pin
```

Set labels in values files only. The `cluster-labels` policy stamps them onto each cluster.

## Requires Node Feature Discovery

The Operator selects GPU nodes by the Node Feature Discovery label
`feature.node.kubernetes.io/pci-10de.present=true`. The
[node-feature-discovery](../../stable/node-feature-discovery/README.md) policy produces it with its
default configuration, which labels PCI devices by vendor. Enable both. A `workerConfig` override in
`config.nodeFeatureDiscovery` that drops `deviceLabelFields: [vendor]` leaves the Operator with no
nodes to manage and no error.

## Configuration

The `ClusterPolicy` spec is read from `config.nvidia-gpu-operator.clusterPolicy`, the same key the
version pin uses, and merged over the base in `manifests/cluster-policy/cluster-policy.yaml`. Maps
merge key by key and the configured value wins; lists replace the base whole.

The policy enforces the result with `mustonlyhave`, so it owns the whole `ClusterPolicy` spec. A
changed list entry replaces the old one rather than being added beside it, and a field removed from
config returns to its base value, or is removed from the cluster when the base does not set it. A hand
edit to the `ClusterPolicy` is reverted on the next evaluation, so change it through config. The
policy fails, naming the ConfigMap, when the cluster's rendered-config is missing, rather than
enforcing the base alone.

The base states the values the `ClusterPolicy` CRD defaults under the objects it sets, so that the
rendered spec matches the stored object. When config adds a sub-object that has CRD defaults of its
own, for example `devicePlugin.mps`, state those defaults in config too.

```yaml
hubClusterSets:
  hub:
    config:
      nvidia-gpu-operator:
        clusterPolicy:
          mig:
            strategy: mixed
          driver:
            upgradePolicy:
              maxParallelUpgrades: 2
```

Because config is per clusterset and per cluster, clusters with different GPU hardware can carry
different settings. Fields set through config must exist in the installed CRD too, as the next
section explains.

## The ClusterPolicy matches the channel

The API server rejects the whole `ClusterPolicy` on the first field its CRD does not define, with
`strict decoding error: unknown field "spec.<x>"`. The policy then reports the resource as
"missing, and cannot be created", which reads like a permissions or ordering problem rather than a
schema mismatch. Every field in the base spec exists in the CRD that the default channel, `v25.3`,
installs. Five fields from newer releases are left out for that reason:
`spec.cdi.nriPluginEnabled`, `spec.sandboxWorkloads.mode`, `spec.driver.licensingConfig.secretName`,
`spec.mps` and `spec.kataSandboxDevicePlugin`.

**When you change the channel or add config, check the result against the CRD**, for example with a
server-side dry run:

```bash
oc apply --dry-run=server -f <rendered ClusterPolicy>
```

`operator.use_ocp_driver_toolkit: true` builds the driver against the running Red Hat Enterprise
Linux CoreOS release rather than a pinned kernel, which is what lets it survive cluster upgrades.

## Disconnected

`gpu-operator-certified` comes from `registry.redhat.io/redhat/certified-operator-index`, not
`redhat-operator-index`, so the mirror needs that catalog too. `v25.3` is not the package's default
channel (`v26.7` is), so an oc-mirror ImageSetConfiguration that filters to `v25.3` must also set
`defaultChannel: v25.3`, or the mirrored catalog is invalid.

The driver images the Operator uses by default are in the bundle's related images
(`driver-image`, plus `driver-image-535` and `driver-image-570` in `v25.3.4`), so mirroring the
package brings them. With `use_ocp_driver_toolkit: true` the driver is built with the Driver
Toolkit image from the OpenShift release payload, which the platform mirror already carries. A
driver set through `config.nvidia-gpu-operator.clusterPolicy` (`driver.repository`, `driver.image`
or `driver.version`) is a different image that no catalog lists: mirror it yourself, and add its
registry to the cluster's mirror configuration.

The Operator also needs Node Feature Discovery (`nfd`, from `redhat-operator-index`) in the mirror;
see the preceding section on Node Feature Discovery.

## Install mode

The Operator's CSV declares `OwnNamespace=True`, `SingleNamespace=True` and `AllNamespaces=False`.
The shared operator-install chart defaults to an AllNamespaces OperatorGroup, which OLM refuses:

```
UnsupportedOperatorGroup: AllNamespaces InstallModeType not supported,
cannot configure to watch all namespaces
```

The CSV then never leaves `Failed`, while the policy reports only that the CSV was not found. This
policy sets `targetNamespaces: [nvidia-gpu-operator]`.

## A GPU node without a driver looks healthy

Until the driver stack finishes, which takes about 15 minutes on a new node, the node is `Ready` and
schedulable and reports no `nvidia.com/gpu` capacity, so GPU workloads stay `Pending` with no
obvious cause. `policy-nvidia-gpu-ready` asserts the `ClusterPolicy` `Ready` condition, which spans
the whole stack and names the component that is stuck.

The check requires the reason `Reconciled`, not only `Ready=True`. The Operator also reports
`Ready=True` with reason `NFDLabelsMissing` when no node has NFD labels, and `NoGPUNodes` when no node
carries `feature.node.kubernetes.io/pci-10de.present`, and deploys nothing in either case.

GPU nodes themselves come from the cluster, from MachineSets or bare-metal hosts that carry an NVIDIA
GPU.

## Verifying

```bash
oc get csv -n nvidia-gpu-operator
oc get clusterpolicy gpu-cluster-policy -o jsonpath='{.status.state}{"\n"}'
oc get pods -n nvidia-gpu-operator
oc get nodes -L feature.node.kubernetes.io/pci-10de.present
```

## Removing the operator
Set `autoshift.io/nvidia-gpu-operator` to `uninstall-operands` to delete the operator's top-level custom
resource instances and keep the operator, or to `uninstall` to delete them and then remove the
operator. Children that the operator's own kinds own are removed by their parent and waited for.
Instances that another operator owns or manages are left alone. `false` removes nothing. Deleting an
operand deletes what it runs, including its data.

| Policy | Runs on | Does |
|---|---|---|
| `policy-nvidia-gpu-remove-operands` | `uninstall`, `uninstall-operands` | Deletes every top-level operand |
| `policy-nvidia-gpu-operands-gone` | `uninstall`, `uninstall-operands` | Inform. NonCompliant until the top-level operands and their children are gone |
| `policy-nvidia-gpu-remove-operator` | `uninstall` | Removes the operator once `operands-gone` is Compliant |

Set the label to `false` once the teardown finishes. The custom resource definitions stay. See
[removing an operator](../../../docs/policy-behavior.md#removing-an-operator).

`tools/testdata/nvidia-gpu-operator-uninstall.yaml` gives the validation suite an operand to
discover. Replace its placeholder kind with one this operator's cluster service version owns.
