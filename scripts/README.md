# AutoShift Scripts Documentation

This directory contains utility scripts for AutoShiftv2 policy generation and management.

## Quick Reference

| Script | Purpose |
|--------|---------|
| `generate-operator-policy.sh` | Generate new operator policies |
| `generate-policy.sh` | Generate configuration (non-operator) policies |
| `update-operator-policies.sh` | Regenerate existing policies from template |
| `generate-imageset-config.sh` | Generate ImageSetConfiguration for oc-mirror (auto-resolves dependencies) |
| `update-operator-channels.sh` | Update operator channels from catalog |
| `dev-checks.sh` | Run development quality checks (shellcheck, kubeconform) |
| `sync-bootstrap-values.sh` | Sync bootstrap chart values from policies |
| `create-quay-repos.sh` | Create Quay.io repositories for charts |
| `deploy-oci.sh` | Deploy AutoShift from OCI registry |
| `generate-bootstrap-installer.sh` | Generate release installation artifacts |
| `get-operator-dependencies.sh` | Extract operator dependencies from catalog |
| `pg-render.sh` | Render one PolicyGenerator policy the way the repo-server plugin does |
| `render-policygen-charts.sh` | Render PolicyGenerator policies into Helm charts for an OCI release (`make render-policy-charts`) |
| `oc-mirror-to-values.sh` | Print `config.disconnected.releaseSignatures` and `config.update-service` values from oc-mirror output |
| `build-docs.sh` | Build the documentation site |
| `install-release-toolchain.sh` | Install the toolchain `make release` needs in the release container |

---

## 📦 generate-operator-policy.sh

Generate RHACM operator policies for AutoShiftv2 as PolicyGenerator directories.

### Usage

```bash
./scripts/generate-operator-policy.sh <component-name> <subscription-name> --channel <channel> --namespace <namespace> [options]
```

### Required Parameters

- `<component-name>`: Name for your policy component (e.g., 'cert-manager', 'metallb')
- `<subscription-name>`: Exact operator subscription name from catalog (e.g., 'cert-manager', 'metallb-operator')
- `--channel <channel>`: Operator channel to subscribe to (e.g., 'stable', 'fast', 'stable-v1')
- `--namespace <namespace>`: Target namespace for operator installation

### Optional Parameters

- `--version <version>`: Pin to specific operator version (CSV name, optional)
- `--namespace-scoped`: Generate a namespace-scoped operator policy (default: cluster-scoped)
- `--short-name <name>`: Abbreviation used in the policy name, `policy-<name>-operator-install`, in place of the component name. The directory and labels keep the component name. See [Policy name length](#policy-name-length)
- `--no-uninstall`: Skip the teardown policies. Use it for an operator that must never be torn down through its label, such as OpenShift GitOps. See [Teardown policies](#teardown-policies)
- `--uninstall-only <dir>`: Add the teardown policies to an existing operator policy and nothing else. Takes no other arguments. See [Adding a teardown to an existing policy](#adding-a-teardown-to-an-existing-policy)
- `--add-to-autoshift`: Automatically add the component to autoshift values files
- `--values-files <files>`: Comma-separated list of values files to update (e.g., 'hub,sbx')
- `--show-integration`: Show manual integration instructions
- `--help`: Display help message

### Examples

#### Generate a cluster-scoped operator policy
```bash
./scripts/generate-operator-policy.sh cert-manager cert-manager-operator --channel stable --namespace cert-manager
```

#### Generate with AutoShift integration
```bash
./scripts/generate-operator-policy.sh metallb metallb-operator --channel stable --namespace metallb-system --add-to-autoshift
```

#### Generate with version pinning
```bash
./scripts/generate-operator-policy.sh cert-manager cert-manager-operator --channel stable --namespace cert-manager --version cert-manager.v1.14.4 --add-to-autoshift
```

#### Generate a namespace-scoped operator
```bash
./scripts/generate-operator-policy.sh my-operator my-operator --channel stable --namespace my-operator --namespace-scoped
```

#### Generate with an abbreviated policy name
```bash
./scripts/generate-operator-policy.sh node-feature-discovery nfd --channel stable --namespace openshift-nfd --short-name nfd
```

### Policy name length

The generator names the policy `policy-<component>-operator-install`. It drops a trailing
`-operator` from the component name there, because the suffix already says it:
`nvidia-gpu-operator` produces `policy-nvidia-gpu-operator-install`.

A policy name can be at most 40 characters. ACM replicates each policy to managed clusters as
`<policy-namespace>.<policy-name>`, which must fit in 62 characters, and `make test` rejects longer
names. That leaves 16 characters for the component, and the generator stops with the measured
length when it does not fit.

Pass `--short-name` with an abbreviation, as the existing `policy-acs-`, `policy-virt-`,
`policy-nfd-` and `policy-rhtas-operator-install` policies do. The directory and the
`autoshift.io/<component>` labels keep the full component name.

### Generated Structure

The script creates an ACM **PolicyGenerator** directory (Kustomize source), not a Helm chart:

```
policies/stable/<component-name>/
├── kustomization.yaml            # entrypoint: generators: [policy-generator-config.yaml]
├── policy-generator-config.yaml  # PolicyGenerator: policy graph, remediation, eval interval
├── placement.yaml                # Placement predicate (autoshift.io/<component>) + tolerations
├── placement-remove-operands.yaml   # teardown: uninstall, uninstall-operands
├── placement-operands-gone.yaml     # teardown: uninstall, uninstall-operands
├── placement-remove-operator.yaml   # teardown: uninstall
├── README.md                     # Policy documentation
└── manifests/
    ├── operator-install/         #   renders components/operator-install (Namespace + OperatorPolicy)
    ├── remove-operands/          #   renders components/operator-uninstall, part operands
    ├── operands-gone/            #   part gone, the inform barrier
    └── remove-operator/          #   part operator
```

It also writes `tools/testdata/<component>-uninstall.yaml`, described in
[Teardown policies](#teardown-policies).

### Teardown policies

Unless `--no-uninstall` is passed, the generator adds three policies that remove the operator when
its label asks for it:

| Policy | Runs on | Does |
|---|---|---|
| `policy-<component>-remove-operands` | `uninstall`, `uninstall-operands` | Deletes every top-level instance of the operator's custom resources |
| `policy-<component>-operands-gone` | `uninstall`, `uninstall-operands` | Inform only. NonCompliant until every instance is gone |
| `policy-<component>-remove-operator` | `uninstall` | Removes the Subscription, cluster service version and unused OperatorGroup, after `operands-gone` |

Their names are no longer than `policy-<component>-operator-install`, so a component that fits the
[policy name length](#policy-name-length) fits these too. How they work at runtime:
[removing an operator](../docs/policy-behavior.md#removing-an-operator).

The operands are discovered on the cluster, so the validation suite needs something to discover.
`tools/testdata/<component>-uninstall.yaml` holds a labelled CRD, the Subscription, the
cluster service version that owns the CRD, and one instance. Its kind is a placeholder: replace it
with one CRD the operator's cluster service version owns, from
`oc get csv -n <namespace> -o yaml`, under `spec.customresourcedefinitions.owned`.

### Adding a teardown to an existing policy

```bash
./scripts/generate-operator-policy.sh --uninstall-only policies/stable/node-feature-discovery
```

The generator reads the label prefix, package, namespace, channel, catalog source and short policy
name from the policy's `manifests/operator-install/kustomization.yaml` and
`policy-generator-config.yaml`, then writes the same files a new scaffold gets. It appends the
teardown entries to `policy-generator-config.yaml`, and a Removing the operator section to the
README when it has none. It stops without writing anything when it cannot read a value, when the
policy already has a teardown, or for `acm`, `global-hub` and `gitops`, whose operators run the
policies or the hub that a teardown depends on.

Afterwards, replace the stub's placeholder kind, and say in the README what deleting this operator's
custom resources deletes.

The manifests are **bare** — you author only the resource, and PolicyGenerator generates the
`ConfigurationPolicy` wrapper and injects `remediationAction`/`severity`/`evaluationInterval`. The
per-deployment `${POLICY_NAMESPACE}`, `${REMEDIATION}`, `${EVAL_COMPLIANT}`, `${EVAL_NONCOMPLIANT}`
and `${CLUSTER_SET_SUFFIX}` tokens are substituted by the repo-server CMP before `kustomize build`.

### Key Features

- **Version Control**: Supports operator version pinning via CSV names for precise lifecycle management
- **Subscription Name Labels**: Automatically adds `<component>-subscription-name` label for operator tracking
- **Channel Configuration**: Sets up proper channel subscriptions
- **AutoShift Integration**: Optional automatic addition to the `_example*.yaml` files and the profiles you choose
- **Namespace Support**: Handles both cluster-scoped and namespace-scoped operators (`targetNamespaces`)
- **PolicyGenerator native**: bare manifests + hand-authored placement; no Helm chart boilerplate

### Version Control

The script generates policies that use AutoShift's new version control approach:

- **Automatic Upgrades**: By default, operators upgrade automatically within their channel
- **Version Pinning**: Use `--version` to pin to a specific CSV for controlled deployments
- **Dynamic Control**: Cluster labels can override default behavior at runtime
- **No Install Plan Management**: Version control handles upgrade approval automatically

When `--version` is specified, the script adds version labels to AutoShift values files, enabling precise control over operator versions across your fleet.

### Configuration Labels

The operator manifest reads these AutoShift labels via hub templates (`{{hub … hub}}`), with the
defaults baked in as literals. Set them in values files to override per clusterset/cluster:

```yaml
<component>: "true"                           # Enable/disable the operator (placement predicate)
<component>-subscription-name: "<subscription-name>"  # Operator subscription name
<component>-channel: "<channel>"              # Operator channel
<component>-version: "operator-name.v1.x.x"  # Specific CSV version (optional)
<component>-source: "redhat-operators"               # Catalog source
<component>-source-namespace: "openshift-marketplace" # Catalog namespace
```


---

## 📦 generate-policy.sh

Generate RHACM configuration (non-operator) policies for AutoShiftv2. Use this for policies that configure cluster resources (ConfigurationPolicy) rather than install operators (OperatorPolicy).

### Usage

```bash
./scripts/generate-policy.sh [policy-name] [options]
```

Missing required values are prompted interactively.

### Parameters

- `<policy-name>` (positional): Kebab-case name for the policy (e.g., `my-config`, `dns-tolerations`). At most 33 characters, because the generated policy is `policy-<policy-name>` and policy names are limited to 40 (see [Policy name length](#policy-name-length))

### Options

- `--dir DIR`: Policy directory - existing or new (default: prompted)
- `--target TARGET`: Placement target: `hub`, `spoke`, `both`, `all` (default: prompted)
- `--label LABEL`: Label predicate key without `autoshift.io/` prefix (default: directory basename; ignored for `hub`/`all` targets)
- `--dependency POLICY`: Policy this one depends on, repeatable. Takes the policy name with or without its `policy-` prefix, so `--dependency lvm-operator-install` and `--dependency policy-lvm-operator-install` are equivalent
- `--add-to-autoshift`: Add enable label to AutoShift values files (not for `all`)
- `--values-files FILES`: Comma-separated list of values files to update (e.g., `hub,sbx`). The `_example*.yaml` files are always updated. By default an interactive run also offers a picker of the other profiles, and a non-interactive run updates only the examples
- `--help`: Display help message

### Examples

#### Generate a spoke configuration policy (new directory)
```bash
./scripts/generate-policy.sh my-config --dir policies/stable/my-component --target spoke
```

#### Add a configuration policy to an existing policy directory
```bash
./scripts/generate-policy.sh dns-config --dir policies/stable/openshift-dns --target hub
```

#### Generate with a dependency
```bash
./scripts/generate-policy.sh storage-config --dir policies/stable/odf-config --target both --dependency odf-operator-install
```

#### Generate with AutoShift integration
```bash
./scripts/generate-policy.sh my-config --dir policies/stable/my-component --target both --add-to-autoshift
```

#### Interactive mode (prompts for all values)
```bash
./scripts/generate-policy.sh
```

### Placement Targets

PG placements carry **no** `spec.clusterSets` — scoping comes from the ManagedClusterSetBindings the
top autoshift chart creates in the policy namespace, filtered by a label predicate:

| Target | Predicate |
|--------|-----------|
| `hub` | `autoshift.io/cluster-type In ['hub']` |
| `spoke` | `autoshift.io/cluster-type In ['spoke']` **AND** `autoshift.io/<label> In ['true']` |
| `both` | `autoshift.io/<label> In ['true']` (hub + managed) |
| `all` | none (every bound cluster) |

### Behavior

- **New directory**: Creates a full PolicyGenerator dir (`kustomization.yaml`,
  `policy-generator-config.yaml`, `placement.yaml`, a bare manifest, and a `README.md` skeleton
  with TODOs to complete).
- **Existing directory** (must already be a PolicyGenerator dir): adds a bare manifest, a
  `placement-<policy>.yaml`, and appends a `policies[]` entry (with its own placement + any
  dependencies) to `policy-generator-config.yaml`.

### Generated Structure (new directory)

```
policies/<dir-name>/
├── kustomization.yaml                  # entrypoint
├── policy-generator-config.yaml        # PolicyGenerator (one policies[] entry)
├── placement.yaml                      # Placement predicate for the target
├── README.md                           # skeleton with TODOs
└── manifests/
    └── <policy-name>.yaml              # bare placeholder resource (PG wraps it)
```

The generated manifest is a **bare** placeholder ConfigMap — replace it with your actual resource
(no ConfigurationPolicy wrapper). For hub templates, loops, or conditionals, replace it with a bare
`object-templates-raw:` manifest instead.

---

## 🔄 update-operator-policies.sh

> [!NOTE]
> Operator policies no longer carry a bare `manifests/operator.yaml`: the OperatorPolicy is rendered
> from the shared `components/operator-install` chart by `manifests/operator-install/kustomization.yaml`,
> and `scripts/templates/manifest-operator.yaml.template` no longer exists. The script therefore finds
> nothing to regenerate. To change every operator install at once, edit `components/operator-install`.

Re-render every operator's bare OperatorPolicy manifest (`manifests/operator.yaml`, wherever it lives
under `manifests/`) from `manifest-operator.yaml.template`. Use this when the template gains a new
feature (e.g. a new OperatorPolicy field) and you want to propagate it to all operators at once. It
regenerates ONLY the OperatorPolicy manifest — not the Namespace, placement, or
`policy-generator-config.yaml` — and validates each dir with a PolicyGenerator render.

### Usage

```bash
./scripts/update-operator-policies.sh [options]
```

### Options

- `--operator NAME`: Only regenerate a specific operator (directory name, e.g., kiali)
- `--verbose`: Show the params extracted from each operator manifest
- `--help`: Display help message

### Examples

```bash
# Regenerate all operator policies
./scripts/update-operator-policies.sh

# Regenerate only tempo
./scripts/update-operator-policies.sh --operator tempo

# Regenerate with verbose output
./scripts/update-operator-policies.sh --verbose
```

### Workflow

The script regenerates policies and relies on git for review:

```bash
# 1. Run the script
./scripts/update-operator-policies.sh

# 2. Review changes
git diff

# 3. Discard all changes if not needed
git checkout -- policies/

# 4. Or selectively stage changes
git add -p
```

### How It Works

For each `manifests/**/operator.yaml` containing `kind: OperatorPolicy`, the script extracts the
operator's real params from the existing manifest and re-renders from the template:

- **component_name**: from `name: install-operator-<component>`
- **label_prefix**: from the `autoshift.io/<prefix>-channel` label (may differ from component_name, e.g. `virt`)
- **namespace**: the operatorGroup namespace
- **subscription_name / source / source_namespace / channel**: the `| default "…"` baked into each hub template
- **namespace-scoped**: re-injects `targetNamespaces` if the operatorGroup had it

Structural drift is reset to the template (that is the point); the extracted per-operator values are
preserved. An operator whose manifest is non-standard (a param can't be extracted) is **skipped**,
not clobbered — review those by hand. Trident (NetApp's custom install shape) is the current example.

---

## 📝 Template Files

The `scripts/templates/` directory contains templates used by the policy generator:

### Files

- `kustomization.yaml.template`: Kustomize entrypoint (shared by both generators)
- `pg-config-operator.yaml.template`: PolicyGenerator config for operator policies
- `placement-operator.yaml.template`: Placement for operator policies (`autoshift.io/<component>`)
- `manifest-operator-install-kustomization.yaml.template`: caller of `components/operator-install`, which renders the Namespace and the OperatorPolicy
- `manifest-operator-uninstall-kustomization.yaml.template`: caller of `components/operator-uninstall`, one per teardown part
- `placement-remove-operands.yaml.template`, `placement-remove-operator.yaml.template`: teardown placements
- `testdata-operator-uninstall.yaml.template`: validation suite stub for the teardown discovery
- `pg-config.yaml.template`: PolicyGenerator config for configuration policies
- `manifest-config.yaml.template`: bare placeholder ConfigMap for configuration policies
- `README.md.template`: Policy documentation template (operator policies)
- `README-config.md.template`: Policy documentation template (configuration policies)

### Template Variables

Templates use these placeholders (substituted by the generators; the `${...}` PolicyGenerator
tokens are left intact for the repo-server CMP):

Operator templates:
- `{{COMPONENT_NAME}}`: Component name used in policy/manifest names (e.g., 'cert-manager')
- `{{LABEL_PREFIX}}`: Prefix for cluster labels (e.g., 'cert-manager' in `autoshift.io/cert-manager-channel`); matches COMPONENT_NAME
- `{{SUBSCRIPTION_NAME}}`: Operator subscription name
- `{{NAMESPACE}}`: Target namespace for operator installation
- `{{CHANNEL}}`: Operator channel
- `{{SOURCE}}`: Operator catalog source (e.g., 'redhat-operators')
- `{{SOURCE_NAMESPACE}}`: Catalog source namespace (e.g., 'openshift-marketplace')
- `{{POLICY_COMPONENT}}`: The component in policy names, `policy-<component>-operator-install`: the `--short-name` value, or the component name without a trailing `-operator`
- `{{PART}}`, `{{STEP}}`, `{{OLM_LABEL}}`: teardown templates only. The `components/operator-uninstall` part, the teardown step in a placement name, and the Operator Lifecycle Manager label `<package>.<namespace>` cut to 63 characters

Configuration templates:
- `{{DIR_BASENAME}}`: Directory name (PolicyGenerator `metadata.name`)
- `{{POLICY_NAME}}`: Policy/manifest name (e.g., 'dns-tolerations')
- `{{LABEL}}`: Placement predicate label without the `autoshift.io/` prefix
- `{{POLICY_DIR}}`, `{{PLACEMENT_SUMMARY}}`, `{{DEPENDENCY_BLOCK}}`: the policy directory, the placement description in the README, and the generated `dependencies` block

## 🛠️ Development

### Adding New Templates

1. Create template file in `scripts/templates/`
2. Use consistent placeholder format: `{{VARIABLE_NAME}}`
3. Update generator script to use new template
4. Document template variables

### Testing Scripts

```bash
# PolicyGenerator render (needs: make install-policy-generator). The generators run this
# validation automatically, but you can re-run it by hand:
PG_RENDER() { scripts/pg-render.sh "$1"; }

# Test operator policy generation
./scripts/generate-operator-policy.sh test-op test-operator --channel stable --namespace test-operator
PG_RENDER policies/stable/test-op/
rm -rf policies/stable/test-op/ tools/testdata/test-op-uninstall.yaml

# Test configuration policy generation
./scripts/generate-policy.sh test-config --dir policies/stable/test-config --target both
PG_RENDER policies/stable/test-config/
rm -rf policies/stable/test-config/

# Test imageset generation
./scripts/generate-imageset-config.sh autoshift/values/clustersets/hub.yaml --operators-only --output test-imageset.yaml
cat test-imageset.yaml
rm test-imageset.yaml
```

### Common Issues

| Issue | Solution |
|-------|----------|
| Script permission denied | Run `chmod +x scripts/*.sh` |
| Bash version incompatibility | Scripts require Bash 3.2+ (macOS compatible) |
| Template not found | Ensure scripts/templates/ directory exists |
| Invalid YAML output | Check template indentation and escaping |

---

## 🔧 generate-imageset-config.sh

Generate ImageSetConfiguration YAML for oc-mirror disconnected mirroring.

This script automatically:
- Discovers all enabled operators from your values files, or with `--all-operators` every operator they declare
- Resolves operator dependencies recursively (e.g., `odf-operator` → `odf-dependencies` → sub-operators)
- Checks every requested package and channel against the Red Hat, certified and community catalogs, and fails on one that does not exist
- Adds `defaultChannel` for each operator package (required by oc-mirror)
- Mirrors the CSVs that values files pin, not only the channel head (see [Version pins](#version-pins))
- Mirrors the OpenShift Service Mesh 3 CSV whose istiod the ingress operator runs for the Gateway API (see [Gateway API operator](#gateway-api-operator))
- Deduplicates cross-catalog dependencies (e.g., certified operators won't be added to the redhat catalog)
- Generates a complete `ImageSetConfiguration` with `apiVersion: mirror.openshift.io/v2alpha1`

### Usage

```bash
./scripts/generate-imageset-config.sh <values-files> [options]
```

### Examples

```bash
# Generate for single environment (auto-resolves all dependencies)
./scripts/generate-imageset-config.sh autoshift/values/clustersets/hub.yaml

# Operators only (skip OpenShift platform)
./scripts/generate-imageset-config.sh autoshift/values/clustersets/hub.yaml --operators-only

# Multiple environments (merges channels)
./scripts/generate-imageset-config.sh autoshift/values/clustersets/hub.yaml,autoshift/values/clustersets/sbx.yaml

# Custom output file
./scripts/generate-imageset-config.sh autoshift/values/clustersets/hub.yaml --output my-imageset.yaml

# Release imageset: every operator in the label contract, enabled or not
./scripts/generate-imageset-config.sh "$(find autoshift/values -name '_example*.yaml' | paste -sd, -)" --all-operators --include-autoshift-charts

# Use pre-generated dependencies (for Windows or offline use)
./scripts/generate-imageset-config.sh autoshift/values/clustersets/hub.yaml --dependencies-file scripts/operator-dependencies.json
```

### Features

- **Automatic Dependency Resolution**: Recursively discovers operator dependencies from the Red Hat operator catalog. For example, `odf-operator` automatically includes `odf-dependencies`, which in turn includes `ocs-operator`, `mcg-operator`, etc.

- **Default Channel Inclusion**: oc-mirror requires the default channel for each operator package. The script looks up `defaultChannel` in the catalog cache, reading every non-bundle file, so it finds a package laid out as `package.json`, `catalog.json`, `catalog.yaml` or split YAML files.
- **multicluster engine channel**: the script mirrors `multicluster-engine` on the channel that matches `acm-channel`, not on its catalog default: `release-2.17` mirrors `stable-2.17`, and `release-2.16` mirrors `stable-2.11`.

- **Cross-Catalog Deduplication**: Dependencies that belong to a different catalog (e.g., certified-operators) are not duplicated into the redhat-operators section.

- **Channel Merging**: When using multiple values files with different channels for the same operator, all channels are included.

- **Pull Secret Auto-Detection**: Automatically finds `pull-secret.json` or `pull-secret.txt` in the repo root. Can also be set via the `REGISTRY_AUTH_FILE` environment variable.

### Version pins

Without a version range, oc-mirror copies only the head of each channel. A cluster that pins an
operator to an older CSV then has nothing to install from the mirror. The generator reads the same
pins the operator policies install:

- `config.<operator>.versions`, the allowed CSVs, together with `config.<operator>.startingCSV`
- otherwise the `<operator>-version` label

`<operator>` is the label base, as in `<operator>-subscription-name`. As in the policies, a
`config.<operator>.versions` list overrides the label in the same clusterset or cluster entry.

Each pinned channel gets `minVersion`, the lowest version pinned in that channel across every values
file given, read from the bundle in the catalog. No `maxVersion` is set, so oc-mirror copies every
bundle from that version to the channel head: the pinned CSVs, the upgrades between them, and the head
that clusters tracking the channel install. A channel nothing pins is unchanged.

```yaml
    - name: quay-operator
      defaultChannel: stable-3.18
      channels:
      - name: stable-3.18
        minVersion: 3.18.0  # pinned: quay-operator.v3.18.0, quay-operator.v3.18.1; the channel head is kept
```

A pinned CSV that the requested channels do not carry fails generation, because no Subscription could
install it. With `--all-operators` it is a warning and the pin is left out, as a package missing from
the catalog is: the pins in the `_example*.yaml` files are examples and must not block a release. The
release imageset still honors the ones that resolve, so the example values install as written.

When the catalog is not cached, as with `--dependencies-file`, the version is read from the CSV name
and applied to every requested channel, with a warning that it was not checked.

### Gateway API operator

On OpenShift 4.19 and later the cluster ingress operator provides the Gateway API with OpenShift
Service Mesh 3 (`servicemeshoperator3`). The `GATEWAY_API_OPERATOR_VERSION` variable of its deployment
in the release payload names one CSV: `servicemeshoperator3.v3.3.1` on OpenShift 4.22.18, while the
head of the `stable` channel is 3.4 or later. Earlier releases installed that CSV through OLM. On
4.22.18 the ingress operator no longer does (Red Hat solution 7143483): it runs `istiod` itself
(Deployment `openshift-ingress/istiod-openshift-gateway`, Istio 1.28.5 from its `ISTIO_VERSION`), using
the `istio-pilot` image that the CSV lists as `images_v1_28_5_istiod`. That image is not in the release
payload, and that bundle is the only one in `redhat-operator-index` that carries it. No values file
asks for the CSV and no operator declares it as a dependency, so without this step the mirror has no
`istiod` and no Gateway. Red Hat Connectivity Link, Red Hat OpenShift AI
Models-as-a-Service, and anything else built on the Gateway API then fail disconnected.

The generator adds it when an operator in `GATEWAY_API_CONSUMERS` is mirrored (`rhcl-operator` and
`rhods-operator`; add a package there when another needs the Gateway API), or always with
`--all-operators`. It reads the CSV from the release payload of each mirrored OpenShift release: the
`--min-version` and `--max-version` ends when set, otherwise the X.Y.Z OpenShift version. This needs `oc`
and access to `quay.io`, and the result is cached under `.cache/catalog-cache/gateway-api-operator/`.

```yaml
    - name: servicemeshoperator3
      defaultChannel: stable
      channels:
      - name: stable
        minVersion: 3.3.1  # pinned: servicemeshoperator3.v3.3.1 (Gateway API on OpenShift 4.22.18)
        maxVersion: 3.3.1
```

When nothing else asks for that channel, the range runs from the lowest to the highest CSV those
releases name and stops there. When a values file enables `servicemesh3operator` on the same channel,
the package is listed once and the CSV becomes one more pin, so the channel head is kept. A different
channel from the values file is kept beside it.

`--gateway-api-version` sets the CSV (`servicemeshoperator3.v3.3.1` or `3.3.1`) instead of reading the
payload, and `--gateway-api-version none` leaves it out. The CSV cannot be determined when the
OpenShift version is X.Y or the payload cannot be read. The generator then warns, mirrors the channel
head, and writes a comment saying so into the imageset.

On releases where the ingress operator still installs the CSV through OLM, it subscribes from the
`CatalogSource` that `GATEWAY_API_OPERATOR_CATALOG` names, `redhat-operators`, so a disconnected cluster
must serve the mirrored Red Hat catalog under that name. On 4.22.18 it creates no Subscription, and the
catalog name does not matter; only the `istiod` image has to be in the mirror.

### Requirements

- `oc` CLI installed (for catalog extraction)
- `jq` installed (for JSON parsing)
- `yq` v4, the Go implementation (for reading version pins and the release payload)
- Pull secret in the repo root (`pull-secret.json` or `pull-secret.txt`) or `REGISTRY_AUTH_FILE` env var
- Operators must have `{operator}-subscription-name` labels in values files

See [Developer Guide](../docs/developer-guide.md#autoshift-scripts-and-label-requirements).

---

## 🔄 update-operator-channels.sh

Update operator channels to latest versions from the Red Hat operator catalog.

### Usage

```bash
./scripts/update-operator-channels.sh [options]
```

### Examples

```bash
# Dry run — pull secret auto-detected from repo root
./scripts/update-operator-channels.sh --dry-run

# Explicit pull secret
./scripts/update-operator-channels.sh --pull-secret pull-secret.json --dry-run

# Apply updates
./scripts/update-operator-channels.sh

# Check only (exit 1 if updates available, for CI)
./scripts/update-operator-channels.sh --check
```

### Features

- **Version-aware comparisons**: Only suggests upgrades, never downgrades. If your values file has a newer channel than the catalog, it shows "keeping current channel".
- **Auto-discovery**: Finds all operators from `{operator}-subscription-name` labels in values files.
- **Multi-format catalog support**: Reads channels from `catalog.json`, `catalog.yaml`, standalone channel files (`stable-3.16.json`, `channel.json`), and `channels/` subdirectories.
- **Pull secret auto-detection**: Finds `pull-secret.json` or `pull-secret.txt` in the repo root automatically.

### Requirements

- `oc` CLI installed
- `jq` installed
- Pull secret in the repo root (`pull-secret.json` or `pull-secret.txt`), `--pull-secret PATH`, or `REGISTRY_AUTH_FILE` env var

---

## 🧪 dev-checks.sh

Run development quality checks. Gracefully skips tools that aren't installed.

### Usage

```bash
./scripts/dev-checks.sh
```

### Checks Performed

- **shellcheck**: Lint shell scripts
- **kubeconform**: Validate Kubernetes manifests
- **helm lint**: Validate Helm charts

### Requirements (Optional)

```bash
brew install shellcheck kubeconform
```

---

## 🔗 sync-bootstrap-values.sh

Sync bootstrap chart values from policy chart values to ensure consistency.

### Usage

```bash
./scripts/sync-bootstrap-values.sh
```

Or via Makefile:

```bash
make sync-values
```

---

## 📦 create-quay-repos.sh

Create Quay.io repositories for all AutoShift Helm charts.

### Usage

```bash
./scripts/create-quay-repos.sh <quay-token> [organization]
```

### Example

```bash
./scripts/create-quay-repos.sh mytoken autoshift
```

---

## 🚀 deploy-oci.sh

Deploy AutoShift from OCI registry with pre-built configurations.

### Usage

```bash
./scripts/deploy-oci.sh --version <version> [options]
```

### Examples

```bash
# Deploy hub configuration
./scripts/deploy-oci.sh --version 1.0.0

# Deploy with OCI policies
./scripts/deploy-oci.sh --version 1.0.0 --oci-policies

# Dry run
./scripts/deploy-oci.sh --version 1.0.0 --dry-run
```

---

## 📋 generate-bootstrap-installer.sh

Generate installation artifacts for OCI releases.

### Usage

```bash
./scripts/generate-bootstrap-installer.sh <version> <registry> <namespace> <output-dir>
```

Used internally by `make release`.

---

## 🔍 get-operator-dependencies.sh

Extract operator dependencies from the Red Hat operator catalog. This script is automatically called by `generate-imageset-config.sh`, but can also be used standalone.

### How It Works

1. Extracts the operator catalog index image to a local cache (`.cache/catalog-cache/`)
2. Parses bundle metadata to find `olm.package.required` dependencies
3. Recursively resolves transitive dependencies
4. Merges in "known dependencies" from `known-dependencies.json` for operators that don't declare dependencies in the catalog (e.g., `odf-operator` → `odf-dependencies`)
5. Auto-detects catalog version from `openshift-version` in your values files

### Usage

```bash
./scripts/get-operator-dependencies.sh [options]
```

### Options

- `--catalog CATALOG`: Catalog image (overrides auto-detection from `openshift-version`)
- `--operators PKG1,PKG2`: Comma-separated list of operators to check
- `--all`: Show all operators with dependencies
- `--no-recursive`: Disable recursive resolution (recursive is default)
- `--json`: Output in JSON format
- `--cache-dir DIR`: Directory to cache extracted catalog
- `--pull-secret FILE`: Path to pull secret file (default: auto-detect from repo root)

### Examples

```bash
# Check specific operators (pull secret auto-detected, catalog version auto-detected)
./scripts/get-operator-dependencies.sh --operators odf-operator --json

# Check multiple operators
./scripts/get-operator-dependencies.sh --operators devspaces,odf-operator,rhacs-operator

# Show all operators with dependencies
./scripts/get-operator-dependencies.sh --all --json

# Use specific catalog version with explicit pull secret
./scripts/get-operator-dependencies.sh --catalog registry.redhat.io/redhat/redhat-operator-index:v4.17 --operators odf-operator --pull-secret pull-secret.json
```

### Known Dependencies

The file `scripts/known-dependencies.json` contains manual dependencies for operators that don't declare them in the catalog. Currently:

```json
{
  "odf-operator": ["odf-dependencies"],
  "advanced-cluster-management": ["multicluster-engine"]
}
```

The script will recursively resolve these from the catalog to get the full dependency tree.

---

## 🖥️ Platform Compatibility

### Self-Contained — No External Dependencies

The catalog and imageset scripts (`generate-imageset-config.sh`, `get-operator-dependencies.sh`, `update-operator-channels.sh`) keep temporary files inside the repo under `.tmp/` (gitignored). `pg-render.sh` and `render-policygen-charts.sh` use `mktemp -d`, and `install-release-toolchain.sh` unpacks into `/tmp`.

### Pull Secret Handling

`get-operator-dependencies.sh` looks for a Red Hat registry pull secret in this order:

1. `--pull-secret <path>` flag (explicit)
2. `pull-secret.json` or `pull-secret.txt` in the repo root (auto-detected)
3. `REGISTRY_AUTH_FILE` environment variable
4. `~/.docker/config.json`, then the `podman login` file (`$XDG_RUNTIME_DIR/containers/auth.json` or `~/.config/containers/auth.json`)

`update-operator-channels.sh` supports only the first two. `generate-imageset-config.sh` has no `--pull-secret` flag. It extracts the catalog through `get-operator-dependencies.sh`, so the file in the repo root takes precedence over `REGISTRY_AUTH_FILE` there. To use another credential, move that file away, or run `get-operator-dependencies.sh --pull-secret` yourself and pass its output with `--dependencies-file`.

Place your pull secret in the repo root as `pull-secret.json` and all three scripts will find it automatically. The file is gitignored.

### Windows (Git Bash)

Scripts that use `oc image extract` (catalog extraction) require symlink support, which Windows restricts by default. These scripts detect Git Bash and test for symlink capability before running:

- If **Developer Mode** is enabled (Settings > System > For developers), symlinks work and scripts run normally.
- If symlinks are not available, the script exits with instructions to either enable Developer Mode or run on Mac/Linux/WSL2.

For `generate-imageset-config.sh` on Windows without symlink support, use the `--dependencies-file` flag with a `scripts/operator-dependencies.json` generated on Mac, Linux or WSL2. Name the operators that your values files enable. Do not use `--all`, because the imageset includes every operator the file lists, and the file then omits dependencies that have none of their own:

```bash
./scripts/get-operator-dependencies.sh --operators odf-operator,quay-operator --json > scripts/operator-dependencies.json
```

Then pass the file:

```bash
./scripts/generate-imageset-config.sh autoshift/values/clustersets/hub.yaml --dependencies-file scripts/operator-dependencies.json
```

### Catalog Version Auto-Detection

Scripts that extract the operator catalog auto-detect the catalog version from the `openshift-version` label in your clusterset values files (e.g., `openshift-version: '4.20.29'` resolves to `v4.20`). Use `--catalog` to override.

---

## 📚 See Also

- [AutoShift Developer Guide](../docs/developer-guide.md)
- [oc-mirror Documentation](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/disconnected_environments-oc_mirror_v2_about)
