# far AutoShift Policy

## Overview

Installs the fence-agents-remediation operator and creates `FenceAgentsRemediationTemplate`
resources so Red Hat OpenShift can fence nodes with any Fence Agents Remediation (FAR)
supported agent. The templates are inert until a separate remediation trigger, typically a
`NodeHealthCheck`, points at them. Configuration lives under `config.far` in AutoShift values
files. Credentials stay in a Secret you create on the cluster; values files never hold BMC
passwords.

Enable the policy with `far: 'true'` on the clusterset or cluster that should run FAR.

## Before you start

| You need | Where | Notes |
|---|---|---|
| Agent credentials | A Secret on each target cluster with `--username` / `--password` | `secretsMode=copy` copies from `sharedSecretNamespace` / `sourceSecretName` into `openshift-workload-availability`; `secretsMode=external` expects the same keys already there |
| Agent parameters | `config.far.templates[].sharedparameters` and `nodeparameters` | Passed through to the FAR template; shape depends on the agent |
| `far: 'true'` label | Clusterset or per-cluster values | Labels are defined in values only; never set `autoshift.io/*` on a `ManagedCluster` by hand |

## Enable on clusters

```yaml
# autoshift/values/clustersets/hub.yaml (or managed / per-cluster overrides)
hubClusterSets:
  hub:
    labels:
      far: 'true'
      far-subscription-name: 'fence-agents-remediation'
      far-channel: 'stable'
      far-source: 'redhat-operators'
      far-source-namespace: 'openshift-marketplace'
      # far-version: 'fence-agents-remediation.v1.x.x'  # Optional: pin to a specific CSV
```

## Configure FAR

Put the FAR block under `config` for the same clusterset or cluster. A full example lives in
`autoshift/values/clustersets/_example.yaml`.

### 1. Deliver the credential Secret

FAR reads `--username` and `--password` from Secrets in `openshift-workload-availability`.
Choose how those Secrets get there with `far.secretsMode`.

#### `secretsMode: copy` (default)

Create a Secret with FAR keys `--username` and `--password` on each cluster. The policy copies it
into `openshift-workload-availability` without changing the key names. Use the same key shape for
`copy` and `external`.

```bash
oc create secret generic bmc-shared-creds -n eso-shared \
  --from-literal=--username='<bmc-user>' \
  --from-literal=--password='<bmc-password>'
```

```yaml
config:
  far:
    secretsMode: copy
    sharedSecretNamespace: eso-shared
    sourceSecretName: bmc-shared-creds
    sharedSecretName: bmc-shared-creds
```

#### `secretsMode: external`

Use External Secrets Operator or another out-of-band process to land the Secret directly in
`openshift-workload-availability`. The Secret must already use FAR keys `--username` and
`--password`. The enforce secrets policy does not copy; `policy-far-secrets-ready` informs until
the Secret exists and blocks remediation templates until it is Compliant.

```bash
oc create secret generic bmc-shared-creds -n openshift-workload-availability \
  --from-literal=--username='<bmc-user>' \
  --from-literal=--password='<bmc-password>'
```

```yaml
config:
  far:
    secretsMode: external
    sharedSecretName: bmc-shared-creds
```

Do not put credentials in values files.

### 2. Define remediation templates

Each entry under `templates` becomes one `FenceAgentsRemediationTemplate` in
`openshift-workload-availability`. Structured fields cover the shared FAR knobs. Agent-specific
flags go in `sharedparameters` and `nodeparameters` and are passed through unchanged.

```yaml
config:
  far:
    secretsMode: copy
    sharedSecretNamespace: eso-shared
    sourceSecretName: bmc-shared-creds
    sharedSecretName: bmc-shared-creds
    templates:
      # Redfish: per-node BMC hosts in nodeparameters.--ip
      - name: far-template-redfish
        agent: fence_redfish
        remediationStrategy: OutOfServiceTaint
        retrycount: 15
        retryinterval: '5s'
        timeout: '60s'
        sharedparameters:
          '--action': reboot
          '--ssl-insecure': ''
          '--systems-uri': '/redfish/v1/Systems/1'
        nodeparameters:
          '--ip':
            worker-0: '10.0.0.11'
            worker-1: '10.0.0.12'
      # Cisco UCS: shared UCS Manager IP, per-node plugs
      - name: far-template-cisco-ucs
        agent: fence_cisco_ucs
        remediationStrategy: OutOfServiceTaint
        retrycount: 15
        retryinterval: '5s'
        timeout: '60s'
        sharedparameters:
          '--action': reboot
          '--ip': ucs-manager.example.com
          '--ssl-insecure': ''
        nodeparameters:
          '--plug':
            worker-0: 'org-root/ls-worker-0'
            worker-1: 'org-root/ls-worker-1'
```

Use one template entry per agent configuration you need on the cluster. Agent flags in
`sharedparameters` and `nodeparameters` are passed through unchanged.

| Field | Purpose |
|---|---|
| `secretsMode` | `copy` (default) copies FAR-shaped Secrets (`--username` / `--password`) from a source namespace; `external` expects those same keys already in `openshift-workload-availability` |
| `agent` | Fence agent binary name (default `fence_redfish`) |
| `sharedparameters` | Cluster-wide agent flags |
| `nodeparameters` | Per-node agent flags; nested maps use Kubernetes `Node` names as keys |
| `nodeSecretNames` | Per-node target Secret name in `openshift-workload-availability` |
| `sourceNodeSecrets` | Per-node source Secret name in `sharedSecretNamespace` (`copy` mode only) |
| `autoNodeIPsFromBMH` | Optional Redfish helper: fill `nodeparameters.--ip` from BareMetalHost data when `--ip` is unset. When a BMC address includes an explicit port (for example `:9000`), also fill `nodeparameters.--ipport` unless that key is already set |

#### Per-node credentials

When some nodes use different credentials under `secretsMode: copy`, create a Secret per node in
`sharedSecretNamespace`, then map those nodes under the template. Nodes omitted from the maps
continue to use the shared Secret. Under `secretsMode: external`, land each per-node Secret in
`openshift-workload-availability` with `--username` / `--password` and list them in
`nodeSecretNames` only.

```bash
oc create secret generic eso-worker-0-creds -n eso-shared \
  --from-literal=--username='<bmc-user-worker-0>' \
  --from-literal=--password='<bmc-password-worker-0>'
```

```yaml
templates:
  - name: shutdown-template
    sharedparameters:
      '--action': reboot
      '--ssl-insecure': ''
      '--systems-uri': '/redfish/v1/Systems/1'
    nodeparameters:
      '--ip':
        worker-0: '10.0.0.11'
        worker-1: '10.0.0.12'
    # worker-0 uses its own credentials; worker-1 keeps the shared Secret
    nodeSecretNames:
      worker-0: bmc-worker-0-creds
    sourceNodeSecrets:
      worker-0: eso-worker-0-creds
```

### 3. Optional: auto-fill Redfish `--ip` from BareMetalHost

Set `autoNodeIPsFromBMH: true` when using an agent that needs per-node BMC hosts in
`nodeparameters.--ip` and you want those values derived from `metal3.io/v1alpha1`
BareMetalHost data. The helper runs only when `nodeparameters.--ip` is not already set.
When present, the Assisted Installer hostname annotation
`bmac.agent-install.openshift.io/hostname` is preferred over the BareMetalHost name.
If `spec.bmc.address` includes a host port (common OpenShift examples use `:9000`), the
helper also sets `nodeparameters.--ipport` for those nodes so `fence_redfish` keeps the
non-default port. Addresses without an explicit port leave `--ipport` unset (agent
default 443). An existing `nodeparameters.--ipport` map is left unchanged.
`FenceAgentsRemediationTemplate` objects use `mustonlyhave` so a later apply that omits
`--ipport` removes a stale per-node port left from an earlier BMC address.

```yaml
templates:
  - name: shutdown-template
    agent: fence_redfish
    autoNodeIPsFromBMH: true
    sharedparameters:
      '--action': reboot
      '--ssl-insecure': ''
      '--systems-uri': '/redfish/v1/Systems/1'
```

On managed clusters, AutoShift reads BareMetalHosts from the hub in that cluster's namespace
first, then falls back to `openshift-machine-api` on the managed cluster. On the self-managed
hub, set `nodeparameters.--ip` explicitly.

Before enabling auto mode on a hub-provisioned bare-metal cluster, confirm the BareMetalHost
exists on the hub:

```bash
oc get baremetalhost -n <cluster-name>
oc get baremetalhost -n <cluster-name> -o jsonpath='{.items[*].spec.bmc.address}{"\n"}'
```

If that list is empty, or any BareMetalHost is missing `spec.bmc.address`, set
`nodeparameters.--ip` instead. Auto-fill only accepts a complete map: a partial hub result
does not skip the managed-cluster fallback, hub-discovered node names stay in that
fallback completeness check, and a partial final result fails rather than omitting nodes
from `--ip`.

### 4. Activate remediation templates

The FAR policy creates `FenceAgentsRemediationTemplate` objects. It does not create a remediation
trigger. Without a trigger that references those templates, unhealthy nodes are not fenced
automatically.

The `nhc` policy creates that trigger: set `nhc: 'true'` and add a `NodeHealthCheck` entry under
`config.nhc.templates` whose `remediationTemplate` names a template from `config.far.templates[].name`.
See [policies/stable/nhc/README.md](../nhc/README.md). Any other Medik8s-compatible trigger, managed
out of band, works the same way.

```yaml
config:
  nhc:
    templates:
      - name: far-worker-fencing
        spec:
          selector:
            matchExpressions:
              - {key: node-role.kubernetes.io/worker, operator: Exists}
              - {key: node-role.kubernetes.io/control-plane, operator: DoesNotExist}
          minHealthy: '51%'
          unhealthyConditions:
            - {type: Ready, status: 'False', duration: 300s}
            - {type: Ready, status: Unknown, duration: 300s}
          remediationTemplate:
            apiVersion: fence-agents-remediation.medik8s.io/v1alpha1
            kind: FenceAgentsRemediationTemplate
            name: far-template-redfish
            namespace: openshift-workload-availability
```

When Node Health Check creates a `FenceAgentsRemediation`, `policy-far-active-remediations` reports
NonCompliant until that remediation finishes.

## Compact clusters (three control-plane nodes)

On a compact cluster every node is a control-plane node that also runs workloads, so the template
has to fence control-plane nodes. Nothing in the policy changes for that: give every node its own
BMC address in `nodeparameters.--ip`, keyed by its Kubernetes `Node` name exactly as `oc get nodes`
prints it (often the FQDN). The `nhc` policy checks that every node its NodeHealthCheck selects has
an entry in each `nodeparameters` map before it creates the NodeHealthCheck. See
[nhc: Compact clusters](../nhc/README.md#compact-clusters-three-control-plane-nodes) for the
NodeHealthCheck side, including `maxUnhealthy: 1` for etcd quorum.

Dell iDRAC over Redfish:

```yaml
config:
  far:
    secretsMode: external
    sharedSecretName: bmc-creds          # openshift-workload-availability/bmc-creds
    templates:
      - name: far-redfish
        agent: fence_redfish
        remediationStrategy: OutOfServiceTaint
        retrycount: 5
        retryinterval: '5s'
        timeout: '180s'                  # whole agent run, power off and on
        sharedparameters:
          '--ssl-insecure': ''           # iDRAC self-signed certificate
          '--power-timeout': '60'        # iDRAC can take over 20 s (the default) to report On
          '--systems-uri': '/redfish/v1/Systems/System.Embedded.1'
        nodeparameters:
          '--ip':
            node1.cluster.example.com: '192.0.2.21'
            node2.cluster.example.com: '192.0.2.22'
            node3.cluster.example.com: '192.0.2.23'
```

`--action` is left out because FAR defaults it to `reboot`. With `secretsMode: external`, create the
Secret once the operator-install policy has created the namespace. `policy-far-secrets-ready` reports
NonCompliant until the Secret exists, and the template waits for it.

```bash
oc create secret generic bmc-creds -n openshift-workload-availability \
  --from-literal=--username='<idrac-user>' \
  --from-literal=--password='<idrac-password>'
```

External Secrets Operator or any other out-of-band process can deliver the same Secret. Use
`secretsMode: copy` instead to copy it from a namespace you control. If the nodes' BareMetalHosts
carry the iDRAC addresses, `autoNodeIPsFromBMH: true` can fill `--ip` instead of listing it.

### Fence test before enabling Node Health Check

Run a fence test with `far: 'true'` and before setting `nhc: 'true'`. The FAR controller image
includes the fence agents, so run the agent there with the template's parameters. Pass them on stdin
so the password stays out of the process list.

```bash
NS=openshift-workload-availability
U=$(oc get secret bmc-creds -n $NS -o go-template='{{index .data "--username" | base64decode}}')
P=$(oc get secret bmc-creds -n $NS -o go-template='{{index .data "--password" | base64decode}}')
fence() {  # fence <bmc-ip> <action>
  printf 'ip=%s\nusername=%s\npassword=%s\nssl_insecure=1\nsystems_uri=%s\naction=%s\n' \
    "$1" "$U" "$P" /redfish/v1/Systems/System.Embedded.1 "$2" |
    oc exec -i -n $NS deploy/fence-agents-remediation-controller-manager -c manager -- fence_redfish
}
for ip in 192.0.2.21 192.0.2.22 192.0.2.23; do fence $ip status; done   # each prints Status: ON
```

Every BMC must answer `status`. Then reboot one node at a time with `fence <ip> reboot`. Skip the
node the controller pod runs on (`oc get pod -n $NS -o wide`): `fence_redfish` powers the node off
and then on, and the pod would stop in between, leaving the node off. Reboot that node from its
iDRAC, or run the agent in a controller pod on another node (`oc exec -i -n $NS <pod> -c manager --
fence_redfish`; the deployment runs two replicas). Wait for the node to be `Ready` and `oc get co etcd` to show the operator available and not degraded before you
move on to the next node. Never reboot a second control-plane node while one is down.

If a `reboot` prints `Timed out waiting to power ON` before `Success: Rebooted`, raise
`--power-timeout` (default 20 s; Dell iDRACs can take longer to report On). The agent recovered that
time, but against a slower BMC it fails, and FAR then retries the whole reboot. Keep `timeout`
above the full off-and-on cycle.

## Observability

`policy-far-secrets-ready` is inform-only and must be Compliant before remediation templates apply.
`policy-far-active-remediations` is inform-only and becomes NonCompliant while any
`FenceAgentsRemediation` exists in `openshift-workload-availability`, which means Node Health Check
is remediating a node. It does not block template policies.

## Where FAR resources can be created

`policy-far-admission` applies Red Hat's mitigation for [RHSB-2026-022](https://access.redhat.com/security/vulnerabilities/RHSB-2026-022), described in
[KCS 7151091](https://access.redhat.com/kb/7151091). The Operator fences the node that a
`FenceAgentsRemediation` names, whichever namespace the resource is in. Outside `openshift-workload-availability`,
the policy refuses new `FenceAgentsRemediation` and `FenceAgentsRemediationTemplate` resources from callers that can
create them only in their own namespace. Cluster administrators, Node Health Check and other controllers with cluster-wide
permission are not affected, so a template in another namespace still fences nodes.

Resources that already exist in other namespaces are not affected. Find them with:

```bash
oc get fenceagentsremediations.fence-agents-remediation.medik8s.io,fenceagentsremediationtemplates.fence-agents-remediation.medik8s.io -A
```
