# Kind end-to-end tests

`make test` renders and resolves every policy, but nothing in CI applies a policy to a cluster. These
tests do. A kind cluster runs Operator Lifecycle Manager (OLM) and the Open Cluster Management
governance policy framework, the upstream project that Red Hat Advanced Cluster Management is built
on. The cluster is its own hub and its own managed cluster, `local-cluster`, the same shape as a
self-managed AutoShift hub.

The `Kind e2e` workflow (`.github/workflows/kind-e2e.yaml`) runs the profiles a pull request needs,
each on a fresh cluster, and all of them weekly.

## How the values files fit in

A real hub gets its labels and configuration from one place: the values files the top-level
`autoshift` chart is installed with. These tests use the same path, with nothing set by hand on the
cluster.

1. The runner renders the top-level chart with `autoshift/values/global.yaml`, then
   `tests/kind/values/kind-hub.yaml`, then one profile, in that order. Helm merges them the way an
   Argo CD Application merges `valueFiles`, so a profile overrides the base and the base overrides
   `global.yaml`.
2. From that render it reads what each Argo CD Application would hand its chart: the `valuesObject`
   of the `cluster-labels` and `cluster-config-maps` Applications, the `valuesObject` the
   ApplicationSet gives every Helm policy, and the PolicyGenerator plugin environment
   (`POLICY_NAMESPACE`, `REMEDIATION` and the rest).
3. It applies `policy-foundation`, `cluster-labels` and `cluster-config-maps` with those values. The
   real `cluster-labels` policy stamps the `autoshift.io/*` labels on `local-cluster`, and the real
   `cluster-config-maps` policy writes `local-cluster.rendered-config`.
4. It renders the profile's policies with `scripts/pg-render.sh` and the same plugin environment, and
   applies them. Their placements select `local-cluster` by its labels, and their hub templates read
   those labels and the rendered config, as on a real hub.

The one step done by hand is putting `local-cluster` in its clusterset, which the installer does on a
real hub. The clusterset is the first key under `hubClusterSets` in the render, `kind` by default.

Argo CD itself is not installed. The render reproduces what the ApplicationSet would sync, and
`TestAutoShiftChart_ValuesProfiles` already covers the chart's own templates.

## Profiles

A profile in `profiles/` is an ordinary AutoShift values file plus a `kindTest` block, which the chart
ignores. Anything you can write in a clusterset or cluster values file works in a profile:
`hubClusterSets.kind.labels`, `hubClusterSets.kind.config`, `clusters.local-cluster`, and global keys
such as `autoshift.dryRun`.

```yaml
hubClusterSets:
  kind:
    labels:
      cloudnative-pg: 'true'
      cloudnative-pg-source: operatorhubio-catalog
      cloudnative-pg-source-namespace: openshift-marketplace

kindTest:
  description: One line for the job summary
  catalog: community          # community (default) or redhat
  policies:                   # policy directory names under policies/<tier>/
    - cloudnative-pg
  paths:                      # optional: more path prefixes that select this profile
    - components/operator-install/
  manifests:                  # optional: files under tests/kind/ applied before the policies
    - stubs/example.yaml
  expect:
    compliant:                # root policies that must report Compliant
      - policy-cloudnative-pg-operator-install
    nonCompliant: []          # root policies that must report NonCompliant
  checks:                     # kubectl jsonpath assertions, retried until the timeout
    - name: The pinned operator version installs and succeeds
      resource: clusterserviceversions.operators.coreos.com/cloudnative-pg.v1.31.0
      namespace: openshift-operators     # ${POLICY_NAMESPACE} expands to policies-autoshift
      jsonpath: '{.status.phase}'
      equals: Succeeded                   # or contains: / matches: (a bash regex)
  timeout: 900                # seconds for the whole verify step (default 600)
```

### Catalogs

`openshift-marketplace` is the cluster's global catalog namespace, as on OpenShift, so a policy's
default `-source-namespace` resolves unchanged.

- **community:** OLM's `operatorhubio-catalog`. Set `<component>-source: operatorhubio-catalog` and
  check the package and channel names there, which can differ from Red Hat's.
- **redhat:** `redhat-operators` and `certified-operators`, built from the index for the OpenShift
  minor in `versions.yaml`. These need the `PULL_SECRET` repository secret, a registry.redhat.io
  pull secret, which the runner gives to the catalog pods and to the kubelet. A pull request from a
  fork gets no secrets, so these profiles are skipped there with a warning.

## Which profiles a pull request runs

`run.sh select <base>` decides from the changed files:

- A change under `tests/kind/`, `autoshift/`, `components/`, `scripts/pg-render.sh`, this workflow,
  or the `cluster-labels`, `cluster-config-maps` and `policy-foundation` policies runs every profile.
- A change under `policies/<tier>/<name>/` runs each profile that lists `<name>` in
  `kindTest.policies`, and a change under a profile's `kindTest.paths` runs that profile.
- A changed policy that no profile lists is named in the job summary and does not fail the job, so a
  new policy does not need a profile to merge.

## Running it locally

Needs Docker, Go, Helm, kubectl, `jq` and mikefarah's `yq` v4.

```bash
make install-policy-generator
tests/kind/run.sh tools                 # kind and clusteradm into .kind-e2e/bin
export PATH="$PWD/.kind-e2e/bin:$PATH"
tests/kind/run.sh run cloudnative-pg    # cluster, catalogs, deploy, verify
tests/kind/run.sh render cloudnative-pg # only render, into .kind-e2e/render/, no cluster
tests/kind/run.sh diagnose              # dump policies, OLM objects, events and controller logs
tests/kind/run.sh delete
```

`cluster` reuses an existing cluster of the same name. Use a fresh cluster for each profile when the
result matters: labels and config maps left by an earlier profile stay on the cluster.

## Operator survey

The profiles cover a few operators by hand. The survey measures all of them: the `Kind operator
survey` workflow (`.github/workflows/kind-survey.yaml`) installs every operator-install policy, each
on its own kind cluster, from the Red Hat catalogs, and reports how far each one gets. It runs when
the survey itself changes, monthly, and on demand. It never fails on an operator's result, so a red
job means the harness broke.

`survey.sh` finds every `components/operator-install` chart a policy renders and generates a profile
for it. The profile sets each `autoshift.io` label the install kustomization reads, at its value in
`autoshift/values/clustersets/_example.yaml`, plus the labels the install policy's placement
requires. It then deploys the whole policy directory through `run.sh deploy` and reads the result
from Operator Lifecycle Manager directly, so a result holds even when an operator breaks the policy
controllers.

| Result | Meaning |
|---|---|
| `installed` | The CSV reached `Succeeded` and the `install-operator-<name>` OperatorPolicy is Compliant |
| `installed-policy-noncompliant` | The CSV succeeded but the OperatorPolicy is not Compliant |
| `operator-not-ready` | The CSV exists but its pods do not become ready. The detail names the container and its reason |
| `csv-failed` | The CSV stayed `Failed` for three minutes |
| `not-resolved` | A Subscription exists but Operator Lifecycle Manager did not resolve it to a CSV |
| `no-subscription` | The OperatorPolicy created no Subscription, for example when the policy did not place |
| `deploy-failed` | Rendering or applying the policy failed |
| `harness-error` | The cluster or catalog step failed, so the component has no result |

The job summary holds the table. The `survey-report` artifact holds the same results as JSON, and
each `survey-<name>` artifact holds that component's profile, deploy log and diagnostics. An operator
that installs is a candidate for a profile; the detail on one that does not usually names the
OpenShift API it needs.

To survey one component locally, after `cluster` and `catalogs` with `PULL_SECRET` set:

```bash
tests/kind/survey.sh targets              # every component, as JSON
tests/kind/survey.sh profile acm          # only write the generated profile
tests/kind/survey.sh run acm              # deploy, wait, write .kind-e2e/survey/acm/result.json
tests/kind/survey.sh report .kind-e2e/survey
```

## What these tests cannot show

- **OpenShift APIs:** Routes, SecurityContextConstraints, MachineConfigs, ClusterVersion and the
  other `config.openshift.io` objects do not exist on kind, so a policy that manages them cannot
  reach Compliant here.
- **Red Hat Advanced Cluster Management itself:** the policy framework is the upstream release in
  `versions.env`. A pass is a strong signal, not proof of ACM behavior.
- **Fleet topology:** one cluster, no managed hubs and no spokes on other clusters.
- **Argo CD:** sync waves, the PolicyGenerator sidecar and pruning are not exercised.
