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

After install, the nmstate policy keeps managing these interfaces except the **uplink chain**: the
interface carrying the default route (OVN turns it into `br-ex`), its VLAN base and bond ports,
routes through it, and DNS. Re-declaring those day-2 conflicts with `br-ex`. See "The install
uplink is skipped" in the nmstate README for the rule and the `day2: true|false` override.

### hosts

Per-host hardware and networking configuration. Each key is the short hostname (siteconfig constructs the FQDN as `{key}.{clusterName}.{baseDomain}`).

```yaml
hosts:
  master-0:
    role: master                           # 'master' (default) or 'worker'
    bmcIP: '192.168.1.10'
    bmcPrefix: 'redfish-virtualmedia'      # BMC protocol prefix
    bmcEndpoint: '/redfish/v1/Systems/1'   # optional, overrides cluster-level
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
                                                 /--> siteconfig (baremetal, method: siteconfig)
prereqs (Compliant) --> secrets (Compliant) --<---> argocd Application (method: argocd, see below)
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

## Method: argocd (edge clusters)

`clusterInstall.method: argocd` uses the same `networking` / `hosts` / `disconnected` /
`clusterInstall` schema. Instead of a SiteConfig `ClusterInstance`, the cluster is installed by
the `components/cluster-install` Helm chart, run as one ArgoCD Application per cluster
(`<release>-install-<cluster>` in the GitOps namespace). SiteConfig remains the default; use the
argocd method when you need what SiteConfig does not do:

- **BMC lifecycle**: reset BMCs, eject stale virtual media, and delete stale Ironic nodes before
  install; push the hub CA into the BMC trust stores; set boot-from-disk afterwards
- **Pull-mode registration**: the spoke registers itself, so the hub never needs to reach the spoke
- **Ordered, observable steps**: each step is an ArgoCD sync wave, visible in the Application

See `autoshift/values/clusters/_example-cluster-install-edge.yaml` for every option.

### What owns what

| Concern | Owner |
|---------|-------|
| Namespace, KlusterletAddonConfig, ClusterImageSet | `policy-cluster-install-prereqs` (same as SiteConfig) |
| Pull secret / BMC Secrets, `secrets.source: policy` | `policy-cluster-install-secrets` copies from `secretSourceNamespace` |
| Pull secret / BMC Secrets, `secrets.source: eso` | the chart's ExternalSecrets (the policy copy is skipped) |
| ClusterDeployment, AgentClusterInstall, InfraEnv, BMH, NMStateConfig, ManagedCluster | the chart |
| `ClusterInstance` | none: `policy-cluster-install-siteconfig` skips argocd clusters |
| Day-2 (nmstate, disconnected mirrors, ...) | the usual policies, which read the same rendered config |

The ManagedCluster is created with the cluster's `autoshift.io/*` labels plus the owning
labels, so policies bind as soon as the cluster imports. `cluster-labels` then takes over the
labels as usual.

### Sync waves

| Phase / wave | Resources |
|------|-----------|
| PreSync −10 | ExternalSecrets (`secrets.source: eso` only) |
| PreSync −8 | `<cluster>-preflight` Job. Fails if a SiteConfig `ClusterInstance` with the same name exists, then waits (default 30 min) for the pull and BMC Secrets |
| PreSync 0 | `<cluster>-reset-bmcs` Job (`resetBMCs`). It is skipped once the AgentClusterInstall exists, so later syncs never reset BMCs on an installed cluster |
| −5 … −1 | Namespace, install manifests ConfigMap, mirror registry ConfigMap, ClusterCurator, node-configs |
| 0 | ClusterDeployment, AgentClusterInstall, InfraEnv, BareMetalHosts (created paused), NMStateConfig, ManagedCluster |
| 1 | configure-bmcs: hub ingress CA and Ironic cert into the BMC trust stores (`deployCertsToBMCs`), then unpause the BMHs |
| 2 | patch-bmh: set the BMH image URL from the InfraEnv ISO |
| 4 | configure-bmc-boot: waits for every agent to register (the discovery ISO is running), then ejects virtual media and sets a continuous boot-from-disk override |
| 5 | auto-approve agents once every host has registered (`autoApproveHosts`; pins the install disk from `rootDeviceHints`); pull mode: update-agents / update-manifests; two-node fencing credentials (`fencing`). Standalone chart use only: argocd-agent registration (`argocdAgent`) |
| 6 | scrub-install-credentials (pull mode): waits for the install to complete, then removes the credential entries from the install manifests ConfigMaps (see below) |

Install manifests can only come from ConfigMaps (`manifestsConfigMapRefs`). Pull mode therefore
puts the klusterlet bootstrap credentials in one (`import-configmap.yaml`). In standalone use, the
chart's `argocdAgent` also puts the agent's client certificate and private key in another
(`argocd-agent-client-tls.yaml`).
assisted-service only reads them to build the install. Once the AgentClusterInstall reports
`Completed`, the wave-6 Job deletes those entries, so the hub keeps the key only in the
cert-manager Secret. On the spoke, the pull-mode import Job deletes its `spoke-config` ConfigMap
and its cluster-admin ClusterRoleBinding after the import manifests are applied.

The Application syncs automatically (`selfHeal: true`, `prune: false`) and retries with backoff.
Install-step Jobs run once. After a chart upgrade, their pod template differences are ignored (Job
templates are immutable). To re-run a step with the new template, delete its Job and Argo recreates
it.
Status fields that the Jobs and controllers patch are in `ignoreDifferences`.

### Rollout order

Upgrade AutoShift, which updates the policies, **before** switching an existing cluster to
`method: argocd`. If the rendered config reaches the hub while the old siteconfig policy is
still active, that policy can create a `ClusterInstance` for the cluster. The chart's preflight
Job rejects this case and the Application stays in a failed sync. Delete the `ClusterInstance`
(and its generated resources), then let the Application retry.

### Secrets

- `secrets.source: policy` (default): create `pullSecretRef` and `bmcCredentialRef` in
  `secretSourceNamespace`, exactly as for SiteConfig.
- `secrets.source: eso`: set `argocd.secrets.eso.secretStoreRef` and the remote keys. The
  ExternalSecrets use `creationPolicy: Orphan`, so the Secrets survive Application deletion.
  `pullSecretRef` is not required.

Secrets are never taken from values files.

### Teardown

- **Default** (`allowCascadeDelete: false`, `baremetalHostResourcePolicy: keep`): deleting the
  cluster from values deletes the Application only. The installed resources stay in place.
  Remove them deliberately: delete the ManagedCluster, then the cluster namespace (BMHs
  deprovision and power off).
- **`allowCascadeDelete: true`**: adds the ArgoCD resources finalizer. Deleting the
  Application deletes the BMHs, ClusterDeployment and the other chart resources.
- **Reusing hosts for a different cluster** (for example three SNOs becoming one compact
  cluster): remove the old clusters in one change and add the new one in a later change, after the
  old BMHs are gone. Otherwise the new Application's `reset-bmcs` and BMHs race the old BMHs,
  which target the same BMCs.
- **Before reinstalling** the same hosts, make sure the old Agents and the assisted-service
  host records are gone (delete the namespace and wait). `resetBMCs` with `cleanIronicNodes`
  handles stale Ironic nodes and virtual media.

### Migrating from flat chart values

Standalone builds of the chart used flat values (`clusterName`, `nodes`, `pullSecret`, ...). Those
are deprecated. Convert them with:

```bash
tools/cluster-install/convert-flat-values.py old-values.yaml -o autoshift/values/clusters/my-cluster.yaml
```

The converter never copies the pull secret or BMC passwords. It writes `pullSecretRef` /
`bmcCredentialRef` names and prints the Secrets to create. The host keys come from the node
hostnames, so BMH names can change (for example `node0` becomes `cp-0`). Review the output, then
render it with `helm template autoshift/ ...` to run validation.

### Argo CD agent

The chart can enroll a cluster in an Argo CD agent principal at install time (`argocdAgent` in
standalone chart values), but AutoShift does not use that. AutoShift enrolls clusters with its own
agent policies after import. In pull mode the import happens during the install, so the agent comes
up as soon as policies reach the new cluster. Set the mode label on the cluster, for example
`gitops-infra: 'agent-autonomous'`; see [Argo CD agent](gitops-agent.md).
`clusterInstall.argocd.argocdAgent` is rejected with a pointer there.

## Two-node topologies

| Topology | How to configure | SiteConfig method | ArgoCD method |
|---|---|---|---|
| **Two-node arbiter (TNA)**, OCP 4.19+ | `controlPlaneAgents: 2`, two `role: master` hosts, one `role: arbiter` host | Rendered: the ClusterInstance gets `clusterType: HighlyAvailableArbiter` (live install blocked by hardware boot handling on the test hardware) | Supported and tested: the AgentClusterInstall gets `provisionRequirements.arbiterAgents` |
| **Two-node fencing (TNF)**, OCP 4.22+ (4.20–4.21: TechPreviewNoUpgrade) | `controlPlaneAgents: 2`, two `role: master` hosts, `clusterInstall.fencing: true`, Redfish BMCs | Rendered: BMAC builds fencing credentials from the BMH annotation (not tested live) | Supported and tested: the chart's `fencing-credentials` Job sets them |

TNA details:

- The arbiter is an etcd member that runs no workloads, so it can be a much smaller machine.
- Set `mastersSchedulable: true`: there are no workers.
- Arbiter hosts are not counted in `controlPlaneAgents` or as workers.
- Validation allows only the supported 2+1 layout.

TNF details:

- Pacemaker on the two control-plane nodes fences a failed peer through its BMC. Each control-plane
  Agent needs `spec.fencingCredentialsSecretRef`, a Secret holding the BMC `address`, `username`,
  `password` and `certificateVerification`. With `clusterInstall.fencing: true`:
  - **SiteConfig method:** the BareMetalHosts are BMAC-managed, so they get
    `bmac.agent-install.openshift.io/create-fencing-credentials-secret` and BMAC builds the Secret
    from the BMH's BMC address and credentials Secret.
  - **ArgoCD method:** the chart does not hand BareMetalHosts to BMAC, so that annotation would do
    nothing. A wave-5 Job (`<cluster>-fencing-credentials`) does the same work: it matches each
    control-plane Agent by boot MAC, writes `<agent>-fencing-credentials`, and sets the ref. The BMC
    username and password are copied as base64 and never decoded or logged.
  - `certificateVerification` follows the BMH's `disableCertificateVerification` (default `Disabled`).
- The BMC address is used as-is (for example `redfish-virtualmedia+https://10.0.0.20/redfish/v1/Systems/1`).
  cluster-etcd-operator takes the host, port (443/80 from the scheme if omitted) and systems path from it.
- Fencing needs Redfish (`bmcPrefix` containing `redfish`). IPMI is rejected.
- **MCE 2.17.x:** assisted-service forces `featureSet: DevPreviewNoUpgrade` on TNF installs, so the
  cluster can never be upgraded (fixed upstream for 4.22 GA). With `baselineCapabilitySet: None`,
  also enable `CloudCredential`, or the install hangs in `finalizing`. Use TNF on MCE 2.17 for
  evaluation only.
- **Hub prerequisite:** assisted-service defaults to `TNF_CLUSTERS_SUPPORT=false`. Turn it on in
  the hub clusterset config, through the assisted-service override that Red Hat does not support:

  ```yaml
  config:
    acm:
      provisioning:
        assistedServiceConfig:
          TNF_CLUSTERS_SUPPORT: 'true'
  ```

Test results: `docs/test-results/cluster-install-argocd-method.md`.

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
