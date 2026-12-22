# kiali AutoShift Policy

## Overview
This policy installs the kiali-ossm operator by using AutoShift patterns.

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
      kiali: 'true'
      kiali-subscription-name: 'kiali-ossm'
      kiali-channel: 'stable'
      kiali-source: 'redhat-operators'
      kiali-source-namespace: 'openshift-marketplace'
      # kiali-version: 'kiali-operator.v2.x.x'  # Optional: pin to specific CSV version

managedClusterSets:
  managed:
    labels:
      kiali: 'true'
      kiali-subscription-name: 'kiali-ossm'
      kiali-channel: 'stable'
      kiali-source: 'redhat-operators'
      kiali-source-namespace: 'openshift-marketplace'
      # kiali-version: 'kiali-operator.v2.x.x'  # Optional: pin to specific CSV version

# For specific clusters (optional override)
clusters:
  my-cluster:
    labels:
      kiali: 'true'
      kiali-channel: 'candidate'  # Override channel for this cluster
```

Labels are defined in values files only, never directly on managed clusters. The cluster-labels policy handles propagating these labels from the values files to managed clusters.

### AutoShift Policy Discovery
New policies are automatically discovered by the ApplicationSet. In Git mode, the ApplicationSet picks up every `policies/stable/*`, `policies/certified/*` and `policies/community/*` directory that holds a `kustomization.yaml`. No manual registration is required; simply adding your policy folder under one of those directories is sufficient.

## Configuration

### Namespace Scope
This operator is configured as:
- **Cluster-scoped**: Manages resources across all namespaces (default)
- **Namespace-scoped**: Limited to specific target namespaces (if `targetNamespaces` is set in `manifests/kustomization.yaml`)

To change scope, add a `targetNamespaces` list to the `valuesInline` block of `manifests/kustomization.yaml`, which the shared `components/operator-install` chart reads.

### Version Control
This policy supports AutoShift's operator version control system:

- **Automatic Upgrades**: By default, the operator follows automatic upgrade paths within its channel
- **Version Pinning**: Add `kiali-version` label to pin to a specific CSV version
- **Manual Control**: Pinned versions require manual updates to upgrade

To pin to a specific version, set the version label in your clusterset or per-cluster values file:
```yaml
kiali-version: 'kiali-operator.v2.x.x'
```

Find available CSV versions:
```bash
# List available versions for this operator
oc get packagemanifests kiali-ossm -o jsonpath='{.status.channels[*].currentCSV}'
```

## Next Steps: Configuration

### 1. Explore Installed CRDs
After operator installation, check what Custom Resources are available:
```bash
# Wait for operator to install
oc get pods -n openshift-operators

# Check available CRDs
oc get crds | grep kiali

# Explore CRD specifications
oc explain <CustomResourceName>
```

### 2. Add Configuration Manifests
This is a PolicyGenerator directory, not a Helm chart. Add the operator's custom resources as a file
under `manifests/`, then add a `policies[]` entry in `policy-generator-config.yaml` whose `path` is
that file, with a dependency on `policy-kiali-operator-install`. PolicyGenerator wraps the file in a
`ConfigurationPolicy`. `manifests/` has its own `kustomization.yaml`, so a file with no entry is
silently ignored. Inline hub templates work in a plain manifest. For loops, conditionals or multi-line
output, write the manifest as `object-templates-raw`:

```yaml
# manifests/kiali-config.yaml
object-templates-raw: |
  - complianceType: musthave
    objectDefinition:
      apiVersion: <operator apiVersion>
      kind: <CustomResource>
      metadata:
        name: kiali-config
        namespace: openshift-operators
      spec:
        setting: '{{hub index .ManagedClusterLabels "autoshift.io/kiali-setting" | default "default-value" hub}}'
```

`scripts/generate-policy.sh` scaffolds the manifest and its entry:

```bash
scripts/generate-policy.sh kiali-config --dir policies/stable/kiali --target both \
  --label kiali --dependency policy-kiali-operator-install
```

### 3. Reference Examples
**Study similar complexity policies:**
- **Simple**: `policies/stable/opentelemetry/` - Basic operator install
- **Medium**: `policies/stable/advanced-cluster-security/` - Multiple related policies
- **Complex**: `policies/stable/metallb/` - Multiple configuration types (L2, BGP, and so on)
- **Advanced**: `policies/stable/openshift-data-foundation/` - Storage cluster configuration

### 4. AutoShift Labels
Document any new `autoshift.io/kiali-*` label in `autoshift/values/clustersets/_example.yaml`, or the
label-contract check in the validation suite fails.

## Common Patterns

### CSV Status Checking (Optional)
A status assertion such as a CSV `phase: Succeeded` can only be observed, so give it its own
`policies[]` entry with `remediationAction: inform` and a manifest such as:
```yaml
apiVersion: operators.coreos.com/v1alpha1
kind: ClusterServiceVersion
metadata:
  name: kiali-operator.v2.x.x  # required: without a name, any succeeded CSV in the namespace matches
  namespace: openshift-operators
status:
  phase: Succeeded
```

## Troubleshooting

### Policy Not Applied
1. Check cluster labels: `oc get managedcluster <cluster> --show-labels`
2. Verify placement: `oc get placement -n policies-<release>` (`policies-autoshift` for a release named `autoshift`)
3. Check policy status: `oc describe policy policy-kiali-operator-install`

### Operator Installation Issues
1. Check subscription: `oc get subscriptions.operators.coreos.com -n openshift-operators`
2. Check install plan: `oc get installplan -n openshift-operators`
3. Verify operator source exists: `oc get catalogsource -n openshift-marketplace`

### Template Rendering Issues
1. Validate rendering: `cd tools && go test -tags integration ./internal/resolver/...`
2. Check hub templates: PolicyGenerator manifests use bare `{{hub ... hub}}` delimiters, with no Helm escaping
3. Read the failure: the suite names the chart and the stage that failed (render, hub resolution, spoke resolution, YAML validation, label contract)

## Resources
- [Operator Documentation](https://operatorhub.io/operator/kiali-ossm) - Find your operator details
- [AutoShift Developer Guide](../../../docs/developer-guide.md) - Comprehensive policy development guide
- [Red Hat Advanced Cluster Management for Kubernetes Policy Documentation](https://access.redhat.com/documentation/en-us/red_hat_advanced_cluster_management_for_kubernetes) - Policy syntax reference in Governance Section
- [Similar Policies](../../README.md) - Browse other policies for patterns and examples