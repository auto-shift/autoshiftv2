# AGENTS.md

Instructions for coding agents working in this repository. Applies to any agent; nothing here is
tool-specific. Keep this file under 200 lines. Detail belongs in `docs/`, linked from here.

## What AutoShift is

An Infrastructure-as-Code framework for configuring OpenShift clusters at scale. It deploys Red Hat
Advanced Cluster Management policies through OpenShift GitOps to run Day 2 configuration across a hub
and its managed clusters. Read [docs/architecture.md](docs/architecture.md) before structural changes.

## Repository layout

| Path | What it is |
|---|---|
| `autoshift/` | Top-level Helm chart. `templates/autoshift-app-set.yaml` is the ApplicationSet that deploys every policy. `values/global.yaml` is included first |
| `autoshift/values/clustersets/` | Per-clusterset profiles plus `_example.yaml`, the full label catalog |
| `autoshift/values/clusters/` | Per-cluster overrides plus `_example*.yaml` reference files |
| `policies/{stable,certified,community}/<name>/` | One policy per directory, auto-discovered |
| `components/eso-secret/` | Shared ExternalSecret emitter for component-owned secrets |
| `components/operator-install/`, `operator-uninstall/` | Shared operator install interface, and the teardown behind `autoshift.io/<component>: uninstall` ([removing an operator](docs/policy-behavior.md#removing-an-operator)) |
| `tools/` | Go module holding the policy validation suite |
| `versions.yaml` | Every pinned version, what it derives from, and each file that must agree. `TestVersionPins` enforces it |

`advanced-cluster-management/` and `openshift-gitops/` are bootstrap charts installed before
AutoShift itself. Which file to change for a task: [repository layout](docs/repository-layout.md).

Policies are discovered by a glob on a marker file: a directory with `kustomization.yaml` is
rendered by the PolicyGenerator plugin, one with `Chart.yaml` and no kustomization is rendered as
Helm. Adding a directory under `policies/<tier>/` is all that is required. Never register a policy
by hand anywhere. `excludePolicies` in values opts one out.

## Toolchain

Nothing below is vendored. A fresh clone can run none of the gates until these are present.

| Tool | Needed for | Get it |
|---|---|---|
| `helm`, `git`, `yq` | rendering, release tooling | `make validate` checks these three |
| `go` | the validation suite | version from `tools/go.mod`; needs `GOTOOLCHAIN=auto` to fetch it |
| kustomize + PolicyGenerator | rendering any PolicyGenerator policy | `make install-policy-generator`, stages both into `.tools/` |
| `gitleaks` | the pre-commit secret scan | the hook warns and continues when absent |
| `vale`, `zensical` | the prose and docs build gates | in the devcontainer, rules included; elsewhere run `vale sync` first, the rules are not in the repo |
| `oc` | anything against a live cluster | not needed to render or validate |

The devcontainer carries all of it, kustomize and PolicyGenerator included, and its
`postCreateCommand` points `core.hooksPath` at `.githooks`. Outside it, run
`make install-policy-generator` and set `core.hooksPath` yourself, or the pre-commit hook never
fires and PolicyGenerator policies fail to render.

Every pinned version lives in `versions.yaml`. When adding one, record it there and give it a
`# renovate:` annotation: a version inline in a `run:` step is frozen forever.

## Commands

```bash
make install-policy-generator   # one-time: kustomize + PolicyGenerator plugin into .tools/
make test                       # the validation suite, what CI's validate-policies job runs (under a minute)
make verify                     # make test + helm lint + prose lint + docs build
```

`make test` is the one command after changing `policies/`, `autoshift/values/` or `tools/`. It is
what CI's `validate-policies` job runs, and CI adds only `govulncheck` and, when the imageset
generator changes, `make test-imageset`; the pre-commit hook adds
gitleaks and helm lint. `make verify` adds helm lint on every chart, Vale and the docs build, which
report skipped outside the devcontainer.

- `helm template` release names must be 11 characters or fewer. The default `release-name` produces
  a 21-character policy namespace and trips the naming validator.
- The top-level chart is covered by `TestAutoShiftChart_ValuesProfiles`, the only thing that runs
  `autoshift/templates/_validate-*.tpl`. Rendering it by hand inspects output, it is not coverage.

## Non-negotiables

- **Labels live in values files only.** Never put an `autoshift.io/*` label directly on a
  ManagedCluster, and never tell a user to. The `cluster-labels` policy renders values into
  ConfigMaps and stamps them onto each cluster at runtime. See
  [docs/config-and-labels.md](docs/config-and-labels.md).
- **Every new `autoshift.io/<key>` must be declared** in `autoshift/values/clustersets/_example.yaml`
  or a `clusters/_example*.yaml`. The label contract check fails the build otherwise, and names the
  policy that consumed the undeclared label.
- **Never hard code policy counts** in documentation. Policies are added constantly. Write "policies",
  not a number.
- **No credentials in values files.** Reference a Secret created out of band through
  `configSecretRef`. Stub values in `tools/testdata/` must start with `fake` or `test-`, because
  `.gitleaks-builtin.toml` allows only visibly fake values there.
- **Keep the `evaluationInterval` block** on every ConfigurationPolicy, with both `compliant` and
  `noncompliant`. The default is `watch`, and the value must be a literal rather than a hub template.
- **New and changed policies must fail loudly when required input is missing**, rather than mask a
  required lookup with `| default dict` or render nothing: an empty `ConfigurationPolicy` reports
  Compliant. Most existing policies still mask it. [Failing on missing input](docs/policy-behavior.md#failing-on-missing-input).
- **Do not edit `tools/internal/resolver/e2e_test.go`** to make a policy pass. Fix the policy, or add
  a testdata stub.
- **Never run an SVG optimizer over `docs/diagrams/`.** It strips the editable source each
  `.drawio.svg` carries, and the loss is invisible until someone tries to edit.

## Authoring a policy

Scaffold first, then customize. Do not hand-write a policy directory.

```bash
./scripts/generate-operator-policy.sh <name> <package> --channel stable --namespace <ns>
./scripts/generate-policy.sh <name>          # non-operator configuration
```

Most policies are PolicyGenerator directories holding `policy-generator-config.yaml` (the policy
graph), `kustomization.yaml`, `placement.yaml` authored in full, a `manifests/` directory, a `test/`
directory of inform-only assertions, and a `README.md`. The annotated layout and the full
walkthrough are in the [developer guide](docs/developer-guide.md).

Four Helm holdouts remain and keep the older chart shape: `cluster-config-maps`, `cluster-labels`,
`openshift-gitops`, `policy-foundation`.

Conventions:

- Policy `policy-<component>-operator-install`, placement
  `placement-policy-<component>-operator-install`.
- Standard operator labels: `<component>`, `<component>-subscription-name`, `<component>-channel`,
  `<component>-source`, `<component>-source-namespace`, `<component>-version`.
- `${POLICY_NAMESPACE}`, `${REMEDIATION}`, `${EVAL_COMPLIANT}`, `${EVAL_NONCOMPLIANT}` and
  `${CLUSTER_SET_SUFFIX}` are substituted by the repo-server sidecar before `kustomize build` runs.
  They belong in `policy-generator-config.yaml` and `placement.yaml`, never in `manifests/`, whose
  hub templates contain `$vars` that substitution would clobber.
- An existence check or readiness assertion belongs in `test/` as its own inform policy, never
  bundled into an enforcing one. A root `remediationAction` overrides its children.
- New policy directories need a `README.md`.

## Hub templates

Hub templates (`{{hub ... hub}}`) resolve on the hub that placed the policy, which for a managed hub
is its parent hub; regular `{{ ... }}` resolve where the policy lands. Read the target's own
clusters, Routes, Secrets and live objects with regular templates, and never read a Secret with a
hub-template `lookup`: [where a hub template resolves](docs/developer-guide.md#where-a-hub-template-resolves).
Both kinds must be escaped inside a Helm chart:

```yaml
'{{ "{{hub" }} index .ManagedClusterLabels "autoshift.io/some-label" | default "value" {{ "hub}}" }}'
```

Three rules cause most of the breakage:

1. Inside a YAML block scalar, a `{{-` directive must sit at the **same indentation** as the content
   lines around it. A shallower indent trims past the newline into the previous line and produces
   invalid YAML.
2. Any expression producing multiple lines must be piped through `autoindent`. Plain `toYaml`
   outputs at column 0, which terminates the enclosing block scalar.
3. Blank lines inside a block scalar must carry spaces to the block's indentation, or Kubernetes
   re-serializes `|` as `>` and merges the lines. Inside `object-templates-raw` that padding instead
   forces the whole block into a quoted scalar and breaks hub resolution, so use a `#` line there.

Hub templates do not support Go comments; `{{hub /* ... */ hub}}` is a parse error. Use `{{/* */}}`
only in `object-templates-raw`, written as exactly `{{- /*` with one space.

With Red Hat Advanced Cluster Management installed, `oc` can resolve `machines`, `machinesets` and
`applications` to the wrong group and report nothing. Write the full names, such as
`applications.argoproj.io`, and keep the group in every `lookup`:
[short resource names](docs/developer-guide.md#short-resource-names-that-red-hat-advanced-cluster-management-shadows).

Full pitfalls: [developer guide](docs/developer-guide.md#hub-template-pitfalls). Read
[docs/policy-behavior.md](docs/policy-behavior.md), runtime behavior the suite cannot catch such as
`musthave` merge semantics and the Sprig function set, before overriding existing state.

## Validation suite

`make test` runs the end-to-end pipeline over every policy chart, the top-level chart against every
values profile, a mutation sweep proving those checks catch a deliberate defect, a check that no
`ConfigurationPolicy` applies nothing (one that does reports Compliant; no allowlist), policy-name
length, `versions.yaml` agreement, and the unit tests. Policy charts resolve against the primary hub
plus one profile per `autoshift/values/clusters/_example-cluster-install-*.yaml`.

**The suite renders only what the example values declare.** A branch gated on a key that no example
sets is never checked, so declare the key rather than commenting it out. A value the example cannot
hold at the same time, such as a second `*-db-mode`, needs a scenario: input values, a fake cluster and
expected output in `tools/testdata/scenarios/`, run end to end. Real bugs have hidden in both while every gate passed.

It validates rendering and resolution, not enforcement semantics, and cannot model policy
dependencies: every policy resolves regardless of `dependencies`, so a policy reading an object
another policy creates needs that object stubbed in `tools/testdata/`, as does any `fromSecret` or
`fromConfigMap` against a hub resource. It does not cover hub-of-hubs `managedHub` topology, and
`.github/label-lint-allowlist.yaml` exempts intentional label deviations. Full breakdown:
[developer guide](docs/developer-guide.md#what-the-suite-covers).

## Documentation

`README.md`, `AGENTS.md`, `CLAUDE.md`, `CONTRIBUTING.md`, `docs/` and every `policies/*/*/*.md` are
linted with Red Hat's Vale style, and the build fails on error-level findings. `make verify` runs the
same scope as CI. Read [docs/documentation-style.md](docs/documentation-style.md) first. The rules
that catch people most often: full `Red Hat` product names, no em dashes, no contractions, and the
banned-term list, which includes `IPI`, `hardcoded`, `vs`, and `a number of`.

Never run a scripted find and replace over prose without matching whole terms, excluding code
blocks, and reading the diff. It has corrupted this documentation set repeatedly.

Diagram authoring, including the house style and palette: [docs/diagrams/README.md](docs/diagrams/README.md).

## Where to look next

Beyond the pages linked earlier: [quick start](docs/quickstart.md) to install,
[values reference](docs/values-reference.md) for every label, [hub-of-hubs](docs/hub-of-hubs.md) for
stacked topology, [cluster install](docs/cluster-install.md) for provisioning,
[releases](docs/releases.md) for OCI mode, and [CONTRIBUTING.md](CONTRIBUTING.md) for sign-off and
pull request rules.
