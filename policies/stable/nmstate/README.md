# NMState Policy

This policy automates the deployment of the Kubernetes NMState Operator and manages NodeNetworkConfigurationPolicy (NNCP) resources through structured YAML configuration.

## Overview

NMState provides a Kubernetes-native way to configure network interfaces on cluster nodes. Use this AutoShift policy to:

1. Install the NMState operator
2. Configure network interfaces (bonds, VLANs, ethernet) via structured config
3. Define static routes, DNS settings, OVS bridges, and OVN mappings
4. Generate per-host NNCPs with automatic FQDN hostname resolution

## Enabling NMState

Set the following label on your cluster or clusterset:

```yaml
nmstate: 'true'
```

## Operator Configuration

These labels control the NMState operator installation:

| Label | Description | Default |
|-------|-------------|---------|
| `nmstate` | Enable/disable the operator | `'false'` |
| `nmstate-subscription-name` | Subscription name | `kubernetes-nmstate-operator` |
| `nmstate-channel` | Operator channel | `stable` |
| `nmstate-version` | Pin to specific CSV version | (latest) |
| `nmstate-source` | Catalog source | `redhat-operators` |
| `nmstate-source-namespace` | Catalog namespace | `openshift-marketplace` |

## How It Works

1. You define interface topology, routes, and DNS under `config.networking` in clusterset or cluster values files
2. You define per-host overrides (IPs, ports) under `config.hosts.*.networking`
3. The `cluster-config-maps` policy merges clusterset + cluster config into rendered-config ConfigMaps
4. The nmstate NNCP policy reads the rendered-config via hub templates and generates NNCPs

## Config Structure

All networking configuration lives under `config.networking` in your values files.

### Interface Topology

`config.networking.interfaces` is a **map keyed by user-chosen ID**. Each interface has a `type` field: `bond`, `vlan`, `ethernet`, `linux-bridge`, or `mac-vlan`.

```yaml
config:
  networking:
    interfaces:
      mgmt:                          # user-chosen ID
        type: bond
        name: bond0                  # nmstate interface name
        state: up                    # default: up
        mode: 802.3ad                # bond mode (required for bonds)
        mtu: 9000                    # optional
        miimon: 100                  # MII monitoring interval (optional)
        mac: 'aa:bb:cc:dd:ee:ff'     # optional — sets MAC and adds identifier: mac-address
        ports:                       # bond member interfaces (required for bonds)
          - eno1
          - eno2
        ipv4: disabled               # disabled | dhcp | static
        ipv6: disabled               # disabled | dhcp | autoconf | static

      mgmt-vlan:
        type: vlan
        name: bond0.100
        id: 100                      # VLAN ID (required for vlans)
        base: bond0                  # parent interface (required for vlans)
        mtu: 1500
        ipv4: static                 # per-host IPs in hosts section
        ipv6: disabled

      nic3:
        type: ethernet
        name: eno3
        mac: 'aa:bb:cc:dd:ee:03'     # adds identifier: mac-address to NNCP
        mtu: 9000
        ipv4: dhcp
        ipv6: disabled
```

### MAC-Based Interface Identification

When `mac` is set on an interface, the generated NNCP includes `identifier: mac-address`. This tells nmstate to match the interface by MAC address instead of name — useful for heterogeneous hardware where NIC names vary across hosts but MACs are known.

```yaml
    interfaces:
      # Define ethernet ports by MAC — nmstate matches by MAC, not name
      port1:
        type: ethernet
        name: port1                  # logical name (used in bond ports list)
        mac: '00:23:45:67:89:1a'    # identifier: mac-address auto-added
      port2:
        type: ethernet
        name: port2
        mac: '00:23:45:67:89:1b'
      # Bond references the MAC-identified ports by name
      mgmt:
        type: bond
        name: bond0
        mode: 802.3ad
        ports: [port1, port2]       # nmstate resolves via MAC on port1/port2
        ipv4: dhcp
```

The `name` field on MAC-identified interfaces is a logical name — nmstate uses it for internal reference (e.g., bond port lists, VLAN base interface) but matches the physical NIC by MAC.

### Linux Bridges

`type: linux-bridge` creates a Linux bridge, typically for virtual machine networks: a VLAN-trunk
bridge for a shared network, or a single-port bridge on a dedicated NIC that virtual machines attach
to through a `cnv-bridge` NetworkAttachmentDefinition. The bridge itself usually has no IP.

```yaml
    interfaces:
      station:
        type: linux-bridge
        name: station-nic
        stp: false                   # default: false (nmstate's own default is STP on)
        mcastSnooping: false     # optional; omit to keep the kernel default (on)
        options:                     # optional: any other nmstate bridge option, verbatim
          vlan-protocol: 802.1q      # (not stp or multicast-snooping: use the keys above)
        ports:
          - name: bond2              # a map is passed through verbatim as an nmstate port
            vlan:
              mode: trunk
              trunk-tags:
                - id-range: {min: 20, max: 29}
        ipv4: disabled
      procbus-a:
        type: linux-bridge
        name: br-procbus-a
        mcastSnooping: false
        ports:
          - ens2f0                   # a plain name is a port with default settings
```

- `stp` defaults to `false`. A bridge carrying VM traffic on a dedicated or trunk port rarely wants
  STP, and its listening and learning delays drop traffic when ports come up.
- `ports` entries are either an interface name or an nmstate port map (`name`, `vlan`,
  `stp-priority`, ...). Per-host `ports` overrides work as they do for bonds.
- Linux bridges are left out of the install-time network that the `cluster-install` policy renders.
  They are created on day 2 by this policy.

### ethtool settings

Any interface can carry an `ethtool` block, passed through verbatim to nmstate. It is useful for ring
buffer sizes and interrupt coalescing on NICs that carry latency-sensitive traffic:

```yaml
    interfaces:
      procbus-nic:
        type: ethernet
        name: ens2f0
        ethtool:
          ring:
            rx: 4096
            tx: 4096
          coalesce:
            adaptive-rx: false
            rx-usecs: 0
```

A per-host `ethtool` block replaces the interface's one for that host.

### MAC VLAN interfaces

A `mac-vlan` interface is a host interface with its own MAC address on top of a parent (`base`).
Its main use is the OpenShift Data Foundation node shim: on a Multus public network built with
macvlan, the host cannot reach the Ceph pods through the parent interface, so each node gets a
`mac-vlan` on the same parent with an address on that network. See
[Multus networks](../openshift-data-foundation/README.md#multus-networks).

```yaml
    interfaces:
      odf-public-shim:
        type: mac-vlan
        name: odf-pub-shim           # host interface name
        base: eno8403                # parent interface (required)
        mode: bridge                 # default: bridge (vepa, private, passthru, source)
        promiscuous: true            # default: true
        ipv4: static                 # per-host addresses in hosts.<name>.networking
        ipv6: disabled
```

### OVS Bridges

```yaml
    ovsBridges:
      br1:
        name: ovs-br1
        ports: [bond1]
        stp: false                   # default: false
        allowExtraPatchPorts: true   # default: true
        mcastSnooping: false         # optional
        internalInterface: true      # default: true
```

Each OVS bridge gets its internal `ovs-interface` (same name as the bridge, no IPv4/IPv6) and that
interface as a bridge port, as OpenShift documents for a dedicated OVS bridge carrying a localnet:
the internal interface is required for correct OVS operation even without an IP. Set
`internalInterface: false` to leave it out.

### OVN Bridge Mappings

```yaml
    ovnMappings:
      net1:
        localnet: localnet1
        bridge: ovs-br1
```

### Static Routes

```yaml
    routes:
      default:
        destination: 0.0.0.0/0
        gateway: 10.0.0.1
        interface: bond0.100
      dc:
        destination: 10.0.0.0/8
        gateway: 192.168.1.1
        interface: bond0
        metric: 100                  # optional
        tableId: 254                 # optional
```

### DNS

```yaml
    dns:
      servers:
        - 10.0.0.53
        - 10.0.0.54
      search:
        - example.com
```

### Node Selector

Applied to all cluster-wide NNCPs:

```yaml
    nodeSelector:
      node-role.kubernetes.io/worker: ''
```

## Per-Host Overrides

Each host can override interface properties from the topology. Per-host overrides reference **topology interface IDs**.

```yaml
  hosts:
    master-0:
      networking:
        interfaces:
          mgmt-vlan:                 # references topology interface ID
            ipv4:
              addresses:
                - ip: 10.0.0.10
                  prefixLength: 25
            ipv6:                    # IPv6 static addresses
              addresses:
                - ip: 'fd00::10'
                  prefixLength: 64
          mgmt:                      # override bond ports per-host
            ports: [enp3s0f0, enp3s0f1]
        routes:
          extra:
            destination: 172.16.0.0/12
            gateway: 10.100.1.1
            interface: bond0.100
        dns:
          servers: [10.0.0.55]
          search: [special.example.com]
```

### Per-Host Hostname Resolution

Per-host NNCPs use `kubernetes.io/hostname` as the nodeSelector. The hostname is resolved in this order:

1. **`hosts.*.hostname`**: if set, uses that value as given (for non-standard node names)
2. **`{mapKey}`**: when `clusterInstall.hostnameFormat` is `short`
3. **Auto-constructed**: `{mapKey}.{clusterDomain}`, where `clusterDomain` comes from `dns.config.openshift.io/cluster` on the managed cluster

The cluster-install siteconfig names nodes by the same rule, so the selectors match the nodes it installs.

Set `hostnameFormat` or `hostname` before the cluster installs. Changing either one later renames no
node, because OpenShift does not support changing a node hostname after installation, so the
per-host NNCPs stop matching. See [hosts](../../../docs/cluster-install.md#hosts).

## Generated NNCPs

Each interface gets its own NNCP for fault isolation:

| Config Path | NNCP Name | Notes |
|---|---|---|
| `networking.interfaces.{id}` (bond) | `nmstate-bond-{id}` | One per bond |
| `networking.interfaces.{id}` (vlan) | `nmstate-vlan-{id}` | One per VLAN |
| `networking.interfaces.{id}` (ethernet) | `nmstate-ethernet-{id}` | One per ethernet |
| `networking.interfaces.{id}` (linux-bridge) | `nmstate-linux-bridge-{id}` | One per Linux bridge |
| `networking.interfaces.{id}` (mac-vlan) | `nmstate-mac-vlan-{id}` | One per MAC VLAN |
| `networking.ovsBridges.{id}` | `nmstate-ovs-bridge-{id}` | One per OVS bridge |
| routes + dns + ovnMappings | `nmstate-network-config` | Combined into one |
| `hosts.{name}.networking` | `nmstate-host-{name}` | Per-host with hostname nodeSelector |
| `hosts.{name}.networking.brEx.managed` | `nmstate-br-ex-{name}` | Complete `br-ex` layout for one host; see [migrate a running cluster onto br-ex](../../../docs/cluster-install.md#migrate-a-running-cluster-onto-br-ex) |

**Per-host override rule**: If ANY host defines per-host overrides for an interface, that interface gets per-host NNCPs instead of a cluster-wide NNCP.

## IPv4 Modes

| Mode | Result |
|------|--------|
| `disabled` | `enabled: false` |
| `dhcp` | `enabled: true, dhcp: true` |
| `static` | `enabled: true, dhcp: false` — per-host addresses required |

## IPv6 Modes

| Mode | Result |
|------|--------|
| `disabled` | `enabled: false` |
| `dhcp` | `enabled: true, dhcp: true` |
| `autoconf` | `enabled: true, autoconf: true` (SLAAC) |
| `static` | `enabled: true, dhcp: false, autoconf: false` — per-host addresses required |

## Examples

### Basic Bond with DHCP

```yaml
clusters:
  my-cluster:
    config:
      networking:
        interfaces:
          mgmt:
            type: bond
            name: bond0
            mode: 802.3ad
            ports: [eno1, eno2]
            ipv4: dhcp
            ipv6: disabled
```

Generates: `nmstate-bond-mgmt`

### Bond + VLAN with Static IPs

```yaml
clusters:
  my-cluster:
    config:
      networking:
        interfaces:
          mgmt:
            type: bond
            name: bond0
            mode: 802.3ad
            mtu: 9000
            miimon: 100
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
          search: [example.com]
      hosts:
        master-0:
          networking:
            interfaces:
              mgmt-vlan:
                ipv4:
                  addresses:
                    - ip: 10.0.0.10
                      prefixLength: 25
        master-1:
          networking:
            interfaces:
              mgmt-vlan:
                ipv4:
                  addresses:
                    - ip: 10.0.0.11
                      prefixLength: 25
```

Generates:
- `nmstate-bond-mgmt` — cluster-wide bond (DHCP disabled, no per-host overrides)
- `nmstate-host-master-0` — VLAN with static IP 10.0.0.10
- `nmstate-host-master-1` — VLAN with static IP 10.0.0.11
- `nmstate-network-config` — default route + DNS

### Dual-Stack (IPv4 + IPv6)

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
      v4-vlan:
        type: vlan
        name: bond0.100
        id: 100
        base: bond0
        ipv4: static
        ipv6: disabled
      v6-vlan:
        type: vlan
        name: bond0.200
        id: 200
        base: bond0
        ipv4: disabled
        ipv6: static
    routes:
      default-v4:
        destination: 0.0.0.0/0
        gateway: 10.0.0.1
        interface: bond0.100
      default-v6:
        destination: '::/0'
        gateway: 'fd00::1'
        interface: bond0.200
    dns:
      servers: [10.0.0.53, 'fd00::53']
  hosts:
    master-0:
      networking:
        interfaces:
          v4-vlan:
            ipv4:
              addresses:
                - ip: 10.0.0.10
                  prefixLength: 25
          v6-vlan:
            ipv6:
              addresses:
                - ip: 'fd00::10'
                  prefixLength: 64
```

### OVS Bridge with OVN Mapping for UDN

```yaml
config:
  networking:
    interfaces:
      udn:
        type: bond
        name: bond1
        mode: 802.3ad
        ports: [eno3, eno4]
        ipv4: disabled
        ipv6: disabled
    ovsBridges:
      br1:
        name: ovs-br1
        ports: [bond1]
        stp: false
        allowExtraPatchPorts: true
    ovnMappings:
      net1:
        localnet: localnet1
        bridge: ovs-br1
    nodeSelector:
      node-role.kubernetes.io/worker: ''
```

Generates:
- `nmstate-bond-udn` — bond1 with worker nodeSelector
- `nmstate-ovs-bridge-br1` — OVS bridge with bond1 port
- `nmstate-network-config` — OVN bridge mapping

### User-defined networks on a cluster installed with a custom br-ex

A cluster installed with `networking.brEx` (see [cluster install](../../../docs/cluster-install.md))
already has its bond under `br-phy`, a trunk. Map the localnet to `br-phy` and set no interfaces or
bridges for it:

```yaml
config:
  networking:
    ovnMappings:
      net1:
        localnet: localnet1
        bridge: br-phy
```

With `networking.brEx` set, the policy fails rather than build any `networking.interfaces` entry,
per-host interface override or `networking.ovsBridges` entry that names `br-ex`, `br-phy` or a bond
port. Building one would take those ports or bridges from the bond and cut the node off the network.
The check runs on the merged configuration, so an entry inherited from the clusterset or the global
`config` fails the same way.

### Per-Host Bond Port Overrides

When hosts have different NIC names but the same topology:

```yaml
config:
  networking:
    interfaces:
      mgmt:
        type: bond
        name: bond0
        mode: active-backup
        ports: [eno1, eno2]        # default ports
        ipv4: dhcp
        ipv6: disabled
  hosts:
    worker-0:
      networking:
        interfaces:
          mgmt:
            ports: [enp3s0f0, enp3s0f1]   # different NICs on this host
    worker-1:
      networking:
        interfaces:
          mgmt:
            ports: [enp4s0f0, enp4s0f1]   # different NICs on this host
```

## Validation

The `_validate-cluster-install.tpl` validates at Helm render time:

- Interface `type` and `name` required
- Bond requires `mode` and `ports`
- VLAN requires `id` and `base`
- `ipv4` must be `disabled`, `dhcp`, or `static`
- `ipv6` must be `disabled`, `dhcp`, `autoconf`, or `static`
- Static interfaces require at least one host with addresses
- Per-host interface references must exist in topology
- Per-host addresses require `ip` and `prefixLength`
- Routes require `destination`, `gateway`, and `interface`
- With `networking.brEx`, no interface or OVS bridge in the merged configuration names `br-ex`,
  `br-phy` or a bond port

## Testing

This is a PolicyGenerator directory, not a Helm chart — there is no `values.yaml` to pass. Config
reaches the policy at enforcement time through the cluster's `rendered-config` ConfigMap, built from
`autoshift/values/`, so the suite seeds that from the `_example*.yaml` files rather than taking a
values file on the command line.

```bash
# Render every policy, resolve hub and spoke templates, check the label contract. What CI runs.
cd tools && go test -tags integration ./internal/resolver/...
```

Per-cluster nmstate config is exercised through `autoshift/values/clusters/_example-cluster-install-*.yaml`
— one managed-cluster profile is generated per file, so adding one adds a profile automatically.
