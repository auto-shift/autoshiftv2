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
| Agent credentials | A Secret on each target cluster with `--username` / `--password` | `secretsMode=copy` copies from `sharedSecretNamespace` / `sourceSecretName` into `openshift-workload-availability`; `secretsMode=external` expects the same keys already there; `secretsMode=eso` pulls through `hub-bootstrap-bmc` |
| Agent parameters | `config.far.templates[].sharedparameters` and `nodeparameters` | Passed through to the FAR template; shape depends on the agent |
| BMC TLS trust (optional) | Cluster `Proxy` trusted CA plus `config.far.trustClusterCA: true` | Lets `fence_redfish` verify BMC certificates without `--ssl-insecure` |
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

#### `secretsMode: eso`

`policy-far-eso-secrets` emits `ExternalSecret` objects from `config.far.secrets` into
`openshift-workload-availability` via the shared `components/eso-secret` chart. This does **not**
use `config.eso.secrets`, so per-cluster BMC entries do not replace fleet-wide ExternalSecrets
(lists replace on merge). Shared / non-unique hops stay on `config.eso.secrets`.

Point `secretStoreRef` at an ESO `additionalReadStores` entry (default name
`hub-bootstrap-bmc`). That store is created when the child declares it under
`config.eso.hubBootstrap.additionalReadStores` with `remoteNamespace` set to the parent FAR
namespace (BMC Secrets stay out of `eso-shared`). See
[additional read stores](../external-secrets-operator/README.md#additional-parent-read-stores-additionalreadstores).

```yaml
# Parent hub: BMC Secrets live in the FAR namespace (not eso-shared).
config:
  eso:
    hubBootstrap:
      additionalReadStores:
        - name: hub-bootstrap-bmc
          remoteNamespace: openshift-workload-availability
    secrets:
      - name: bmc-shared-creds
        namespace: openshift-workload-availability
        storeRef: { name: eso-vault, kind: ClusterSecretStore }
```

```yaml
# Managed cluster: FAR pulls via hub-bootstrap-bmc; leave config.eso.secrets unset so clusterset entries remain.
config:
  eso:
    hubBootstrap:
      additionalReadStores:
        - name: hub-bootstrap-bmc
          remoteNamespace: openshift-workload-availability
  far:
    secretsMode: eso
    secretStoreRef:
      name: hub-bootstrap-bmc
      kind: ClusterSecretStore
    secrets:
      - name: bmc-shared-creds
      - name: bmc-worker-0-creds
    templates:
      - name: far-template-redfish
        sharedSecretName: bmc-shared-creds
        nodeSecretNames:
          worker-0: bmc-worker-0-creds
        # ...
```

Omit `data` / `dataFrom` on a `far.secrets` entry to extract the whole remote Secret named `name`.

Readiness is two inform gates before remediation templates:

1. `policy-far-eso-ready` looks up each configured store (`secretStoreRef` / per-entry `storeRef`)
   and each `far.secrets` ExternalSecret and fails with the live Ready condition
   (`status` / `reason` / `message`). Stores must be Ready with reason `Valid`; ExternalSecrets
   must be Ready with reason `SecretSynced`. A Secret that merely exists is not enough.
2. `policy-far-secrets-ready` then requires those synced Secrets to carry non-empty `--username` and
   `--password` keys.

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
| `secretsMode` | `copy` (default) copies FAR-shaped Secrets (`--username` / `--password`) from a source namespace; `external` expects those same keys already in `openshift-workload-availability`; `eso` has `policy-far-eso-secrets` emit ExternalSecrets from `config.far.secrets` (default store `hub-bootstrap-bmc`) |
| `secretStoreRef` | Default `secretStoreRef` for `secretsMode: eso` (`name` / `kind`). Per-entry `storeRef` overrides it. Default name is `hub-bootstrap-bmc` (must match an `eso.hubBootstrap.additionalReadStores[].name`) |
| `secrets` | ExternalSecret entries for `secretsMode: eso`. Always land in `openshift-workload-availability`. Same entry shape as `config.eso.secrets` (`name`, optional `data` / `dataFrom`, `refreshInterval`, `target`) |
| `trustClusterCA` | When `true`, creates ConfigMap `far-trusted-ca` with `config.openshift.io/inject-trusted-cabundle: "true"` and sets `REQUESTS_CA_BUNDLE` / `SSL_CERT_FILE` on the FAR Subscription to `/etc/far-ca/ca-bundle.crt` (volume mount is always declared with `optional: true`). Requires the BMC issuing CA (or verified BMC public certificate) to already be in the cluster truststore (`Proxy/cluster` `spec.trustedCA`). Leave `--ssl-insecure` unset on templates. Default `false` |
| `agent` | Fence agent binary name (default `fence_redfish`) |
| `sharedparameters` | Cluster-wide agent flags |
| `nodeparameters` | Per-node agent flags; nested maps use Kubernetes `Node` names as keys |
| `nodeSecretNames` | Per-node target Secret name in `openshift-workload-availability` |
| `sourceNodeSecrets` | Per-node source Secret name in `sharedSecretNamespace` (`copy` mode only) |
| `autoNodeIPsFromBMH` | Optional Redfish helper: fill `nodeparameters.--ip` from BareMetalHost data when `--ip` is unset. When a BMC address includes an explicit port (for example `:9000`), also fill `nodeparameters.--ipport` unless that key is already set. When the address includes a path after the host, also fill `nodeparameters.--systems-uri` unless that key is already set |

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

### 3. Optional: trust BMC TLS without `--ssl-insecure`

Redfish agents verify the BMC server certificate. When the BMC uses a private issuing CA (or a
self-signed certificate), add that CA PEM to the cluster truststore, then enable
`config.far.trustClusterCA`.

1. Put the BMC issuing CA (public certificate only, never a private key) into the cluster
   trusted CA bundle. Typical path: ConfigMap in `openshift-config` referenced by
   `Proxy/cluster` `spec.trustedCA.name`. AutoShift does not manage that singleton for FAR;
   coordinate with whatever already owns cluster proxy trust.
2. Set `trustClusterCA: true` under `config.far`. `policy-far-operator-install` then creates
   ConfigMap `far-trusted-ca` in `openshift-workload-availability` with
   `config.openshift.io/inject-trusted-cabundle: "true"` (OpenShift fills `ca-bundle.crt`) and
   sets `REQUESTS_CA_BUNDLE` and `SSL_CERT_FILE` to `/etc/far-ca/ca-bundle.crt` on the FAR
   Subscription. The volume mount is always declared with `optional: true` so install stays
   valid when the flag is off.
3. Remove `'--ssl-insecure': ''` from `sharedparameters` (and any per-node overrides). Keep TLS
   verification enabled.
4. Confirm the BMC certificate SAN covers the address FAR dials (IP in `--ip` or a DNS name).
   After the FAR pod restarts with the mount, test `fence_redfish --action status` from that
   pod before relying on remediation.

```yaml
config:
  far:
    trustClusterCA: true
    templates:
      - name: far-template-redfish
        agent: fence_redfish
        sharedparameters:
          '--action': reboot
          # Do not set --ssl-insecure when trustClusterCA is true.
          '--systems-uri': '/redfish/v1/Systems/1'
```

This follows the Red Hat Workload Availability workaround of injecting the cluster CA bundle
into the FAR operand. It is not a native FAR CA field. Turning `trustClusterCA` back to
`false` clears the env paths and deletes `far-trusted-ca`.

### 4. Optional: auto-fill Redfish `--ip` from BareMetalHost

Set `autoNodeIPsFromBMH: true` when using an agent that needs per-node BMC hosts in
`nodeparameters.--ip` and you want those values derived from `metal3.io/v1alpha1`
BareMetalHost data. The helper runs only when `nodeparameters.--ip` is not already set.
When present, the Assisted Installer hostname annotation
`bmac.agent-install.openshift.io/hostname` is preferred over the BareMetalHost name.
If `spec.bmc.address` includes a host port (common OpenShift examples use `:9000`), the
helper also sets `nodeparameters.--ipport` for those nodes so `fence_redfish` keeps the
non-default port. Addresses without an explicit port leave `--ipport` unset (agent
default 443). An existing `nodeparameters.--ipport` map is left unchanged.
When the address includes a path after the host (for example
`redfish-virtualmedia://10.0.0.11:9000/redfish/v1/Systems/<serial>`), the helper also
fills `nodeparameters.--systems-uri` from that path unless that key is already set. Addresses
without a path leave `--systems-uri` unset for that node; keep a shared
`sharedparameters.--systems-uri` if you still need a cluster-wide default (iDRAC or iLO style
`/redfish/v1/Systems/1`). `FenceAgentsRemediationTemplate` objects use `mustonlyhave` so a
later apply that omits `--ipport` or `--systems-uri` removes a stale per-node value left from
an earlier BMC address.

```yaml
templates:
  - name: shutdown-template
    agent: fence_redfish
    autoNodeIPsFromBMH: true
    sharedparameters:
      '--action': reboot
      '--ssl-insecure': ''
      # Optional default when some BMH addresses have no path (iDRAC / iLO).
      # Per-node paths from BMH override this for nodes that have one (Intersight).
      # '--systems-uri': '/redfish/v1/Systems/1'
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
`nodeparameters.--ip` instead. Auto-fill only accepts a complete `--ip` map: a partial hub
result does not skip the managed-cluster fallback, hub-discovered node names stay in that
fallback completeness check, and a partial final result fails rather than omitting nodes
from `--ip`. `--systems-uri` is filled only for nodes whose address includes a path.

### 5. Activate remediation templates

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

Under `secretsMode: eso`, `policy-far-eso-ready` is inform-only and must be Compliant before
`policy-far-secrets-ready` (store `Valid`, ExternalSecret `SecretSynced`). For every
`secretsMode`, `policy-far-secrets-ready` is inform-only and must be Compliant before remediation
templates apply. `policy-far-active-remediations` is inform-only and becomes NonCompliant while any
`FenceAgentsRemediation` exists in `openshift-workload-availability`, which means Node Health Check
is remediating a node. It does not block template policies.
