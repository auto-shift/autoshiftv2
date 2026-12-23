# Node Health Check AutoShift Policy

## Overview
Installs the Node Health Check Operator (`node-healthcheck-operator`) by using the
Red Hat Advanced Cluster Management for Kubernetes **PolicyGenerator** pattern. The
directory is a Kustomize source: `policy-generator-config.yaml` wraps the bare manifests under
`manifests/` into a `Policy`, and pairs it with the hand-authored `placement.yaml`.

## Layout
```
nhc/
  kustomization.yaml            # entrypoint: generators: [policy-generator-config.yaml]
  policy-generator-config.yaml  # the PolicyGenerator (policy graph, remediation, eval interval)
  placement.yaml                # Placement predicate (autoshift.io/nhc) + tolerations
  manifests/
    operator-install/
      kustomization.yaml        # renders the shared components/operator-install chart (Namespace +
                                #   OperatorPolicy); per-operator ACM lookups are visible here
```
The operator-install renders the shared `components/operator-install` chart. Edit the visible
lookups in `manifests/operator-install/kustomization.yaml` to tune the subscription and the version. Add
further CRs as new `policies[]` entries in `policy-generator-config.yaml` pointing at their own directories.

## Test Locally
```bash
# Render the policy locally (needs: make install-policy-generator)
scripts/pg-render.sh policies/stable/nhc
```
**Render issues**: run the render command above; hub templates use bare `{{hub … hub}}`

```
# Full validation (helm render + hub/spoke template resolution + label contract)
cd tools && go test -tags integration -count=1 ./internal/resolver/...
```
The `${POLICY_NAMESPACE}`, `${REMEDIATION}`, `${EVAL_COMPLIANT}`, `${EVAL_NONCOMPLIANT}` tokens are
substituted per-deployment by the repo-server CMP before `kustomize build` runs; leave them as-is.

## Enable on Clusters
Labels are defined in values files only, never directly on managed clusters. The cluster-labels
policy propagates them, and this policy's `placement.yaml` selects clusters with
`autoshift.io/nhc: 'true'`.

```yaml
# In autoshift/values/clustersets/hub.yaml (or another clusterset / per-cluster file)
hubClusterSets:
  hub:
    config:
      nhc:
        templates:
          - name: nodehealthcheck-default-test
            spec:
              selector:
                matchLabels:
                  beta.kubernetes.io/os: linux
                matchExpressions:
                  - {key: node-role.kubernetes.io/worker, operator: Exists}
              minHealthy: 2
              unhealthyConditions:
                - {type: Ready, status: "False", duration: 300s}
              remediationTemplate:
                apiVersion: fence-agents-remediation.medik8s.io/v1alpha1
                kind: FenceAgentsRemediationTemplate
                name: fenceagentsremediationtemplate-default
                namespace: openshift-workload-availability
    labels:
      nhc: 'true'
      nhc-subscription-name: 'node-healthcheck-operator'
      nhc-channel: 'stable'
      nhc-source: 'redhat-operators'
      nhc-source-namespace: 'openshift-marketplace'
      # nhc-version: 'node-healthcheck-operator.v1.x.x'  # Optional: pin to a specific CSV
```
`generate-operator-policy.sh --add-to-autoshift` adds these for you (and to `_example*.yaml`, which
the label-contract CI requires for every consumed `autoshift.io/*` key).

The ApplicationSet auto-discovers new directories under `policies/stable/*` (and `certified`/
`community`). No manual registration is required.

## What the policies check
Each `config.nhc.templates[]` entry becomes one cluster-scoped `NodeHealthCheck` named after the entry,
with `spec` passed through unchanged. Before `policy-nhc-template` applies it:

- `policy-nhc-template` refuses an entry with no `spec.selector` (`matchLabels` or
  `matchExpressions`), or with both or neither of `spec.minHealthy` and `spec.maxUnhealthy`. The
  NodeHealthCheck webhook rejects those too, but with a message that does not name the entry.
- `policy-nhc-remediation-template-check` (inform) waits until every referenced remediation template
  exists.
- `policy-nhc-status-available` (inform) waits until the selector matches nodes and they report the
  `unhealthyConditions` types. It also checks two things that matter most on the control plane:
  - **Quorum.** If the entry selects control-plane nodes, the number of nodes it allows to be
    unhealthy at once must not be more than etcd tolerates, `(control-plane nodes - 1) / 2`. On three
    control-plane nodes that is 1, so `maxUnhealthy: 1` (or `minHealthy: 2`, `'51%'`) passes and
    `maxUnhealthy: 2` or `minHealthy: 1` fails. Percentages round up, as NodeHealthCheck rounds them.
    A selector that matches control-plane nodes and dedicated workers skips the quorum guard. The guard requires every selected node to be a control-plane node. 
  - **Fencing coverage.** For a `FenceAgentsRemediationTemplate`, every selected node must have an
    entry in each `nodeparameters` map (for example `--ip`). Keys are Kubernetes `Node` names, so a
    short name where the Node is an FQDN fails here instead of during a remediation.

## Compact clusters (three control-plane nodes)
On a compact cluster every node is a control-plane node that also runs workloads. Each node carries
the `master`, `control-plane` and `worker` roles, and each runs an etcd member.

- **Watch the control plane with one NodeHealthCheck.** Select `node-role.kubernetes.io/control-plane`.
  A `node-role.kubernetes.io/worker` selector also matches all three nodes, so do not add a second,
  worker NodeHealthCheck. A node watched by two NodeHealthChecks is counted against two thresholds. On
  a cluster with dedicated workers, add
  `{key: node-role.kubernetes.io/control-plane, operator: DoesNotExist}` to the worker selector.
- **Keep etcd quorum.** Three etcd members survive one down member. Set `maxUnhealthy: 1`. If a
  second node becomes unhealthy, NodeHealthCheck stops creating remediations until the count drops.
- **Use a remediation that works without the node.** Fence Agents Remediation power-cycles the node
  through its BMC, so it works when the node is unreachable. Each node needs its own BMC address. See
  [far: Compact clusters](../far/README.md#compact-clusters-three-control-plane-nodes).
- **Leave time for a reboot.** A bare-metal server can take several minutes to POST. 300s on `Ready`
  `False` and `Unknown` covers an unplanned kubelet or network outage without fencing a node that is
  only rebooting. Raise it if your servers take longer to boot. NodeHealthCheck postpones remediation
  while the cluster upgrades or a node applies a new MachineConfig. For other planned maintenance, add
  an entry to the NodeHealthCheck's `spec.pauseRequests`.

```yaml
clusters:
  my-compact-cluster:
    labels:
      nhc: 'true'
      far: 'true'            # the FenceAgentsRemediationTemplate below comes from the far policy
    config:
      nhc:
        templates:
          - name: nhc-control-plane
            spec:
              selector:
                matchExpressions:
                  - {key: node-role.kubernetes.io/control-plane, operator: Exists}
              maxUnhealthy: 1
              unhealthyConditions:
                - {type: Ready, status: 'False', duration: 300s}
                - {type: Ready, status: Unknown, duration: 300s}
              remediationTemplate:
                apiVersion: fence-agents-remediation.medik8s.io/v1alpha1
                kind: FenceAgentsRemediationTemplate
                name: far-redfish        # config.far.templates[].name
                namespace: openshift-workload-availability
```

### Safety notes
- **Run a fence test before you enable `nhc`.** Enable `far` first, then fence each node by hand as
  the far README describes. Fix a failure there, not during an outage. A control-plane remediation
  that cannot fence its node stays open, and while it does NodeHealthCheck remediates no other
  control-plane node.
- **NodeHealthCheck guards etcd.** Whatever the threshold, it remediates one control-plane node at a
  time. Before it starts, it checks the etcd guard PodDisruptionBudget in `openshift-etcd`, and
  it only proceeds if the node is already the disrupted member or disrupting it keeps quorum.
  Otherwise it logs a `RemediationSkipped` event and retries every minute.
- **It cannot act when quorum or the API is lost.** NodeHealthCheck and Fence Agents Remediation
  run on the cluster and work through the Kubernetes API. If two of three nodes are down, etcd loses
  quorum, the API stops, and nothing is fenced. That fails safe, but recovery is manual: power the
  nodes on from their BMCs and, if etcd does not recover, follow the OpenShift etcd disaster recovery
  procedure.
- **Pausing.** To stop remediation without removing the policy, set `spec.pauseRequests` in the
  values entry, for example `pauseRequests: ['maintenance']`.

## Version Control
- **Automatic upgrades** within the channel by default.
- **Pin a version** with the `nhc-version` label. A pinned version sets a manual
  install plan (`startingCSV` + `versions`), so upgrades become explicit.
```bash
# Find available CSV versions
oc get packagemanifests node-healthcheck-operator -o jsonpath='{.status.channels[*].currentCSV}'
```

## Adding Configuration (operator CRs)
After the operator installs, add its Custom Resources as **bare manifests**. Do not hand-write a
`ConfigurationPolicy` wrapper, because PolicyGenerator generates it.

1. Explore the CRDs the operator installed:
   ```bash
   oc get pods -n openshift-workload-availability
   oc get crds | grep nhc
   oc explain <CustomResourceName>
   ```
2. For a **static** CR, drop a bare manifest into `manifests/<policy-dir>/`:
   ```yaml
   # manifests/<policy-dir>/nhc-config.yaml
   apiVersion: <operator apiVersion>
   kind: <CustomResource>
   metadata:
     name: nhc-config
     namespace: openshift-workload-availability
   spec:
     setting: value
   ```
3. For a CR that needs **hub templates / loops / conditionals**, use a bare `object-templates-raw`
   manifest instead (PG still wraps it into one ConfigurationPolicy; `complianceType` lives inside):
   ```yaml
   # manifests/nhc-config.yaml
   object-templates-raw: |
     - complianceType: musthave
       objectDefinition:
         apiVersion: <operator apiVersion>
         kind: <CustomResource>
         metadata:
           name: nhc-config
           namespace: openshift-workload-availability
         spec:
           setting: '{{hub index .ManagedClusterLabels "autoshift.io/nhc-setting" | default "default-value" hub}}'
   ```
4. If the config must be its **own** Policy (separate remediation, a dependency, or a different
   predicate), add a `policies[]` entry in `policy-generator-config.yaml` (with `dependencies:` on
   `policy-nhc-operator-install`) and point it at the new manifest with its own
   `placement.placementPath`. `generate-policy.sh --dir policies/stable/nhc` scaffolds this.

Document any new `autoshift.io/nhc-*` label in `autoshift/values/clustersets/_example.yaml`
or the label-contract CI (`go test -tags integration`) fails with `Missing`.

### Readiness / status checks
A status assertion (e.g. CSV `phase: Succeeded`) can only be observed, so give it its own
`policies[]` entry with `remediationAction: inform`. Never fold an inform check into an enforce
manifest, because the root action of the policy overrides it.

## Reference Examples
- **Simple operator**: `policies/stable/cert-manager/`, a bare Namespace + OperatorPolicy (this shape)
- **Multiple related policies / placements**: `policies/stable/advanced-cluster-security/`
- **Multiple config types**: `policies/stable/metallb/`
- **Storage cluster config**: `policies/stable/openshift-data-foundation/`

## Troubleshooting
- **Policy not applied**: `oc get managedcluster <cluster> --show-labels`; check the Placement
  (`oc get placement -n policies-autoshift`) and `oc describe policy policy-nhc-operator-install`.
- **Operator install issues**: `oc get subscription,installplan -n openshift-workload-availability`;
  `oc get catalogsource -n openshift-marketplace`.
- **Render issues**: run the preceding render command; hub templates use bare `{{hub … hub}}`
  delimiters (no Helm `{{ "{{hub" }}` escaping in PolicyGenerator manifests).

## Resources
- [Operator Documentation](https://operatorhub.io/operator/node-healthcheck-operator)
- [AutoShift Developer Guide](../../../docs/developer-guide.md)
- [Red Hat Advanced Cluster Management for Kubernetes PolicyGenerator](https://github.com/open-cluster-management-io/policy-generator-plugin)
