# cert-manager AutoShift Policy

## Overview
This policy installs the openshift-cert-manager-operator operator by using AutoShift patterns, and
provisions a built-in CA (`policy-cert-manager-ca`). Opt-in policies add
ClusterIssuers of any type (`policy-cert-manager-issuers`) and manage the cluster's API and Ingress
serving certs.

## Built-in CA (`autoshift-ca`)
`policy-cert-manager-ca` creates the `autoshift-ca` ClusterIssuer, the default TLS issuer that components use
via their `tlsIssuer` (GitLab, Keycloak, Vault, …). The **signer is a ref**, so you choose the trust root:

**Placement is a label; the issuer ref (data) is in `config.certManager.ca.issuer`.**

| `config.certManager.ca.issuer.name` | Result |
|---|---|
| `autoshift-selfsigned` (default) | A **self-signed root** is generated (the bootstrap selfSigned issuer is created only in this case). |
| your `Issuer`/`ClusterIssuer` name | `autoshift-ca` becomes an **intermediate CA signed by your issuer**: cert-manager does the signing; AutoShift never handles your CA key. |

- `.issuer.kind` (default `ClusterIssuer`) and `.issuer.group` (default `cert-manager.io`) complete the ref;
  set `.group` for external issuers (Venafi, step-ca, AWS PCA).
- The signer must be able to issue a **CA cert** (`isCA`), for example a `ca` issuer over your root / Venafi / step.
  Public ACME **cannot** (it will not issue CA certs; use ACME for leaf and Route certs, not the CA).
- **Opt out** entirely with `autoshift.io/cert-manager-ca: 'false'` (handled by placement); then components
  must set their own `tlsIssuer`.
- **Two-tier note**: if every cluster's `autoshift-ca` chains to the same enterprise root, spokes trust the
  hub automatically (no CA distribution needed).

## Cluster serving certs: API & Ingress (opt-in, safe, gated)

cert-manager can also manage the cluster's two external serving certs. Both are **opt-in, default OFF** (the
**enable is a label**; issuer refs + SANs are **data in `config.certManager`**), and **separately gated**
because they have very different blast radius:

| | `cert-manager-api-cert` (label) | `cert-manager-ingress-cert` (label) |
|---|---|---|
| Target | `APIServer/cluster` `namedCertificates` for **`api.<domain>`** | `IngressController/default` `defaultCertificate` (**`*.apps.<domain>`** + bare `apps.<domain>`) |
| Behavior | **Additive + SNI** (internal cert & `api-int` untouched) | **Replaces** the wildcard (console, CLI, all routes) |
| Risk | Low | Higher |
| Config | `config.certManager.apiCert.{issuer,extraSANs}` | `config.certManager.ingressCert.{issuer,extraSANs}` |

Issuer defaults to `autoshift-ca`; on a cluster with a real ACME issuer set e.g.
`config.certManager.apiCert.issuer.name: zerossl-production-aws`. Each
certificate gives its `Certificate` and its `Secret` the same name: `cert-manager-api-cert` for the
API server and `cert-manager-ingress-cert` for the default ingress.

**Why it is safe / how it falls back:**
- **Readiness gate**: the policy always creates the cert-manager `Certificate`, but only patches the
  `APIServer` or `IngressController` **once that `Certificate` is `Ready`**. A failed issuance leaves the cluster on
  its default cert (never points it at a cert that has not issued).
- **Additive merge** (`musthave`): does not clobber other operator-managed spec fields.
- **Non-disruptive rotation**: cert-manager keeps the same secret name; the router hot-reloads and the API
  server dynamically reloads. Only the *first* API add rolls one kube-apiserver revision (no reboot).
- **Later failure = alert, not auto-revert**: `policy-cert-manager-{api,ingress}-cert-ready` (inform)
  surface a `Certificate` going NotReady. We deliberately do **not** auto-remove the patch (un-merging would
  flap kube-apiserver revisions). To revert, remove the field from the CR (or set the label `false` and
  delete the `namedCertificate`/`defaultCertificate` entry). This is a manual, deliberate step.
- ⚠️ **Never** name-cert the internal `api-int.<domain>`; it degrades the cluster. The policy only ever
  templates `api.<domain>`.

**Self-signed CA + Ingress: trust companion.** If the ingress issuer is the self-signed `autoshift-ca`, the
cluster's internal clients (console → routes) must also **trust** that CA, or the console breaks. Per the
Red Hat *Configuring certificates* guide, create a `custom-ca` ConfigMap of the CA in `openshift-config` and
patch `proxy/cluster` `spec.trustedCA.name: custom-ca`. Caveats: `trustedCA` is a cluster **singleton**
(conflicts if you already manage it) and applying it triggers a brief per-node kubelet and CRI-O restart. This
step is **not automated** here (default-off, disruptive); prefer a **real or enterprise issuer for ingress**
(`config.certManager.ingressCert.issuer`) to avoid it entirely.

**Rollout order:** enable `cert-manager-api-cert` first (low risk), confirm `oc get co kube-apiserver`
settles (PROGRESSING True→False), then `cert-manager-ingress-cert`.

## Extra ClusterIssuers (opt-in)

`policy-cert-manager-issuers` creates ClusterIssuers from `config.certManager.issuers`. Enable it with the
label `cert-manager-issuers: 'true'`. Any issuer type cert-manager supports works, including ACME, CA,
Vault and Venafi, because each entry's `spec` is passed through unchanged. Point
`config.certManager.{apiCert,ingressCert}.issuer.name` at an issuer created here to use it for the cluster
serving certs.

```yaml
config:
  certManager:
    issuers:
      - name: zerossl-production          # unique; not autoshift-ca or autoshift-selfsigned
        spec:
          acme:
            server: https://acme.zerossl.com/v2/DV90
            email: user@example.com
            privateKeySecretRef:
              name: zerossl-prod
            externalAccountBinding:
              keyID: '<EAB key ID>'
              keySecretRef:
                name: zero-ssl-eabsecret
                key: secret
            solvers:
              - dns01:
                  cloudflare:
                    apiTokenSecretRef:
                      name: cloudflare-api-token-secret
                      key: api-token
    controller:
      overrideArgs:                         # optional; usually needed for DNS01 on private clusters
        - '--dns01-recursive-nameservers=8.8.8.8:53,1.1.1.1:53'
        - '--dns01-recursive-nameservers-only'
```

- **Secrets are created out of band.** EAB HMAC keys, DNS provider tokens and CA key pairs go in the
  `cert-manager` namespace through External Secrets Operator or by hand, never in values files. The issuer
  spec only names them. `_example.yaml` shows the `oc` commands.
- **Validation.** The policy fails, rather than reporting Compliant with nothing applied, when `issuers` is
  missing or empty, when an entry lacks `name` or `spec`, when two entries share a name, or when a name is
  reserved. ACME entries must also set `server`, `privateKeySecretRef.name` and at least one solver, and
  an `externalAccountBinding` must carry `keyID` and `keySecretRef.name`.
- **Readiness.** `policy-cert-manager-issuers-ready` (inform) asserts `Ready=True` on each issuer.
  cert-manager sets that only once an issuer works, so for ACME a bad or missing EAB key, an unreachable
  server or a missing account key Secret reports NonCompliant. Solver credentials, such as a DNS provider
  token, are only used when a Certificate is issued, so they are not caught here; the
  `cert-manager-{api,ingress}-cert-ready` policies surface them once a Certificate uses the issuer.
- **Ownership.** Each ClusterIssuer is applied with `mustonlyhave`, so its spec matches config exactly,
  including lists such as `acme.solvers`. Removing an entry from config leaves its ClusterIssuer in place;
  delete it by hand.
- **Controller arguments.** Where the policy is placed, AutoShift owns
  `CertManager/cluster` `spec.controllerConfig.overrideArgs`: the list is set to exactly what
  `config.certManager.controller.overrideArgs` declares, and removed when it declares none. The rest of
  the CR is carried over. If `CertManager/cluster` cannot be read, the policy fails and leaves it
  untouched.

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
      cert-manager: 'true'
      cert-manager-subscription-name: 'openshift-cert-manager-operator'
      cert-manager-channel: 'stable-v1'
      cert-manager-source: 'redhat-operators'
      cert-manager-source-namespace: 'openshift-marketplace'
      # cert-manager-version: 'cert-manager-operator.v1.x.x'  # Optional: pin to specific CSV version

managedClusterSets:
  managed:
    labels:
      cert-manager: 'true'
      cert-manager-subscription-name: 'openshift-cert-manager-operator'
      cert-manager-channel: 'stable-v1'
      cert-manager-source: 'redhat-operators'
      cert-manager-source-namespace: 'openshift-marketplace'
      # cert-manager-version: 'cert-manager-operator.v1.x.x'  # Optional: pin to specific CSV version

# For specific clusters (optional override)
clusters:
  my-cluster:
    labels:
      cert-manager: 'true'
      cert-manager-channel: 'stable-v1.20'  # Override channel for this cluster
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
- **Version Pinning**: Add `cert-manager-version` label to pin to a specific CSV version
- **Manual Control**: Pinned versions require manual updates to upgrade

To pin to a specific version, set the version label in your clusterset or per-cluster values file:
```yaml
cert-manager-version: 'cert-manager-operator.v1.x.x'
```

Find available CSV versions:
```bash
# List available versions for this operator
oc get packagemanifests openshift-cert-manager-operator -o jsonpath='{.status.channels[*].currentCSV}'
```

## Next Steps: Configuration

### 1. Explore Installed CRDs
After operator installation, check what Custom Resources are available:
```bash
# Wait for operator to install
oc get pods -n cert-manager-operator

# Check available CRDs
oc get crds | grep cert-manager

# Explore CRD specifications
oc explain <CustomResourceName>
```

### 2. Add Configuration Manifests
This is a PolicyGenerator directory, not a Helm chart. Add the operator's custom resources as a file
under `manifests/`, then add a `policies[]` entry in `policy-generator-config.yaml` whose `path` is
that file, with a dependency on `policy-cert-manager-operator-install`. PolicyGenerator wraps the file in a
`ConfigurationPolicy`. `manifests/` has its own `kustomization.yaml`, so a file with no entry is
silently ignored. Inline hub templates work in a plain manifest. For loops, conditionals or multi-line
output, write the manifest as `object-templates-raw`:

```yaml
# manifests/cert-manager-config.yaml
object-templates-raw: |
  - complianceType: musthave
    objectDefinition:
      apiVersion: <operator apiVersion>
      kind: <CustomResource>
      metadata:
        name: cert-manager-config
        namespace: cert-manager-operator
      spec:
        setting: '{{hub index .ManagedClusterLabels "autoshift.io/cert-manager-setting" | default "default-value" hub}}'
```

`scripts/generate-policy.sh` scaffolds the manifest and its entry:

```bash
scripts/generate-policy.sh cert-manager-config --dir policies/stable/cert-manager --target both \
  --label cert-manager --dependency policy-cert-manager-operator-install
```

### 3. Reference Examples
**Study similar complexity policies:**
- **Simple**: `policies/stable/opentelemetry/` - Basic operator install
- **Medium**: `policies/stable/advanced-cluster-security/` - Multiple related policies
- **Complex**: `policies/stable/metallb/` - Multiple configuration types (L2, BGP, and so on)
- **Advanced**: `policies/stable/openshift-data-foundation/` - Storage cluster configuration

### 4. AutoShift Labels
Document any new `autoshift.io/cert-manager-*` label in `autoshift/values/clustersets/_example.yaml`, or the
label-contract check in the validation suite fails.

## Common Patterns

### CSV Status Checking (Optional)
A status assertion such as a CSV `phase: Succeeded` can only be observed, so give it its own
`policies[]` entry with `remediationAction: inform` and a manifest such as:
```yaml
apiVersion: operators.coreos.com/v1alpha1
kind: ClusterServiceVersion
metadata:
  name: cert-manager-operator.v1.x.x  # required: without a name, any succeeded CSV in the namespace matches
  namespace: cert-manager-operator
status:
  phase: Succeeded
```

## Troubleshooting

### Policy Not Applied
1. Check cluster labels: `oc get managedcluster <cluster> --show-labels`
2. Verify placement: `oc get placement -n policies-<release>` (`policies-autoshift` for a release named `autoshift`)
3. Check policy status: `oc describe policy policy-cert-manager-operator-install`

### Operator Installation Issues
1. Check subscription: `oc get subscriptions.operators.coreos.com -n cert-manager-operator`
2. Check install plan: `oc get installplan -n cert-manager-operator`
3. Verify operator source exists: `oc get catalogsource -n openshift-marketplace`

### Template Rendering Issues
1. Validate rendering: `cd tools && go test -tags integration ./internal/resolver/...`
2. Check hub templates: PolicyGenerator manifests use bare `{{hub ... hub}}` delimiters, with no Helm escaping
3. Read the failure: the suite names the chart and the stage that failed (render, hub resolution, spoke resolution, YAML validation, label contract)

## Resources
- [Operator Documentation](https://operatorhub.io/operator/openshift-cert-manager-operator) - Find your operator details
- [AutoShift Developer Guide](../../../docs/developer-guide.md) - Comprehensive policy development guide
- [Red Hat Advanced Cluster Management for Kubernetes documentation](https://access.redhat.com/documentation/en-us/red_hat_advanced_cluster_management_for_kubernetes) - Policy syntax reference in Governance Section
- [Similar Policies](../../README.md) - Browse other policies for patterns and examples