# gitlab-runner AutoShift Policy

## Overview
This policy installs the gitlab-runner-operator operator by using AutoShift patterns.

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
      gitlab-runner: 'true'
      gitlab-runner-subscription-name: 'gitlab-runner-operator'
      gitlab-runner-channel: 'stable'
      gitlab-runner-source: 'certified-operators'
      gitlab-runner-source-namespace: 'openshift-marketplace'
      # gitlab-runner-version: 'gitlab-runner-operator.v1.x.x'  # Optional: pin to specific CSV version

managedClusterSets:
  managed:
    labels:
      gitlab-runner: 'true'
      gitlab-runner-subscription-name: 'gitlab-runner-operator'
      gitlab-runner-channel: 'stable'
      gitlab-runner-source: 'certified-operators'
      gitlab-runner-source-namespace: 'openshift-marketplace'
      # gitlab-runner-version: 'gitlab-runner-operator.v1.x.x'  # Optional: pin to specific CSV version

# For specific clusters (optional override)
clusters:
  my-cluster:
    labels:
      gitlab-runner: 'true'
      gitlab-runner-version: 'gitlab-runner-operator.v1.x.x'  # Pin this cluster to a specific CSV version
```

Labels are defined in values files only, never directly on managed clusters. The cluster-labels policy handles propagating these labels from the values files to managed clusters.

### AutoShift Policy Discovery
New policies are automatically discovered by the ApplicationSet. In Git mode, the ApplicationSet picks up every `policies/stable/*`, `policies/certified/*` and `policies/community/*` directory that holds a `kustomization.yaml`. No manual registration is required; adding your policy folder under one of those three directories is sufficient.

## Configuration

### Namespace Scope
This operator is configured as:
- **Cluster-scoped**: Manages resources across all namespaces (default)
- **Namespace-scoped**: Limited to specific target namespaces (if `targetNamespaces` is set in `manifests/kustomization.yaml`)

To change scope, set the `targetNamespaces` field under `valuesInline` in `manifests/kustomization.yaml`.

### Version Control
This policy supports AutoShift's operator version control system:

- **Automatic Upgrades**: By default, the operator follows automatic upgrade paths within its channel
- **Version Pinning**: Add `gitlab-runner-version` label to pin to a specific CSV version
- **Manual Control**: Pinned versions require manual updates to upgrade

To pin to a specific version, set the version label in your clusterset or per-cluster values file:
```yaml
gitlab-runner-version: 'gitlab-runner-operator.v1.x.x'
```

Find available CSV versions:
```bash
# List available versions for this operator. The package is in more than one catalog, so select one
oc get packagemanifests -n openshift-marketplace -l catalog=certified-operators \
  --field-selector metadata.name=gitlab-runner-operator -o jsonpath='{.items[*].status.channels[*].currentCSV}'
```

## Next Steps: Configuration

### 1. Explore Installed CRDs
After operator installation, check what Custom Resources are available:
```bash
# Wait for operator to install
oc get pods -n gitlab-runner-system

# Check available CRDs
oc get crds | grep apps.gitlab.com

# Explore CRD specifications
oc explain <CustomResourceName>
```

### 2. Create Configuration Policies
Add operator custom resources as bare manifests in a directory of their own, such as `config/`,
because `manifests/` holds a `kustomization.yaml` and PolicyGenerator renders only what that file
lists. PolicyGenerator wraps the manifests into the `ConfigurationPolicy` and `Policy`, so do not write
those by hand. Inline hub templates work in a plain manifest. Use
`object-templates-raw` for loops, conditionals or multi-line output:

```yaml
# config/gitlab-runner-config.yaml
object-templates-raw: |
  - complianceType: musthave
    objectDefinition:
      apiVersion: <operator apiVersion>
      kind: <CustomResource>
      metadata:
        name: gitlab-runner-config
        namespace: gitlab-runner-system
      spec:
        setting: '{{hub index .ManagedClusterLabels "autoshift.io/gitlab-runner-setting" | default "default-value" hub}}'
```

Then add a `policies[]` entry in `policy-generator-config.yaml` that points at it, with a dependency
on `policy-gitlab-runner-operator-install`.

### 3. Reference Examples
**Study similar complexity policies:**
- **Simple**: `policies/stable/opentelemetry/` - Basic operator install
- **Medium**: `policies/stable/advanced-cluster-security/` - Multiple related policies
- **Complex**: `policies/stable/metallb/` - Multiple configuration types (L2, BGP, and so on)
- **Advanced**: `policies/stable/openshift-data-foundation/` - Storage cluster configuration

### 4. AutoShift Labels
Document every new `autoshift.io/gitlab-runner-*` label in `autoshift/values/clustersets/_example.yaml`, or
the label contract in the validation suite fails, and read it in manifests:

```yaml
# Use in manifests (PolicyGenerator manifests take bare hub delimiters, no Helm escaping):
setting: '{{hub index .ManagedClusterLabels "autoshift.io/gitlab-runner-setting" | default "default-value" hub}}'
```

## Common Patterns

### CSV Status Checking (Optional)
For operators that need installation verification, put the status assertion in its own manifest under
`test/` and give it its own `policies[]` entry with `remediationAction: inform`:

```yaml
# test/gitlab-runner-csv-status.yaml
apiVersion: operators.coreos.com/v1alpha1
kind: ClusterServiceVersion
metadata:
  name: gitlab-runner-operator.v1.x.x  # required: without a name, any succeeded CSV in the namespace matches
  namespace: gitlab-runner-system
status:
  phase: Succeeded
```

## Troubleshooting

### Policy Not Applied
1. Check cluster labels: `oc get managedcluster <cluster> --show-labels`
2. Verify placement: `oc get placement -n policies-<release>`
3. Check policy status: `oc describe policy policy-gitlab-runner-operator-install -n policies-<release>`

### Operator Installation Issues
1. Check subscription: `oc get subscriptions.operators.coreos.com -n gitlab-runner-system`
2. Check install plan: `oc get installplan -n gitlab-runner-system`
3. Verify operator source exists: `oc get catalogsource -n openshift-marketplace`

### Template Rendering Issues
1. Validate rendering: `cd tools && go test -tags integration ./internal/resolver/...`
2. Check hub templates: PolicyGenerator manifests use bare `{{hub ... hub}}` delimiters, with no Helm `{{ "{{hub" }}` escaping
3. Read the failure: the suite names the chart and the stage that failed (render, hub resolution, spoke resolution, YAML validation, label contract)

## Resources
- [Operator Documentation](https://operatorhub.io/operator/gitlab-runner-operator) - Find your operator details
- [AutoShift Developer Guide](../../../docs/developer-guide.md) - Comprehensive policy development guide
- [Red Hat Advanced Cluster Management for Kubernetes Policy Documentation](https://access.redhat.com/documentation/en-us/red_hat_advanced_cluster_management_for_kubernetes) - Policy syntax reference in Governance Section
- [Similar Policies](../../README.md) - Browse other policies for patterns and examples