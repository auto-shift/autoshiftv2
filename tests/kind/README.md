# Kind end-to-end tests

`make test` renders and resolves every policy, but nothing in CI applies a policy to a cluster. These
tests do, on MicroShift in a container ([MINC](https://github.com/minc-org/minc)): OpenShift's own
API server, Operator Lifecycle Manager (OLM), security context constraints, service CA and router in
one Podman container. `run.sh cluster` turns it into a real AutoShift hub with steps 2 and 3 of the
[quick start](../../docs/quickstart.md): Red Hat Advanced Cluster Management, then OpenShift GitOps,
from the `advanced-cluster-management` and `openshift-gitops` bootstrap charts. The cluster is its
own hub and its own managed cluster, `local-cluster`, the same shape as a self-managed AutoShift hub.

The `Kind e2e` workflow (`.github/workflows/kind-e2e.yaml`) runs the profiles a pull request needs,
each on a fresh cluster, and all of them weekly. The name predates MINC.

## The pull secret

The hub's images and the Red Hat catalogs come from registry.redhat.io, so every run needs the
`PULL_SECRET` repository secret. `run.sh cluster` gives it to CRI-O, which pulls every image on the
node, and to the catalog pods. A pull request from a fork gets no secrets, so the workflows run no
profile there and say so in a warning.

## What MicroShift lacks

MicroShift leaves out parts of OpenShift that Red Hat Advanced Cluster Management and OpenShift
GitOps need. `run.sh cluster` adds each one, and each was found by a failure on a running cluster:

| Piece | Why |
|---|---|
| The `config.openshift.io` CRDs and their `cluster` objects (`openshift/config.yaml`) | the MultiClusterHub operator waits for `ClusterVersion` and the API server TLS profile; the hypershift operator needs `images.config.openshift.io` |
| `ClusterVersion` status listing the `Console` capability (`openshift/config-status.yaml`) | Red Hat Advanced Cluster Management deploys its console components, `acm-cli-downloads` among them, only when the console is enabled, and the GitOps chart reads the PolicyGenerator image from `acm-cli-downloads` |
| The console operator config, a console URL and a `ConsoleCLIDownload` | the multicluster engine registers its console plugin, and the hypershift add-on deploys its CLI download only when another one exists; the engine is not Available until it does |
| The Prometheus Operator CRDs, no operator | Red Hat bundles ship ServiceMonitors, and OLM fails an install on the first one when the API is missing |
| OLM's `packageserver` | Red Hat Advanced Cluster Management finds the multicluster engine's catalog through the PackageManifest API |
| `--set image=quay.io/openshift/origin-cli:<minor>` on both bootstrap charts | the charts read `oc` from the `openshift/cli` ImageStream, which MicroShift does not serve |
| Red Hat's ISV Container Signing Key in the node's trusted keys (`openshift/RPM-GPG-KEY-redhat-isv-container`) | MicroShift checks registry.redhat.io signatures against the RPM release keys only, and the certified operator index is signed with the ISV key, so its pull fails with `Invalid GPG signature` |
| A CRI-O `pull_progress_timeout` of 2 minutes | MicroShift sets none, so one stalled connection to registry.redhat.io leaves a pod in `ContainerCreating` for good; with it the pull is canceled and retried |
| A process limit of 16384 on the container | Podman's default of 2048 is too low, and the GitOps operator crashes with `pthread_create failed` |

Nothing reconciles the OpenShift objects: `run.sh` writes them, status included, as the
cluster-version and console operators would.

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

Argo CD runs, with the PolicyGenerator sidecar, but the tests do not yet deploy the `autoshift`
Application through it. The render reproduces what the ApplicationSet would sync, and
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
  timeout: 900                # seconds for the verify step, and again for uninstall (default 600)
  uninstall: true             # optional: false skips the uninstall step
```

### Uninstall

After verify, `run.sh uninstall` redeploys the profile with each operator label set to `uninstall`
and waits for the teardown policies to report Compliant: `operands-gone`, then `remove-operator`. The
teardown is AutoShift's own, from `components/operator-uninstall`, so every profile also tests that
its operators come off cleanly, and the hub is left as it was for the next profile. A policy with no
teardown is skipped. See [removing an operator](../../docs/policy-behavior.md#removing-an-operator).

### Catalogs

`openshift-marketplace` is the cluster's global catalog namespace, as on OpenShift, so a policy's
default `-source-namespace` resolves unchanged. Every cluster has three catalogs:

- `redhat-operators` and `certified-operators`, built from the index for the OpenShift minor in
  `versions.yaml`. A policy's default source is one of these.
- `operatorhubio-catalog`, the community catalog. Set `<component>-source: operatorhubio-catalog`
  and check the package and channel names there, which can differ from Red Hat's.

## Which profiles a pull request runs

`run.sh select <base>` decides from the changed files:

- A change under `tests/kind/`, `autoshift/`, `components/`, `scripts/pg-render.sh`, this workflow,
  or the `cluster-labels`, `cluster-config-maps` and `policy-foundation` policies runs every profile.
- A change under `policies/<tier>/<name>/` runs each profile that lists `<name>` in
  `kindTest.policies`, and a change under a profile's `kindTest.paths` runs that profile.
- A changed policy that no profile lists is named in the job summary and does not fail the job, so a
  new policy does not need a profile to merge.

## Running it locally

Needs Linux (or a Podman machine), Podman with passwordless `sudo` (minc runs rootful Podman through
`sudo` itself), Go, Helm, kubectl, `jq` and mikefarah's `yq` v4. The hub uses about 10 GB of memory.

```bash
make install-policy-generator
tests/kind/run.sh tools                 # minc into .kind-e2e/bin
export PATH="$PWD/.kind-e2e/bin:$PATH"
export PULL_SECRET="$(cat pull-secret.txt)"   # a registry.redhat.io pull secret
tests/kind/run.sh run cloudnative-pg    # cluster, deploy, verify, uninstall
tests/kind/run.sh render cloudnative-pg # only render, into .kind-e2e/render/, no cluster
tests/kind/run.sh diagnose              # dump policies, OLM objects, events and controller logs
tests/kind/run.sh delete
```

`cluster` takes 20 to 30 minutes from nothing, most of it Red Hat Advanced Cluster Management. It
reuses a running MINC cluster, and every later step is safe to repeat. Use a fresh cluster for each
profile when the result matters: labels and config maps left by an earlier profile stay on the
cluster.

## Operator survey

The profiles cover a few operators by hand. The survey measures all of them: the `Kind operator
survey` workflow (`.github/workflows/kind-survey.yaml`) installs every operator-install policy, each
on its own MINC hub, from the Red Hat catalogs, and reports how far each one gets. It runs when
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

To survey one component locally, after `cluster` with `PULL_SECRET` set:

```bash
tests/kind/survey.sh targets              # every component, as JSON
tests/kind/survey.sh profile acm          # only write the generated profile
tests/kind/survey.sh run acm              # deploy, wait, write .kind-e2e/survey/acm/result.json
tests/kind/survey.sh report .kind-e2e/survey
```

## What these tests cannot show

- **OpenShift operators:** MicroShift serves Routes and SecurityContextConstraints, but nothing
  reconciles the `config.openshift.io` objects, and there are no MachineConfigs, nodes to tune,
  cluster monitoring or console. A policy that manages those cannot reach Compliant here.
- **Storage:** the cluster has no StorageClass, so an operator that needs a persistent volume does
  not become ready.
- **OpenShift release:** the MINC image is an OKD MicroShift build, and for 4.22 only an early
  candidate build so far (`MINC_IMAGE_TAG` in `versions.env`).
- **Fleet topology:** one cluster, no managed hubs and no spokes on other clusters.
- **Argo CD:** it runs, but sync waves, the PolicyGenerator sidecar and pruning are not exercised yet.
