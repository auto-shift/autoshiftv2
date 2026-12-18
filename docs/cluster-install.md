# Provisioning clusters with AutoShift

This guide covers provisioning OpenShift clusters by using AutoShift's cluster-install policies. AutoShift supports multiple platforms:

- **Baremetal**: Red Hat Advanced Cluster Management for Kubernetes Assisted Installer + SiteConfig operator
- **AWS**: Hive `ClusterDeployment`, installer-provisioned infrastructure
- **vSphere**: Hive `ClusterDeployment`, installer-provisioned infrastructure (VMware)

## Overview

AutoShift provisions clusters through Red Hat Advanced Cluster Management policies that chain together. The `platform` field in `clusterInstall` determines which policies process the cluster:

**Shared policies (all platforms):**
1. **policy-cluster-install-prereqs** - Creates the cluster namespace, `ClusterImageSet`, and `KlusterletAddonConfig`
2. **policy-cluster-install-secrets** - Copies pull secrets (and BMC credentials for baremetal) into the cluster namespace

**Baremetal (`platform: baremetal`, default):**
3. **policy-cluster-install-siteconfig** - Creates SiteConfig resources (ConfigMaps + `ClusterInstance`) that drive the Assisted Installer

**AWS (`platform: aws`):**
3. **policy-cluster-install-aws** - Creates Secrets, `ClusterDeployment`, `MachinePool`, and `ManagedCluster` for Hive installer-provisioned infrastructure install

**vSphere (`platform: vmware`):**
3. **policy-cluster-install-vmware** - Creates Secrets (vCenter credentials, CA, pull secret, install-config), `ClusterDeployment`, `MachinePool`, and `ManagedCluster` for Hive installer-provisioned infrastructure install

Each policy depends on the previous one being Compliant before it runs.

## Architecture

```
values files                    ACM Policies (hub templates)
     |                                |
     v                                v
cluster-config-maps policy    cluster-install policies
     |                                |
     v                                v
raw ConfigMaps ----merge----> rendered-config ConfigMaps
                                      |
                                      v
                              prereqs -> secrets -> platform?
                                                   /       \
                                          baremetal         aws
                                              |               |
                                              v               v
                                          siteconfig      cluster-install-aws
                                              |               |
                                              v               v
                                      ClusterInstance    ClusterDeployment,
                                              |          MachinePool,
                                              v          ManagedCluster,
                                AgentClusterInstall,     Secrets (AWS creds,
                                ClusterDeployment,       SSH key, pull secret,
                                InfraEnv (+ CA),         install-config)
                                ManagedCluster,
                                BareMetalHosts,
                                NMStateConfigs,
                                mirror-registry-config
```

Cluster configuration is defined in values files and stored as ConfigMaps on the hub. Red Hat Advanced Cluster Management policies read these ConfigMaps at runtime through hub templates, merge clusterset defaults with per-cluster overrides, and generate all provisioning resources. This means adding a new cluster only requires adding a values file - no Helm re-rendering or ArgoCD sync needed.

## Prerequisites

- A hub cluster running AutoShift with Red Hat Advanced Cluster Management
- The `cluster-install: 'true'` label on the hub clusterset (enables SiteConfig component on `MultiClusterHub`)
- The `acm-enable-provisioning: 'true'` label on the hub clusterset (enables provisioning infrastructure)
- Source secrets pre-created (see [create the source Secrets and ConfigMaps](#step-2-create-the-source-secrets-and-configmaps))

## Configuration structure

Cluster provisioning config lives under the `config` key in cluster or clusterset values files. The config is split into four sections:

```yaml
clusters:
  my-cluster:
    config:
      networking:        # Reusable by other policies (e.g., nmstate)
        ...
      hosts:             # Reusable by other policies (e.g., nmstate)
        ...
      disconnected:      # Shared with disconnected-mirror policy
        ...
      clusterInstall:    # Install-specific settings
        ...
```

### networking

Network configuration shared across policies (cluster-install, nmstate). Defines software-defined networking (SDN) networks, interface topology, routes, and DNS.

```yaml
networking:
  clusterNetwork:
    cidr: 10.128.0.0/14
    hostPrefix: 23
  machineNetwork:
    cidr: '10.0.0.0/25'
  serviceNetwork:
    - 172.30.0.0/16
  # NMState interface topology — used by both siteconfig (NMStateConfig) and nmstate (NNCP)
  interfaces:
    eno1:
      type: ethernet
      name: eno1
      state: up
      ipv4: disabled
      ipv6: disabled
    eno2:
      type: ethernet
      name: eno2
      state: up
      ipv4: disabled
      ipv6: disabled
    mgmt:
      type: bond
      name: bond0
      mode: active-backup
      ports: [eno1, eno2]
      ipv4: disabled
      ipv6: disabled
    mgmt-vlan:
      type: vlan
      name: bond0.100
      id: 100
      base: bond0
      ipv4: static               # per-host IPs in hosts section
      ipv6: disabled
  routes:
    default:
      destination: 0.0.0.0/0
      gateway: '10.0.0.1'
      interface: bond0.100
  dns:
    servers: [10.0.0.53]
```

See `policies/stable/nmstate/README.md` for the full interface config reference.

#### br-ex on an OVS bond

On bare metal, `networking.brEx` runs the cluster network on a custom `br-ex` bridge over an
Open vSwitch bond, the `balance-slb` layout in
[Network bonding considerations](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/html/advanced_networking/network-bonding-considerations):
`br-ex` patched to an auxiliary `br-phy` bridge that owns the bond. OpenShift supports two OVS bond
modes, `balance-slb` and `active-backup`; for LACP, use a kernel bond under `networking.interfaces`. `balance-slb` balances virtual machine
traffic across the bond ports with no negotiation with the switch. The full example is
`autoshift/values/clusters/_example-cluster-install-baremetal-ovs-bond.yaml`.

```yaml
networking:
  brEx:
    mode: 'balance-slb'          # required: 'balance-slb' or 'active-backup'
    ports:                       # required: at least two bond ports
      - 'enp1s0'
      - 'enp7s0'
    mtu: 1500                    # optional: br-ex and the install network; unset keeps the interface MTU
    portMtu: 9000                # optional: the bond ports, which also carry hostVlans and VMs; default mtu
    ipv4: 'static'               # required: 'static' or 'dhcp'
    gateway: '192.168.12.1'      # required for static: the default route on br-ex
    bondOtherConfig:             # optional: OVS other_config on the bond
      bond-rebalance-interval: '0'
    vlan: 100                    # optional: machine network VLAN, tagged on the bond
  dns:
    servers:
      - '192.168.12.53'
hosts:
  ctrl-0:
    interfaces:                  # required: every bond port, by MAC and name
      - macAddress: 'aa:bb:cc:dd:ef:01'
        name: 'enp1s0'
      - macAddress: 'aa:bb:cc:dd:ef:02'
        name: 'enp7s0'
    networking:
      brEx:
        # ports: [...]           # optional per-host override
        ipv4:
          addresses:
            - ip: '192.168.12.120'
              prefixLength: 24
```

The port names are the kernel names on the installed node. The `br-ex` file uses them as written.
Each host lists every one of its bond ports under `hosts.<name>.interfaces` with that same name and
the port's MAC address. The discovery image matches its network configuration to the real interfaces
through that list. A port that is missing from it, or listed under another name, is never
configured, and the host does not come up on the machine network.

AutoShift generates two things from it:

- **Install network.** `br-ex` does not exist until the installed node first boots, so each host's
  `NMStateConfig` brings up the bond ports directly. The first port carries the host address and the
  default route, and the others come up with no address.
- **`br-ex` itself.** One `MachineConfig` per role, `10-br-ex-master` and `10-br-ex-worker`, holds a
  file per host at `/etc/nmstate/openshift/<short hostname>.yml`. On first boot each node applies its
  own file and builds `br-ex`, `br-phy`, the patch ports and the bond. The machine configs travel in
  the `autoshift-extra-manifests` ConfigMap, under keys starting with `autoshift-br-ex-`.

`networking.dns` goes into both. Nothing else in `networking` reaches the `br-ex` file, so:

- do not list a bond port under `networking.interfaces`
- do not route through `br-ex` in `networking.routes`; `gateway` is the default route
- do not name `br-ex`, `br-phy`, a bond port or a `hostVlans` interface in `networking.interfaces` or
  `networking.ovsBridges`.
  The nmstate policy builds every entry there after installation, and one that takes those ports or
  bridges from the bond cuts the node off the network.

These rules apply to the merged configuration: an entry inherited from the clusterset or the global
`config` counts as much as one in the cluster's own file. The Helm chart cannot see that merge, so
it checks only the shape of each value a file sets. Before installing, confirm that the merged
configuration has at least two ports, names every bond port in `hosts.<name>.interfaces`, routes
nothing through `br-ex`, and, for `static`, sets a `gateway` and an address on every host. The
nmstate policy fails rather than build an interface or bridge that breaks the third rule.

The machine configs apply at installation only. To change `br-ex` afterwards, hand each host to the
nmstate policy with `managed: true`, as [change br-ex after installation](#change-br-ex-after-installation)
describes. A host added after installation needs its own file added to the `MachineConfig` on the
cluster. Each file is named for the node's short hostname: the first label of
`hosts.<name>.hostname` when it is set, otherwise the host key.

##### Tagged machine network

`vlan` puts the machine network on a tagged VLAN over the bond, for switch ports where that VLAN
cannot be native. `br-phy`'s end of the patch port becomes an access port on that VLAN, so all
traffic that leaves `br-ex` is tagged: the node's own and OVN-Kubernetes gateway traffic for pods,
ingress and node ports. `br-phy` stays a trunk. At install, the host address and default route sit
on `<first port>.<vlan>`, which must fit the 15-character Linux interface name limit. That interface
carries over into the installed system, so the `br-ex` file sets it to `absent`, and `br-ex` takes
the address.

Red Hat's balance-slb documentation shows only an untagged `br-ex`; the tagged layout follows a
community-tested configuration. Confirm support with Red Hat before relying on it in production.

##### Host interfaces on other VLANs

`hostVlans` gives each host an address on further VLANs over the same bond, such as storage
networks for Trident, whose node plugin mounts NFS or logs in to iSCSI from the host. Add one entry
per VLAN, keyed by the interface name, and give every host an address on each:

```yaml
networking:
  brEx:
    hostVlans:
      storage-a:                 # interface name, 15 characters or fewer
        id: 200
        mtu: 9000                # optional: no larger than brEx.portMtu
      storage-b:
        id: 201
        routes:                  # optional: subnets reached through this VLAN
          - destination: '10.31.0.0/24'
            gateway: '10.21.0.1'
hosts:
  ctrl-0:
    networking:
      brEx:
        hostVlans:
          storage-a:
            ipv4:
              addresses:
                - ip: '10.20.0.120'
                  prefixLength: 24
          storage-b:
            ipv4:
              addresses:
                - ip: '10.21.0.120'
                  prefixLength: 24
```

Each entry becomes an OVS internal interface with its own MAC, plugged into `br-phy` as an access
port on its VLAN, so balance-slb can carry it on a different link from `br-ex`. No entry carries the
default route. The Helm chart rejects an `id` outside 1-4094, an `id` used twice in one file, and a
name OpenShift reserves or that `br-ex` already uses. On the merged configuration, keep each `id`
different from `vlan`, each `mtu` no larger than `brEx.portMtu` (or `brEx.mtu` when `portMtu` is
unset), and give every host an address on every entry.

As with the rest of `brEx`, `hostVlans` takes effect at installation, and afterwards only on hosts
with `managed: true`. To add a storage network to an installed cluster, see
[change br-ex after installation](#change-br-ex-after-installation).

##### Change br-ex after installation

The machine configs build `br-ex` once, at first boot. Red Hat documents changing a customized
`br-ex` after installation with one `NodeNetworkConfigurationPolicy` per node that holds the complete
configuration and the OVN-Kubernetes masquerade address. The primary IP address cannot change.

Set `managed: true` on a host to have the nmstate policy create that policy, `nmstate-br-ex-<host>`,
from the same `brEx` values the installation used. From then on, a change to `brEx` reaches every
managed host, such as a storage network added to `hostVlans` after installation:

```yaml
networking:
  brEx:
    mtu: 1500                # required once any host is managed
    hostVlans:
      storage-a:             # added after installation
        id: 200
        mtu: 9000
hosts:
  ctrl-0:
    networking:
      brEx:
        managed: true
        hostVlans:
          storage-a:
            ipv4:
              addresses:
                - ip: '10.20.0.120'
                  prefixLength: 24
```

Hand the hosts over one at a time: drain the node, commit `managed: true`, wait for
`nmstate-br-ex-<host>` to report `Available`, and uncordon it. The first policy holds the layout the
host already runs, plus the masquerade address. After every host is managed, a change to `brEx`
applies to all of them together. Each node applies its own policy, and the Kubernetes NMState
Operator rolls a node back when the change cuts it off from the cluster. Every host needs an address
for a new `hostVlans` entry before the change is committed. The cluster-install policy adds no
`br-ex` machine configs while any host is managed, because the installed cluster rejects a change to
its installation manifests.

##### Virtual machine networks

Map virtual machine localnets with `networking.ovnMappings` from the nmstate policy after
installation. The bond already sits under `br-phy`, so set no `networking.ovsBridges` and no bond for
it:

- With `vlan` set, map to `br-phy`, the trunk, so a localnet's VLAN tag goes straight onto the
  bond. A localnet on `br-ex` would be inside the machine network VLAN.
- Without `vlan`, map to `br-ex`.

##### Migrate a running cluster onto br-ex

A cluster installed with a kernel bond, such as `bond0` and `bond0.100` in
`_example-cluster-install-baremetal.yaml`, can move to the `brEx` layout one host at a time without a
reinstall. The nmstate policy applies each host's complete `br-ex` layout as a
`NodeNetworkConfigurationPolicy`, the method Red Hat documents for changing a customized `br-ex`
after installation.

!!! warning
    Red Hat documents changing a `br-ex` that a custom configuration built at installation. It does
    not document converting the `br-ex` that OpenShift built over a kernel bond. Test the migration
    on one worker first, and confirm the approach with Red Hat support before production.

Keep the old `networking.interfaces` and `networking.routes` while migrating, add `networking.brEx`
with the target layout, and list in `replaces` the node interfaces that `br-ex` takes over, in the
order to remove them. Set each host's current address: the primary IP address cannot change after
installation.

```yaml
networking:
  brEx:
    mode: 'balance-slb'
    ports:
      - 'eno1'
      - 'eno2'
    mtu: 1500                # required while migrating
    portMtu: 9000
    ipv4: 'static'
    gateway: '10.0.0.1'
    vlan: 100
    replaces:                # removed in this order on each migrated host
      - 'br1'                # a Linux bridge for virtual machines, if there is one
      - 'bond0.100'
      - 'bond0'
  ovnMappings:
    vm:
      localnet: 'physnet-vm'
      bridge: 'br-phy'
hosts:
  master-0:
    networking:
      brEx:
        managed: true        # this host is on br-ex
        ipv4:
          addresses:
            - ip: '10.0.0.10'      # the host's current address
              prefixLength: 25
```

For each host with `managed: true`, the nmstate policy:

- creates `nmstate-br-ex-<host>`, holding the same layout as the installation file, the interfaces
  in `replaces` set absent, the OVN-Kubernetes masquerade address `169.254.0.2/17` on `br-ex`, an MTU
  on every interface, and the localnet mappings to `br-phy`
- labels the node `network.autoshift.io/br-ex: managed`
- stops managing the replaced interfaces in that host's `nmstate-host-<host>`

With `replaces` set, the policy also deletes the cluster-wide policies for the replaced interfaces
and for the bond ports, and leaves routes through a replaced interface out of
`nmstate-network-config`. Deleting a `NodeNetworkConfigurationPolicy` leaves a node's network as it
is, so hosts that have not migrated keep their old interfaces and routes. A mapping to `br-phy`
reaches only migrated hosts until every host has `managed: true`, because `br-phy` does not exist on
the others. The cluster-install policy adds no `br-ex` machine configs to a migrating cluster: the
installed cluster rejects a change to its installation manifests.

The policy manages only what the values describe. Another `NodeNetworkConfigurationPolicy` can name
a replaced interface, such as one that creates a Linux bridge on `bond0`. Make it stop selecting
migrated hosts first, or it rebuilds the interface on the bond ports.

Migrate one host at a time:

1. Drain the node with `oc adm drain`.
2. Commit `managed: true` for the host.
3. Wait for `nmstate-br-ex-<host>` to report `Available` on the node, with
   `oc get nncp nmstate-br-ex-<host>`.
4. On the first host only, reboot the node and confirm that `br-ex` comes back on the OVS bond.
5. Uncordon the node.

Moving from an active-backup bond to `balance-slb` needs no switch change for link aggregation,
because neither negotiates with the switch. Both switch ports start forwarding traffic, though:
`balance-slb` spreads virtual machine source MAC addresses across the ports and moves them when it
rebalances. Both ports must carry the same VLANs and allow MAC addresses to move between them.

Virtual machines on a Linux bridge over `bond0` move to OVN localnet networks on `br-phy`, such as
the `ClusterUserDefinedNetwork` objects the openshift-virtualization policy creates from
`networking.cudn`:

- Create a localnet network for each VLAN the Linux bridge carries, with its `physicalNetworkName`
  mapped to `br-phy` in `networking.ovnMappings`.
- Keep virtual machines on the Linux bridge off migrated nodes, with node affinity on
  `network.autoshift.io/br-ex`. On a migrated node the bridge CNI plugin creates the bridge with no
  uplink, and the virtual machine loses its network without an error.
- Move each virtual machine with
  [network interface hot plug](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/html/virtualization/virt-hot-unplugging-bridge-network-interface_virt-hot-plugging-network-interfaces):
  in one edit, set the Linux bridge interface `state: absent`, add the localnet interface with the
  same MAC address, and require a migrated node. Applying the edit live migrates the virtual machine
  onto a migrated node without a restart. The guest sees a new network interface, so check that its
  network configuration follows the MAC address.

When every host has `managed: true` and no virtual machine uses the Linux bridge, remove `replaces`,
the old interfaces and the old routes from the values. Keep `managed: true`: the host policies now
manage `br-ex`, and a later change to `brEx` reaches the hosts through them.

### hosts

Per-host hardware and networking configuration. Each key names the host. The node hostname is,
in order:

1. `hostname` on the host, used as given
2. `{key}` when `clusterInstall.hostnameFormat` is `short`
3. `{key}.{clusterName}.{baseDomain}`, the default (`hostnameFormat: fqdn`)

The nmstate policy selects each per-host `NodeNetworkConfigurationPolicy` by the same name.

Set `hostnameFormat` and any `hostname` before the cluster installs. OpenShift does not support
changing a node hostname after installation; the node has to be re-created, as the
[Red Hat Knowledgebase solution on node hostnames](https://access.redhat.com/solutions/6966864) describes.
Changing either value on an installed cluster renames nothing: it changes only the nmstate
selectors, so the per-host policies stop matching their nodes.

```yaml
hosts:
  master-0:
    role: master                           # 'master' (default) or 'worker'
    bmcIP: '192.168.1.10'
    bmcPrefix: 'redfish-virtualmedia'      # BMC protocol prefix
    bmcEndpoint: '/redfish/v1/Systems/1'   # optional, overrides cluster-level
    # hostname: 'master-0.example.com'     # optional node hostname, overrides hostnameFormat
    bootMACAddress: '00:00:00:00:00:01'
    primaryMac: '00:00:00:00:00:02'        # MAC for bond, defaults to first interface
    rootDeviceHints:                        # optional, disk selection for OS install
      deviceName: '/dev/sda'
    interfaces:                             # hardware interfaces for NMStateConfig
      - macAddress: '00:00:00:00:00:01'
        name: 'eno1'
      - macAddress: '00:00:00:00:00:02'
        name: 'eno2'
    networking:                             # per-host network overrides
      interfaces:
        mgmt-vlan:                          # references topology interface ID
          ipv4:
            addresses:
              - ip: 10.0.0.10
                prefixLength: 25
```

**role**: Required for the SiteConfig `ClusterInstance`. Defaults to `master`. Set to `worker` for dedicated worker nodes. The number of hosts with `role: master` must match `controlPlaneAgents`.

**`rootDeviceHints`**: Optional hints for the Metal3 `BareMetalHost` to select the installation disk. Supported hints: `deviceName`, `serialNumber`, `model`, `vendor`, `wwn`, `hctl`, `rotational`, `minSizeGigabytes`.


### disconnected

Disconnected mirror registry configuration. This single block drives both install-time config, including `ImageContentSourcePolicy` (ICSP), (`mirrorRegistryRef` on `AgentClusterInstall`, CA in `InfraEnv`, `ClusterImageSet` `releaseImage`) and postinstall config (`ImageDigestMirrorSet` (IDMS)/ICSP, `CatalogSources` through the disconnected-mirror policy).

```yaml
disconnected:
  mirrorRegistry:
    host: 'mirror.example.com:5000'        # registry host:port
    path: 'ocp'                             # optional, image path prefix
    releaseImage: 'openshift/ocp-release'   # optional, defaults to openshift-release-dev/ocp-release
                                            # path depends on how oc-mirror stored the content
    caRef:                                  # reference a hub ConfigMap for CA bundle
      name: 'cluster-ca-bundle'
      key: 'ca-bundle.crt'
      namespace: 'cluster-install-secrets'
    # ca: |                                 # OR inline CA bundle
    #   -----BEGIN CERTIFICATE-----
    #   ...
    mirrors:                                # IDMS — digest-based (Red Hat signed content)
      - source: quay.io/openshift-release-dev/ocp-release
        mirror: openshift/release-images  # path in mirror registry (host/mirror)
      - source: quay.io/openshift-release-dev/ocp-v4.0-art-dev
        mirror: openshift/release
      - source: registry.redhat.io          # no mirror = host/path
      - source: quay.io
      - source: registry.access.redhat.com
    tagMirrors:                             # ITMS — tag-based (certified/unsigned ISV operators)
      - source: registry.connect.redhat.com # certified operator images (not signed, tag-referenced)
      - source: registry.gitlab.com         # GitLab operator images
      - source: docker.io                   # community operators
  useIDMS: true                             # IDMS/ITMS (OCP 4.13+) or ICSP (4.12-)
  disableDefaultCatalogs: true              # disable default OperatorHub catalogs
  catalogs:                                 # CatalogSource name = {source}-{mirror-catalog-suffix label}
    - source: redhat-operators
      imagePath: redhat/redhat-operator-index
      tag: v4.22
      publisher: Red Hat
    - source: certified-operators
      imagePath: redhat/certified-operator-index
      tag: v4.22
      publisher: Red Hat
```

When `disconnected.mirrorRegistry` is configured:

- **`ClusterImageSet`** `releaseImage` points to the mirror registry instead of `quay.io` (the Assisted Installer does NOT use IDMS for pulling the release image)
- **mirror-registry-config ConfigMap** is created with `registries.conf` (TOML) and `ca-bundle.crt` in the cluster namespace
- **`AgentClusterInstall`** gets `mirrorRegistryRef` pointing to this ConfigMap
- **`ClusterInstance`** gets `extraManifestsRefs` with an IDMS ConfigMap injected as an extra manifest
- **`InfraEnv`** gets `mirrorRegistryRef`, `additionalTrustBundle`, `imageType: full-iso`, and `ignitionConfigOverride` (permissive `policy.json` for unsigned mirrored images)
- **disconnected-mirror policy** reads the same config for:
  - `ImageDigestMirrorSet` and `ImageContentSourcePolicy` (ICSP) — redirects image pulls from source registries to mirror
  - `CatalogSources` — mirrored operator catalogs
  - OperatorHub disable — disables default catalog sources
  - **Registry CA trust**: creates a ConfigMap in `openshift-config` with the CA and patches `image.config.openshift.io/cluster` so the managed cluster trusts the mirror registry postinstall
- **Red Hat Advanced Cluster Management provisioning policy** reads the hub's disconnected config for:
  - `mirrorRegistryRef` on `AgentServiceConfig` — so the Assisted Installer trusts the mirror
  - `osImages` — read from `config.acm.provisioning.osImages`, or from this block when that is absent

**`osImages`** — For disconnected environments, the Assisted Installer cannot download Red Hat Enterprise Linux CoreOS (RHCOS) images from `mirror.openshift.com`. Download them, host them where the hub can reach them, and list them under
`config.acm.provisioning.osImages` on the hub clusterset:

```yaml
config:
  acm:
    provisioning:
      osImages:
        - openshiftVersion: '4.22'              # Major.Minor
          version: '4.22.0'                     # RHCOS version string
          cpuArchitecture: x86_64
          url: 'https://mirror.example.com/rhcos/rhcos-live.x86_64.iso'
```

```bash
# Download the RHCOS live ISO for your OCP version
curl -O https://mirror.openshift.com/pub/openshift-v4/x86_64/dependencies/rhcos/4.22/latest/rhcos-live.x86_64.iso

# Host on a local HTTP server or Artifactory accessible from the hub
cp rhcos-live.x86_64.iso /var/www/html/rhcos/
```

> **Note:** With `full-iso` (automatically set for disconnected), the rootfs is embedded in the ISO. You do not need to mirror the rootfs separately.

The RHCOS version string (for the `version` field) can be found in the ISO filename or through `openshift-install coreos print-stream-json`.

The earlier `disconnected.osImages` location is deprecated. It is still read when the canonical
list is absent, and both are schema checked at template time.

**Labels still required** for operator catalog source switching (`OperatorPolicy` can only read labels):

```yaml
labels:
  disconnected-mirror: 'true'        # placement + operator source ternary
  mirror-catalog-suffix: 'mirror'    # CatalogSource naming: {source}-{suffix}
```

### clusterInstall

Install-specific configuration. The `createCluster: 'true'` flag triggers provisioning.

```yaml
clusterInstall:
  createCluster: 'true'              # Required - triggers provisioning
  platform: baremetal                 # 'baremetal' (default), 'aws', or 'vmware'
  baseDomain: example.com
  hostnameFormat: fqdn               # bare metal: 'fqdn' (default) or 'short', see hosts
  openshiftVersion: '4.22.8'
  cpuArch: x86_64                    # default: x86_64
  openshiftChannel: stable           # ClusterImageSet channel label (default: stable)
  clusterImageSet: ''                # optional, overrides openshiftVersion+cpuArch
  controlPlaneAgents: 3              # 1 = SNO
  workerAgents: 0                    # default: (len hosts) - controlPlaneAgents
  apiVip: '10.0.0.1'                # required for multi-node
  ingressVip: '10.0.0.2'            # required for multi-node
  mastersSchedulable: false          # default: false, bare metal multi-node only
  cpuPartitioning: 'None'            # 'None' (default) or 'AllNodes' — install-time only, see docs/workload-partitioning.md
  imageType: 'full-iso'              # bare metal only: 'full-iso' or 'minimal-iso'; default: full-iso with mirrors, else the InfraEnv default
  pullSecretRef: 'default-pull-secret'
  bmcCredentialRef: 'default-bmc-cred'
  bmcEndpoint: '/redfish/v1/Systems/1'
  secretSourceNamespace: 'cluster-install-secrets'
  # SSH Public Key — provide inline OR reference a ConfigMap (not both)
  sshPublicKey: 'ssh-rsa ...'              # option 1: inline value
  # sshPublicKeyRef:                       # option 2: reference a hub ConfigMap
  #   name: 'cluster-ssh-keys'
  #   key: 'ssh-public-key'
  #   namespace: 'cluster-install-secrets' # optional, defaults to policy namespace
  ntpSources:                        # optional NTP servers
    - 10.0.0.1
  klusterletAddons:                  # optional override (defaults below)
    - applicationManager
    - certPolicyController
    - policyController
```

### Extra install manifests

`clusterInstall.extraManifests` adds your own manifests to the installation, applied before the
first boot. Use it for a `MachineConfig` that must be in place from the start, such as NTP servers,
kernel arguments or a systemd unit. The nodes then do not reboot to apply it after the installation.
It works on every platform.

The value is a map from a file name to a complete Kubernetes object. Each entry becomes
`<key>.yaml` in an install ConfigMap. This example is the chrony configuration from
[Customizing nodes](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/html/installation_configuration/installing-customizing)
in the OpenShift documentation, which sets the NTP servers for compute nodes:

```yaml
clusterInstall:
  extraManifests:
    99-worker-chrony:
      apiVersion: 'machineconfiguration.openshift.io/v1'
      kind: 'MachineConfig'
      metadata:
        name: '99-worker-chrony'
        labels:
          machineconfiguration.openshift.io/role: 'worker'
      spec:
        config:
          ignition:
            version: '3.2.0'
          storage:
            files:
              - path: '/etc/chrony.conf'
                mode: 420
                overwrite: true
                contents:
                  source: 'data:text/plain;charset=utf-8;base64,cG9vbCAwLnJoZWwucG9vbC5udHAub3JnIGlidXJzdApkcmlmdGZpbGUgL3Zhci9saWIvY2hyb255L2RyaWZ0Cm1ha2VzdGVwIDEuMCAzCnJ0Y3N5bmMKbG9nZGlyIC92YXIvbG9nL2Nocm9ueQo='
```

Add a second entry with the `master` role for the control plane nodes.

Each value is a finished `MachineConfig`, not a Butane config. Ignition takes file content as a data
URL, so encode it first: `base64 -w0 chrony.conf` on Linux, `base64 -i chrony.conf` on macOS. Or
write a Butane config and paste in the `MachineConfig` that `butane` produces, which does the
encoding for you.

On bare metal, `clusterInstall.ntpSources` sets the NTP servers of the discovery image. A chrony
`MachineConfig` replaces the whole `/etc/chrony.conf`, so do not combine the two without checking the
result on an installed node. AWS nodes use the Amazon Time Sync Service by default.

A map rather than a list lets a clusterset define shared manifests and a cluster add or override
one by name.

| Platform | ConfigMap | How the installation program receives it |
|---|---|---|
| Bare metal | `autoshift-extra-manifests` | `ClusterInstance.extraManifestsRefs`, next to the IDMS and partition ConfigMaps |
| AWS, vSphere | `autoshift-install-manifests`, shared with the `diskPartitions` `MachineConfig` objects | `ClusterDeployment.spec.provisioning.manifestsConfigMapRef`, which takes a single ConfigMap |

The policy enforces the ConfigMap with `mustonlyhave`, so removing an entry from values also removes it from
the ConfigMap.

On AWS and vSphere, `manifestsConfigMapRef` cannot change after the `ClusterDeployment` exists. A
cluster provisioned before this setting existed keeps its original ConfigMap name, which is
`autoshift-partitions-config` when it used `diskPartitions`.

These are install-time manifests only. Changing `extraManifests` after the installation has no effect on
the nodes; manage changes after installation with a policy.

The Helm chart rejects an entry when:

- the key has characters other than letters, digits, `-`, `_` and `.`
- the key starts with `autoshift-`, a prefix reserved for the manifests AutoShift generates
- the value has no `apiVersion`, `kind` or `metadata.name`

## Step-by-step guide

### Step 1: enable cluster install on the hub

Add the required labels to your hub clusterset values file:

```yaml
# autoshift/values/clustersets/hub.yaml
hubClusterSets:
  hub:
    labels:
      cluster-install: 'true'
      acm-enable-provisioning: 'true'
```

The `cluster-install` label:
- Enables the SiteConfig component on the `MultiClusterHub`
- Gates the cluster-install policy placement (policies only run on hubs with this label)

### Step 2: create the source Secrets and ConfigMaps

The cluster-install policies look up Secrets and ConfigMaps from a source namespace on the hub cluster. These must exist before provisioning.

#### Create the source namespace

```bash
oc create namespace cluster-install-secrets
```

#### Required: BMC credentials

One secret per unique BMC credential set. The `bmcCredentialRef` in cluster config references these by name. The secrets policy copies them into each cluster's namespace.

```bash
# Default BMC credential (referenced by clusterInstall.bmcCredentialRef)
oc create secret generic default-bmc-cred \
  -n cluster-install-secrets \
  --from-literal=username=<bmc-username> \
  --from-literal=password=<bmc-password>

# Per-host overrides (optional — referenced by hosts.<name>.bmcCredentialRef.name)
oc create secret generic custom-bmc-cred \
  -n cluster-install-secrets \
  --from-literal=username=<other-username> \
  --from-literal=password=<other-password>
```

#### Required: pull secret

The pull secret for pulling OpenShift images. For disconnected environments, this must include auth for the mirror registry.

```bash
# From a file (recommended — download from console.redhat.com)
oc create secret generic default-pull-secret \
  -n cluster-install-secrets \
  --from-file=.dockerconfigjson=<path-to-pull-secret.json> \
  --type=kubernetes.io/dockerconfigjson

# Or inline (connected environments)
oc create secret docker-registry default-pull-secret \
  -n cluster-install-secrets \
  --docker-server=quay.io \
  --docker-username=<username> \
  --docker-password=<password>
```

#### Optional: SSH public key ConfigMap

Instead of embedding the SSH key inline in values, reference a ConfigMap. Useful when shared across clusters.

```bash
oc create configmap cluster-ssh-keys \
  -n cluster-install-secrets \
  --from-file=ssh-public-key=$HOME/.ssh/id_rsa.pub
```

Then reference in cluster config:

```yaml
clusterInstall:
  sshPublicKeyRef:
    name: 'cluster-ssh-keys'
    key: 'ssh-public-key'
    namespace: 'cluster-install-secrets'
```

#### Optional: CA trust bundle ConfigMap (disconnected)

For disconnected environments, the mirror registry CA bundle. Instead of embedding inline in `disconnected.mirrorRegistry.ca`, reference a ConfigMap.

```bash
oc create configmap cluster-ca-bundle \
  -n cluster-install-secrets \
  --from-file=ca-bundle.crt=/path/to/ca-bundle.crt
```

Then reference in cluster config:

```yaml
disconnected:
  mirrorRegistry:
    caRef:
      name: 'cluster-ca-bundle'
      key: 'ca-bundle.crt'
      namespace: 'cluster-install-secrets'
```

#### Quick setup: all resources at once

```bash
# Create namespace
oc create namespace cluster-install-secrets

# BMC credentials
oc create secret generic default-bmc-cred \
  -n cluster-install-secrets \
  --from-literal=username=admin \
  --from-literal=password=<bmc-password>

# Pull secret (from Red Hat console download)
oc create secret generic default-pull-secret \
  -n cluster-install-secrets \
  --from-file=.dockerconfigjson=$HOME/pull-secret.json \
  --type=kubernetes.io/dockerconfigjson

# SSH key
oc create configmap cluster-ssh-keys \
  -n cluster-install-secrets \
  --from-file=ssh-public-key=$HOME/.ssh/id_rsa.pub

# CA bundle (disconnected only)
oc create configmap cluster-ca-bundle \
  -n cluster-install-secrets \
  --from-file=ca-bundle.crt=/path/to/ca-bundle.crt
```

#### Verify everything exists

```bash
oc get secret,configmap -n cluster-install-secrets
```

> **Note:** Per-host BMC credentials can override the default by setting `bmcCredentialRef` on individual hosts. The secrets policy will copy from the specified source.

### Step 3: define the cluster

Copy the appropriate example file and rename it after your cluster:

- **Baremetal**: `cp autoshift/values/clusters/_example-cluster-install-baremetal.yaml autoshift/values/clusters/my-cluster.yaml`
- **AWS**: `cp autoshift/values/clusters/_example-cluster-install-aws.yaml autoshift/values/clusters/my-aws-cluster.yaml`
- **vSphere**: `cp autoshift/values/clusters/_example-cluster-install-vmware.yaml autoshift/values/clusters/my-vsphere-cluster.yaml`

The example files are fully commented with all available options. Edit the copy to match your environment — at minimum you need:

```yaml
# autoshift/values/clusters/my-cluster.yaml
clusters:
  my-cluster:
    config:
      clusterSet: managed
      networking:
        # ... SDN networks, interfaces, routes, DNS (see example file)
      hosts:
        # ... per-host BMC, MAC, interfaces (see example file)
      clusterInstall:
        createCluster: 'true'
        platform: baremetal              # or 'aws' / 'vmware'
        baseDomain: example.com
        openshiftVersion: '4.22.8'
        controlPlaneAgents: 3            # 1 = SNO
        apiVip: '10.0.0.2'              # required for multi-node
        ingressVip: '10.0.0.3'          # required for multi-node
        sshPublicKey: 'ssh-rsa ...'     # or sshPublicKeyRef
        pullSecretRef: 'default-pull-secret'
        bmcCredentialRef: 'default-bmc-cred'
        secretSourceNamespace: 'cluster-install-secrets'
```

See the [Configuration Structure](#configuration-structure) preceding sections for field details.

#### vSphere specifics

vSphere uses the Hive installer-provisioned infrastructure flow, the same as AWS. All vCenter connection details live under a `vsphere:` config block, and credentials are supplied through a single source secret. The policy renders the vCenter username/password from that secret into the install-config Secret (required by `openshift-install`; Hive does not inject vSphere credentials at provision time) and also copies the secret into the cluster namespace as `credentialsSecretRef`, which Hive uses for deprovision and Day 2 operations.

Create the single source secret (matches the Red Hat Advanced Cluster Management console pattern):

```bash
oc create namespace cluster-install-secrets
oc create secret generic vsphere-creds \
  -n cluster-install-secrets \
  --from-literal=username='administrator@vsphere.local' \
  --from-literal=password='<vcenter-password>' \
  --from-file=cacert=/path/to/vcenter-ca.pem \
  --from-file=ssh-publickey=$HOME/.ssh/ocp-cluster.pub \
  --from-file=pullSecret=$HOME/pull-secret.json
```

Minimum cluster config:

```yaml
# autoshift/values/clusters/my-vsphere-cluster.yaml
clusters:
  my-vsphere-cluster:
    config:
      clusterSet: managed
      networking:
        clusterNetwork: { cidr: 10.128.0.0/14, hostPrefix: 23 }
        machineNetwork: { cidr: 10.0.0.0/24 }
        serviceNetwork: [172.30.0.0/16]
      clusterInstall:
        createCluster: 'true'
        platform: vmware
        baseDomain: example.com
        openshiftVersion: '4.22.8'
        pullSecretRef: { name: vsphere-creds, key: pullSecret, namespace: cluster-install-secrets }
        secretSourceNamespace: cluster-install-secrets
      vsphere:
        credentialRef: vsphere-creds
        certificatesRef: { name: vsphere-creds, key: cacert }
        sshKeyRef: { name: vsphere-creds, key: ssh-publickey }
        apiVIPs: [10.0.0.100]
        ingressVIPs: [10.0.0.101]
        vcenter:
          server: vcenter.example.com
          datacenters: [Datacenter]
        failureDomains:
          - name: generated-failure-domain
            region: generated-region
            zone: generated-zone
            topology:
              computeCluster: /Datacenter/host/Cluster
              datacenter: Datacenter
              datastore: /Datacenter/datastore/datastore1
              networks: [VM_Network]
              resourcePool: /Datacenter/host/Cluster/Resources
        controlPlane: { replicas: 3, cpus: 4, coresPerSocket: 2, memoryMB: 16384, osDisk: { diskSizeGB: 120 } }
        workers:      { replicas: 3, cpus: 8, coresPerSocket: 2, memoryMB: 24576, osDisk: { diskSizeGB: 120 } }
```

**Networking — DHCP (default) or static IP:**

By default, nodes get their addresses through **DHCP**: omit the `vsphere.hosts` block entirely and **no bootstrap host is needed**. This is the recommended path (the minimum config shown earlier is DHCP).

To assign **static IPs** instead, add a `vsphere.hosts` list; each entry has a `role` (`bootstrap`, `control-plane`, or `compute`) and a `networkDevice` (`gateway`, `ipAddrs`, `nameservers`). Rules:

- **A `bootstrap` host is required.** The bootstrap VM is temporary (destroyed once install finishes, its IP released), but with no DHCP it still needs a static IP *during* installation.
- The list must contain **exactly** `1` bootstrap + `controlPlane.replicas` control-plane + `workers.replicas` compute entries (e.g. `1 + 3 + 3 = 7`).
- Every `ipAddrs` value must fall within `networking.machineNetwork`.
- Omitting the bootstrap host or mismatching the counts makes `openshift-install` fail validation.

See `_example-cluster-install-vmware.yaml` for a complete (commented) static-IP example.

**`vsphere` field reference:**

| Field | Required | Notes |
|---|---|---|
| `credentialRef` | yes | Source secret with `username` + `password` (vCenter) |
| `certificatesRef` | yes | `{name, key[, namespace]}` — vCenter CA bundle → `certificatesSecretRef` |
| `sshKeyRef` **or** `sshPublicKey` | yes (one) | SSH public key rendered into the install-config |
| `apiVIPs` / `ingressVIPs` | yes | API and Ingress virtual IPs (within `machineNetwork`) |
| `vcenter` | yes | `server`, `port` (default 443), `datacenters` |
| `failureDomains[]` | yes | `name`, `region`, `zone`, `server`, and `topology` (`computeCluster`, `datacenter`, `datastore`, `networks`, `resourcePool`, optional `folder`) |
| `controlPlane` / `workers` | no | `replicas`, `cpus`, `coresPerSocket`, `memoryMB`, `osDisk.diskSizeGB` |
| `hosts[]` | no | Static IPs (described earlier); **omit for DHCP** |
| `fips` / `networkType` | no | default `false` / `OVNKubernetes` |

### Step 4: add the values file to ArgoCD

Add your cluster values file to the AutoShift ArgoCD Application:

```yaml
spec:
  source:
    helm:
      valueFiles:
        - values/global.yaml
        - values/clustersets/hub.yaml
        - values/clusters/my-cluster.yaml
```

After ArgoCD syncs, the cluster-config-maps policy will create raw and rendered-config ConfigMaps, and the cluster-install policies will begin provisioning.

### Step 5: monitor provisioning

Check the policy chain:

```bash
# All three should be Compliant for provisioning to proceed
oc get policies -A | grep cluster-install
```

Check the created resources:

```bash
# Namespace and prereqs
oc get ns my-cluster
oc get clusterimageset | grep my-cluster

# Secrets (BMC creds + pull secret)
oc get secrets -n my-cluster

# SiteConfig resources
oc get configmaps -n my-cluster
oc get clusterinstance -n my-cluster

# Provisioning sub-resources
oc get agentclusterinstall -n my-cluster
oc get clusterdeployment -n my-cluster
oc get infraenv -n my-cluster
oc get baremetalhost -n my-cluster
oc get nmstateconfig -n my-cluster
oc get managedcluster my-cluster
```

Monitor the installation progress:

```bash
oc get agentclusterinstall -n my-cluster -w
```

## Clusterset defaults

Common settings can be defined at the clusterset level and inherited by all clusters. Per-cluster values override clusterset defaults.

```yaml
# autoshift/values/clustersets/hub.yaml
hubClusterSets:
  hub:
    config:
      clusterInstall:
        secretSourceNamespace: 'cluster-install-secrets'
        bmcCredentialRef: 'default-bmc-cred'
        bmcEndpoint: '/redfish/v1/Systems/1'
        pullSecretRef: 'default-pull-secret'
```

Per-cluster values only need to specify what differs:

```yaml
clusters:
  my-cluster:
    config:
      clusterInstall:
        createCluster: 'true'
        baseDomain: example.com
        openshiftVersion: '4.22.8'
        # inherits secretSourceNamespace, bmcCredentialRef, etc. from clusterset
```

## SSH key and CA bundle from ConfigMaps

Instead of embedding SSH public keys and CA trust bundles inline in values files, you can reference a ConfigMap on the hub cluster. This is useful when the same key or bundle is shared across clusters or managed by a different team.

Create the ConfigMaps:

```bash
oc create configmap cluster-ssh-keys \
  -n cluster-install-secrets \
  --from-file=ssh-public-key=$HOME/.ssh/id_rsa.pub

oc create configmap cluster-ca-bundle \
  -n cluster-install-secrets \
  --from-file=ca-bundle.crt=/path/to/ca-bundle.crt
```

Reference them in your cluster config:

```yaml
clusterInstall:
  sshPublicKeyRef:
    name: 'cluster-ssh-keys'
    key: 'ssh-public-key'
    namespace: 'cluster-install-secrets'   # optional, defaults to policy namespace

disconnected:
  mirrorRegistry:
    caRef:
      name: 'cluster-ca-bundle'
      key: 'ca-bundle.crt'
      namespace: 'cluster-install-secrets' # optional, defaults to policy namespace
```

The refs are resolved at runtime by Red Hat Advanced Cluster Management policies through hub template `lookup`. If the referenced ConfigMap does not exist, the policy will error. Ensure the ConfigMap is created before provisioning.

This is a good candidate for clusterset defaults — define the refs once and all clusters inherit them:

```yaml
hubClusterSets:
  hub:
    config:
      clusterInstall:
        sshPublicKeyRef:
          name: 'cluster-ssh-keys'
          key: 'ssh-public-key'
          namespace: 'cluster-install-secrets'
```

## Hub-of-hubs

The cluster-install policies support hub-of-hubs deployments. The placement uses the `autoshift.io/cluster-install: 'true'` label, so policies propagate to any hub cluster with that label - not just the self-managed hub.

Each spoke hub:
- Evaluates the policies against its own rendered-config ConfigMaps
- Uses its own source secrets namespace
- Provisions clusters independently

To enable on a spoke hub clusterset:

```yaml
# In the hub-of-hubs values
hub1:
  labels:
    cluster-install: 'true'
    acm-enable-provisioning: 'true'
```

## Single Node OpenShift (SNO)

The setting differs by platform. Baremetal installs go through SiteConfig and use
`controlPlaneAgents`. AWS and vSphere installs go through Hive and use replica counts.

### AWS and vSphere (Hive)

Set `controlPlane.replicas: 1` and `workers.replicas: 0` under the platform block:

```yaml
      aws:                       # or vmware:
        controlPlane:
          replicas: 1
          instanceType: m5.2xlarge
        workers:
          replicas: 0
```

The single node runs the control plane and all workloads, so size the control plane
to match: `m5.2xlarge` is the practical minimum on AWS.

On AWS, a single node does not mean a single availability zone. Unless you set `aws.zones`,
the installation program creates a public subnet, a NAT gateway, and an Elastic IP
in every zone in the region, whatever the replica count. That matters on sandbox AWS
accounts, where the Elastic IP quota is commonly 5 and the install fails partway through
network creation with `AddressLimitExceeded`. Pin SNO to one zone to use one Elastic IP:

```yaml
      aws:
        zones:
          - 'us-east-2a'
```

`workers.replicas: 0` produces a worker MachinePool with 0 replicas. That is expected
and harmless: no MachineSets scale up.

### Baremetal (SiteConfig)

For single-node clusters, set `controlPlaneAgents: 1` and define one host:

```yaml
clusters:
  my-sno:
    config:
      networking:
        clusterNetwork:
          cidr: 10.128.0.0/14
          hostPrefix: 23
        machineNetwork:
          cidr: '10.0.0.0/25'
        serviceNetwork:
          - 172.30.0.0/16
        interfaces:
          mgmt:
            type: ethernet
            name: eno1
            ipv4: dhcp
            ipv6: disabled
      hosts:
        master-0:
          bmcIP: '192.168.1.10'
          bmcPrefix: 'redfish-virtualmedia'
          bootMACAddress: 'aa:bb:cc:dd:ee:01'
          interfaces:
            - macAddress: 'aa:bb:cc:dd:ee:01'
              name: 'eno1'
      clusterInstall:
        createCluster: 'true'
        baseDomain: example.com
        openshiftVersion: '4.22.8'
        controlPlaneAgents: 1
        sshPublicKey: 'ssh-rsa ...'
```

SNO clusters automatically get `userManagedNetworking: true` and do not require `apiVip`/`ingressVip`.

## Dependency chain and safety

The policy dependency chain prevents partial deployments:

```
                                                 /--> siteconfig (baremetal)
prereqs (Compliant) --> secrets (Compliant) --<
                                                 \--> cluster-install-aws (aws)
```

- If source secrets do not exist, the secrets policy stays **`NonCompliant`** and siteconfig never runs
- If the rendered-config ConfigMap does not exist yet (new cluster, no `ManagedCluster` object), the cluster-config-maps policy handles this through its second loop that checks for `createCluster: 'true'`
- Setting `createCluster` to anything other than `'true'` (or removing it) stops provisioning for that cluster

## Validation

AutoShift validates cluster-install configuration at Helm render time through `_validate-cluster-install.tpl`. This catches config errors before they reach Red Hat Advanced Cluster Management. Validated fields include:

- **Required fields**: `baseDomain`, `openshiftVersion` (or `clusterImageSet`), `pullSecretRef`, `bmcCredentialRef` (baremetal), `sshPublicKey` or ref (baremetal only)
- **Multi-node**: `apiVip` and `ingressVip` required when `controlPlaneAgents > 1`
- **Host counts**: Number of hosts must match `controlPlaneAgents` + `workerAgents`
- **Role counts**: Number of hosts with `role: master` must match `controlPlaneAgents`
- **SNO**: Exactly 1 host when `controlPlaneAgents: 1`
- **Disconnected**: `host` required when `mirrors` or `catalogs` are defined, `catalogs` required when `disconnected-mirror` is `'true'`, and `ca` or `caRef` optional, needed only for a mirror whose certificate is not publicly trusted
- **Catalog entries**: `source`, `imagePath`, `tag` required for each catalog
- **operating system images**: `openshiftVersion`, `version`, `url` required for each `osImage` entry
- **`rootDeviceHints`**: Only valid hint keys accepted
- **Networking**: Interface types, modes, VLAN base references, static IP addresses validated
- **`networking.brEx`**: the shape of each value a file sets, such as `mode`, VLAN IDs, MTU ranges
  and `hostVlans` names. A cluster inherits global and clusterset config the chart cannot see, so the
  chart never requires a `brEx` field or compares two of them

Test your config locally before deploying:

```bash
helm template autoshift/ -f autoshift/values/clusters/my-cluster.yaml
```

## Troubleshooting

### Policies stuck at pending

Check the dependency chain - a downstream policy stays Pending until its dependency is Compliant:

```bash
oc describe configurationpolicy policy-cluster-install-secrets -n local-cluster
```

### Secrets policy `NonCompliant`

The source secrets do not exist. Check they are in the right namespace:

```bash
oc get secrets -n cluster-install-secrets
```

### `ClusterInstance` not created

Check the siteconfig policy for template errors:

```bash
oc describe configurationpolicy policy-cluster-install-siteconfig -n local-cluster
```

### BareMetalHosts stuck in registering

The BMC is unreachable. Verify BMC IP, credentials, and network connectivity from the hub cluster.

---

## AWS cluster provisioning

AutoShift provisions AWS clusters through Hive `ClusterDeployment` by using installer-provisioned infrastructure. The cluster-install policies create all required resources from the rendered-config.

### Architecture

```
values files → cluster-config-maps policy → rendered-config ConfigMaps
                                                    |
                                                    v
                                      cluster-install-aws policy
                                                    |
                                                    v
                                      Secrets (AWS creds, SSH key, pull secret, install-config)
                                      ClusterDeployment
                                      MachinePool
                                      ManagedCluster
```

### AWS configuration structure

For a complete working example, see `autoshift/values/clusters/_example-cluster-install-aws.yaml`. The example file includes all available fields with comments explaining each option.

### AWS-specific fields

#### aws

| Field | Required | Default | Description |
|-------|----------|---------|-------------|
| `region` | Yes | - | AWS region (e.g., `us-east-1`) |
| `credentialRef` | Yes | - | Secret name with `aws_access_key_id` and `aws_secret_access_key` keys |
| `sshPrivateKeyRef` | Yes | - | Secret name with `ssh-privatekey` key |
| `sshPublicKey` | No | - | Inline SSH public key for install-config |
| `sshKeyRef` | No | - | Secret ref (`name`, `key`, `namespace`) for SSH public key |
| `fips` | No | `false` | Enable Federal Information Processing Standards (FIPS) mode (requires RSA or ECDSA SSH keys, not ed25519) |
| `networkType` | No | `OVNKubernetes` | SDN type |
| `zones` | No | every zone in the region | Availability zones for the control plane, workers, and the worker `MachinePool`. Each zone gets its own NAT gateway and Elastic IP |
| `controlPlane.instanceType` | No | `m5.xlarge` | Control plane EC2 instance type |
| `controlPlane.rootVolume` | No | `{iops: 4000, size: 100, type: gp3}` | Control plane root volume config |
| `workers.replicas` | No | `3` | Number of worker nodes |
| `workers.instanceType` | No | `m5.xlarge` | Worker EC2 instance type |
| `workers.rootVolume` | No | `{iops: 2000, size: 100, type: gp3}` | Worker root volume config |

#### pullSecretRef (AWS)

For AWS, `pullSecretRef` supports an object format to specify which key in the secret contains the pull secret:

```yaml
pullSecretRef:
  name: 'aws-creds'                # secret name
  key: 'pullSecret'                 # key in secret (default: .dockerconfigjson)
  namespace: 'cluster-install-secrets'  # optional
```

### AWS prerequisites

#### AWS credentials

The AWS account needs sufficient IAM permissions to create virtual private clouds, EC2 instances, Elastic Load Balancers, Route53 records, S3 buckets, and IAM roles. See the [OpenShift AWS IAM requirements](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html/installing_on_aws/installing-aws-account) for the full list of required permissions.

You can use either:
- **Long-lived credentials**: IAM user with access key and secret key
- **STS (temporary credentials)**: See [Installing with STS](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html/installing_on_aws/installer-provisioned-infrastructure#installing-aws-with-short-term-creds_installing-aws-customizations)

#### Generate SSH keys

The installation program needs an SSH key pair — the private key goes into the `ClusterDeployment` for Hive, and the public key goes into the install-config for node access.

```bash
# ECDSA (required if FIPS is enabled)
ssh-keygen -t ecdsa -b 521 -N '' -f ~/.ssh/ocp-cluster
# Or RSA
ssh-keygen -t rsa -b 4096 -N '' -f ~/.ssh/ocp-cluster
```

> **Warning:** Ed25519 keys are NOT supported when `fips: true`. Use ECDSA or RSA.

#### Route53 base domain

The `baseDomain` must be a Route53 hosted zone in the same AWS account. The installation program creates DNS records for the API and ingress endpoints. Verify your hosted zone exists:

```bash
aws route53 list-hosted-zones --query 'HostedZones[*].Name'
```

### AWS secrets

All secrets can be in a single secret (matching the Red Hat Advanced Cluster Management GUI pattern) or separate secrets.

#### Single secret pattern

```bash
oc create secret generic aws-creds \
  -n cluster-install-secrets \
  --from-literal=aws_access_key_id=<key> \
  --from-literal=aws_secret_access_key=<secret> \
  --from-file=ssh-privatekey=$HOME/.ssh/ocp-cluster \
  --from-file=ssh-publickey=$HOME/.ssh/ocp-cluster.pub \
  --from-file=pullSecret=$HOME/pull-secret.json \
  --from-literal=baseDomain=example.com
```

Then reference the same secret for all fields:
```yaml
aws:
  credentialRef: 'aws-creds'
  sshPrivateKeyRef: 'aws-creds'
  sshKeyRef:
    name: 'aws-creds'
    key: 'ssh-publickey'
pullSecretRef:
  name: 'aws-creds'
  key: 'pullSecret'
```

#### Separate secrets pattern

```bash
# AWS credentials
oc create secret generic aws-creds \
  -n cluster-install-secrets \
  --from-literal=aws_access_key_id=<key> \
  --from-literal=aws_secret_access_key=<secret>

# SSH key
oc create secret generic ssh-private-key \
  -n cluster-install-secrets \
  --from-file=ssh-privatekey=$HOME/.ssh/ocp-cluster

# Pull secret
oc create secret generic default-pull-secret \
  -n cluster-install-secrets \
  --from-file=.dockerconfigjson=$HOME/pull-secret.json \
  --type=kubernetes.io/dockerconfigjson
```

> **Note:** When FIPS is enabled (`fips: true`), SSH keys must be RSA or Elliptic Curve Digital Signature Algorithm (ECDSA). Ed25519 keys are not supported in FIPS mode.

### AWS disconnected installation

For disconnected AWS installs, add the `disconnected` config block. The disconnected config structure is the same as baremetal — see the [disconnected](#disconnected) preceding section for all fields. Both example files (`_example-cluster-install-baremetal.yaml`, `_example-cluster-install-aws.yaml`) include a commented-out disconnected block ready to uncomment.

The install-config automatically includes `imageDigestSources` and `additionalTrustBundle` when mirrors are configured.

### Monitoring AWS installation

```bash
# Check policy status
oc get policies -A | grep cluster-install

# Check ClusterDeployment
oc get clusterdeployment -n my-aws-cluster -o yaml

# Check provision pod logs
oc get pods -n my-aws-cluster | grep provision
oc logs -n my-aws-cluster <provision-pod> -c hive

# Check ManagedCluster
oc get managedcluster my-aws-cluster
```

### AWS troubleshooting

| Issue | Solution |
|-------|----------|
| SSH key type not supported with FIPS | Use RSA or ECDSA keys, not ed25519 |
| AWS credentials invalid | Verify `aws_access_key_id` and `aws_secret_access_key` in source secret |
| `ClusterDeployment` stuck | Check provision pod logs: `oc logs -n <cluster> <provision-pod> -c hive` |
| Install-config validation error | Check the install-config secret: `oc get secret <cluster>-install-config -n <cluster> -o jsonpath='{.data.install-config\.yaml}' \| base64 -d` |
| Release image not found | Verify `ClusterImageSet` exists: `oc get clusterimageset` |
