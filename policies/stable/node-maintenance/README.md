# node-maintenance AutoShift Policy

## Overview
This policy installs the node-maintenance-operator operator by using AutoShift patterns.

## Status
✅ **Operator Installation**: Ready to deploy  
🔧 **Configuration**: Requires operator-specific setup (see below)

## Quick Deploy

### Test Locally
```bash
# A PolicyGenerator directory, not a Helm chart: rendering it needs the ${...}
# placeholders substituted first. The validation suite does that, resolves hub and
# spoke templates, and is what CI runs.
cd tools && go test -tags integration ./internal/resolver/...
```

### Enable on Clusters
Edit AutoShift values files to add the operator labels:

```yaml
# In autoshift/values/clustersets/hub.yaml (or other clusterset files)
hubClusterSets:
  hub:
    labels:
      node-maintenance: 'true'
      node-maintenance-subscription-name: 'node-maintenance-operator'
      node-maintenance-channel: 'stable'
      node-maintenance-source: 'redhat-operators'
      node-maintenance-source-namespace: 'openshift-marketplace'
      # node-maintenance-version: 'node-maintenance-operator.v5.x.x'  # Optional: pin to specific CSV version

managedClusterSets:
  managed:
    labels:
      node-maintenance: 'true'
      node-maintenance-subscription-name: 'node-maintenance-operator'
      node-maintenance-channel: 'stable'
      node-maintenance-source: 'redhat-operators'
      node-maintenance-source-namespace: 'openshift-marketplace'
      # node-maintenance-version: 'node-maintenance-operator.v5.x.x'  # Optional: pin to specific CSV version

# For specific clusters (optional override)
clusters:
  my-cluster:
    labels:
      node-maintenance: 'true'
      node-maintenance-version: 'node-maintenance-operator.v5.x.x'  # Pin this cluster to a specific CSV version
```

Labels are defined in values files only, never directly on managed clusters. The cluster-labels policy handles propagating these labels from the values files to managed clusters.

### AutoShift Policy Discovery
New policies are automatically discovered by the ApplicationSet. In Git mode, the ApplicationSet matches `policies/<tier>/*/kustomization.yaml` (and `Chart.yaml` for the Helm holdouts) to pick up every policy directory. No manual registration is required; simply adding your policy folder under one of the tier directories is sufficient.

## Configuration

### Namespace Scope
This operator is configured as:
- **Cluster-scoped**: Manages resources across all namespaces (default)
- **Namespace-scoped**: Limited to specific target namespaces (if `targetNamespaces` is set)

This is a PolicyGenerator directory with no `values.yaml`. To change scope, add a `targetNamespaces` list to `valuesInline` in `manifests/kustomization.yaml`.

### Version Control
This policy supports AutoShift's operator version control system:

- **Automatic Upgrades**: By default, the operator follows automatic upgrade paths within its channel
- **Version Pinning**: Add `node-maintenance-version` label to pin to a specific CSV version
- **Manual Control**: Pinned versions require manual updates to upgrade

To pin to a specific version, set the version label in your clusterset or per-cluster values file:
```yaml
node-maintenance-version: 'node-maintenance-operator.v5.x.x'
```

Find available CSV versions:
```bash
# List available versions for this operator. The package is in more than one catalog, so select one
oc get packagemanifests -n openshift-marketplace -l catalog=redhat-operators \
  --field-selector metadata.name=node-maintenance-operator -o jsonpath='{.items[*].status.channels[*].currentCSV}'
```

## Next Steps: Configuration

### 1. Explore Installed CRDs
After operator installation, check what Custom Resources are available:
```bash
# Wait for operator to install
oc get pods -n openshift-workload-availability

# Check available CRDs
oc get crds | grep nodemaintenance

# Explore CRD specifications
oc explain <CustomResourceName>
```

### 2. Create Configuration Policies
Add operator custom resources as bare manifests under `manifests/`, and add a `policies[]` entry in
`policy-generator-config.yaml` that points at them, with a dependency on
`policy-node-maintenance-operator-install`. PolicyGenerator wraps them into the `Policy`,
`ConfigurationPolicy` and `PlacementBinding`; do not hand-write those, and do not add a `templates/`
directory, which nothing renders. `scripts/generate-policy.sh` scaffolds the entry:

```bash
scripts/generate-policy.sh node-maintenance-config --dir policies/stable/node-maintenance --target both \
  --label node-maintenance --dependency policy-node-maintenance-operator-install
```

#### Common Patterns:
- `manifests/node-maintenance-config.yaml` - Main configuration
- `manifests/node-maintenance-<feature>.yaml` - Feature-specific configs

#### Template Structure:
```yaml
# manifests/node-maintenance-config.yaml
object-templates-raw: |
  - complianceType: musthave
    objectDefinition:
      apiVersion: # Your operator's API version
      kind: # Your operator's Custom Resource
      metadata:
        name: node-maintenance-config
        namespace: openshift-workload-availability
      spec:
        # Your operator-specific configuration
        # Use dynamic labels when needed:
        # setting: '{{hub index .ManagedClusterLabels "autoshift.io/node-maintenance-setting" | default "default-value" hub}}'
```

```yaml
# policy-generator-config.yaml, under policies:
  - name: policy-node-maintenance-config
    dependencies:
      - name: policy-node-maintenance-operator-install
    manifests:
      - path: manifests/node-maintenance-config.yaml
```

### 3. Reference Examples
**Study similar complexity policies:**
- **Simple**: `policies/stable/cert-manager/` - Basic operator install
- **Medium**: `policies/stable/advanced-cluster-security/` - Multiple related policies
- **Complex**: `policies/stable/metallb/` - Multiple configuration types (L2, BGP, and so on)
- **Advanced**: `policies/stable/openshift-data-foundation/` - Storage cluster configuration

### 4. AutoShift Labels
Declare new configuration labels in `autoshift/values/clustersets/_example.yaml`, or the label contract check fails, and use them in manifests:

```yaml
# Add to autoshift/values/clustersets/_example.yaml:
# node-maintenance-setting<string>: Configuration option (default: 'value')
# node-maintenance-feature-enabled<bool>: Enable optional feature (default: 'false')
# node-maintenance-provider<string>: Provider-specific config (default: 'generic')

# Use in manifests:
setting: '{{hub index .ManagedClusterLabels "autoshift.io/node-maintenance-setting" | default "default-value" hub}}'
```

## Common Patterns

### CSV Status Checking (Optional)
For operators that need installation verification, put the check in `test/` as its own
`policies[]` entry with `remediationAction: inform`, never inside an enforcing policy:
```yaml
# test/csv-status.yaml
apiVersion: operators.coreos.com/v1alpha1
kind: ClusterServiceVersion
metadata:
  name: node-maintenance-operator.v5.x.x  # required: without a name, any succeeded CSV in the namespace matches
  namespace: openshift-workload-availability
status:
  phase: Succeeded
```

## Troubleshooting

### Policy Not Applied
1. Check cluster labels: `oc get managedcluster <cluster> --show-labels`
2. Verify placement: `oc get placement -n policies-<release>`
3. Check policy status: `oc describe policy policy-node-maintenance-operator-install -n policies-<release>`

### Operator Installation Issues
1. Check subscription: `oc get subscriptions.operators.coreos.com -n openshift-workload-availability`
2. Check install plan: `oc get installplan -n openshift-workload-availability`
3. Verify operator source exists: `oc get catalogsource -n openshift-marketplace`

### Template Rendering Issues
1. Validate rendering: `cd tools && go test -tags integration ./internal/resolver/...`
2. Check hub templates: PolicyGenerator manifests use bare `{{hub ... hub}}` delimiters, with no Helm escaping
3. Read the failure: the suite names the chart and the stage that failed (render, hub resolution, spoke resolution, YAML validation, label contract)

## Resources
- [Operator Documentation](https://operatorhub.io/operator/node-maintenance-operator) - Find your operator details
- [AutoShift Developer Guide](../../../docs/developer-guide.md) - Comprehensive policy development guide
- [Red Hat Advanced Cluster Management for Kubernetes Policy Documentation](https://access.redhat.com/documentation/en-us/red_hat_advanced_cluster_management_for_kubernetes) - Policy syntax reference in Governance Section
- [Similar Policies](../../README.md) - Browse other policies for patterns and examples