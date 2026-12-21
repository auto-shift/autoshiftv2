# Kind end-to-end tests

`make test` renders and resolves every policy, but nothing in CI applies a policy to a cluster. These
tests do, on MicroShift in a container ([MINC](https://github.com/minc-org/minc)): OpenShift's own
API server, Operator Lifecycle Manager (OLM), security context constraints, service CA and router in
one Podman container. `run.sh cluster` turns it into a real AutoShift hub with steps 2 and 3 of the
[quick start](../../docs/quickstart.md): Red Hat Advanced Cluster Management, then OpenShift GitOps,
from the `advanced-cluster-management` and `openshift-gitops` bootstrap charts. The cluster is its
own hub and its own managed cluster, `local-cluster`, the same shape as a self-managed AutoShift hub.

The `Kind e2e` workflow (`.github/workflows/kind-e2e.yaml`) runs the groups a pull request needs,
each on a fresh cluster, and all of them weekly. The name predates MINC.

## The pull secret

The hub's images and the Red Hat catalogs come from registry.redhat.io, so every run needs the
`PULL_SECRET` repository secret. `run.sh cluster` gives it to CRI-O, which pulls every image on the
node, and to the catalog pods. A pull request from a fork gets no secrets, so the workflows run no
group there and say so in a warning.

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
| A `template.openshift.io/v1` Template CRD (`openshift/templates.yaml`) | OpenShift serves Templates from openshift-apiserver, and Red Hat OpenShift Dev Spaces will not start without the kind |
| `--set image=quay.io/openshift/origin-cli:<minor>` on both bootstrap charts | the charts read `oc` from the `openshift/cli` ImageStream, which MicroShift does not serve |
| Red Hat's ISV Container Signing Key in the node's trusted keys (`openshift/RPM-GPG-KEY-redhat-isv-container`) | MicroShift checks registry.redhat.io signatures against the RPM release keys only, and the certified operator index is signed with the ISV key, so its pull fails with `Invalid GPG signature` |
| A CRI-O `pull_progress_timeout` of 2 minutes | MicroShift sets none, so one stalled connection to registry.redhat.io leaves a pod in `ContainerCreating` for good; with it the pull is canceled and retried |
| A process limit of 16384 on the container | Podman's default of 2048 is too low, and the GitOps operator crashes with `pthread_create failed` |
| The `search`, `insights`, `submariner`, `volsync` and `observability` components off in the `MultiClusterHub`; `hive`, `hypershift`, `assisted-service`, `discovery` and the engine console off in the multicluster engine | with them the hub requests about 15 GB of a 16 GB node and an operator under test cannot schedule. Hive also stamps the wrong CA bundle on its admission APIService on MicroShift, which breaks API discovery and so every namespace deletion |

Nothing reconciles the OpenShift objects: `run.sh` writes them, status included, as the
cluster-version and console operators would.

## How the values files fit in

A real hub gets its labels and configuration from one place: the values files the top-level
`autoshift` chart is installed with, and its policies from git through OpenShift GitOps. These tests
take the same path, with nothing set by hand on the cluster.

1. `run.sh deploy` commits the checkout, uncommitted changes included, to a git server inside the
   cluster (`openshift/git-server.yaml`). Only files git would track go in, so no file that git
   ignores, `pull-secret.txt` among them, reaches the cluster.
2. It applies the `autoshift` Application from the [quick start](../../docs/quickstart.md), pointed
   at that commit, with `autoshift/values/global.yaml` and then the group folder's values files as
   `valueFiles`.
3. OpenShift GitOps installs the chart and syncs everything it generates: every policy, as on a real
   hub, the PolicyGenerator ones rendered in the repo-server through the PolicyGenerator plugin
   sidecar. `run.sh` waits until every Application reports `Synced` at that commit, so a render or
   sync error fails the run as itself.
4. The real `cluster-set-assignment` policy puts `local-cluster` in the clusterset that
   `clusters/local-cluster.yaml` names, the real `cluster-labels` policy stamps the `autoshift.io/*`
   labels on it, and the real `cluster-config-maps` policy writes `local-cluster.rendered-config`.
   The labels decide which policies place, and their hub templates read them, as on a real hub.

To deploy from another repository, such as the branch on GitHub, set `AUTOSHIFT_GIT_REPO` and
`AUTOSHIFT_GIT_REVISION` (a commit id). `run.sh render GROUP` renders a group's policies without a
cluster, into `.kind-e2e/render/`, the same way the validation suite does.

## Groups

A group is a folder in `autoshift/values/e2e/`, with the same layout as `autoshift/values/`, so it holds
exactly what a user writes:

```text
autoshift/values/e2e/<group>/
  global.yaml                  optional: global keys for this group, such as excludePolicies
  clustersets/hub.yaml         hubClusterSets.hub: the labels and config the group turns on
  clusters/local-cluster.yaml  config.clusterSet: hub, which puts the test hub in that clusterset
  test.yaml                    what the group expects; not a values file, the chart never sees it
```

`test.yaml` holds the expectations:

```yaml
description: One line for the job summary
spokes:                     # optional: managed clusters to start and import, named in clusters/
  - spoke1
manifests:                  # optional: files under tests/kind/ applied before the deploy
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
uninstall:
  skip: [lvm]               # optional: policies whose teardown cannot finish on MicroShift
timeout: 1800               # seconds for the verify step, and again for uninstall (default 600)
```

A group runs the policies whose label its clustersets turn on: the label named after the policy's
directory when a placement selects on one, otherwise the label its placements select on most. Every
other policy still deploys, as on a real hub, and does nothing until its label is set. `base` runs
the values checks and owns the policies that place on every hub: `policy-foundation`,
`cluster-labels`, `cluster-config-maps`, `cluster-set-assignment`, `openshift-dns` and
`openshift-gitops`.

To test a new policy, turn its labels on in the group it fits, or start a group folder for it, and
add its install policy to that group's `expect.compliant`. A group's operators share about 5 GB: the
hub itself requests about 10 GB of a 16 GB runner.

`_untestable.yaml` lists every policy no group runs, with the reason: MicroShift cannot run it, no
group has tried it yet, or its teardown cannot finish here.

### Spokes

A group that lists `spokes` gets a managed cluster for each, before its deploy: a second MicroShift
container from the hub's image, under its own name, hostname and API port, with the same OpenShift
APIs the hub gets. `run.sh` imports it as a user imports a cluster: a `ManagedCluster`, a
`KlusterletAddonConfig` that turns on the policy add-ons, and the import manifests Red Hat Advanced
Cluster Management generates, applied to the spoke. A `KlusterletConfig` points the spoke's agent
at the hub's address on the Podman network, which the hub's serving certificate names.

Nothing else is set by hand. The group's `clusters/<spoke>.yaml` names the spoke's clusterset in
`config.clusterSet`, `cluster-set-assignment` moves it there from `default`, and its labels and
config come from the clusterset and cluster files, as on a real fleet. The `spoke` group checks
exactly that, and that a policy placed on every cluster reports Compliant on both the spoke and
the hub. A spoke uses about 2 GB of memory, so a group with one stays light.

### Uninstall

After verify, `run.sh uninstall` sets each of the group's operator labels to `uninstall`, through
the `autoshift` Application's `valuesObject`, and waits for the teardown policies to report
Compliant: `operands-gone`, then `remove-operator`. The teardown is AutoShift's own, from
`components/operator-uninstall`, so every group also tests that its operators come off cleanly. A
policy with no teardown is skipped, and so is one under `uninstall.skip`. See
[removing an operator](../../docs/policy-behavior.md#removing-an-operator).

### Catalogs

`openshift-marketplace` is the cluster's global catalog namespace, as on OpenShift, so a policy's
default `-source-namespace` resolves unchanged. Every cluster has three catalogs:

- `redhat-operators` and `certified-operators`, built from the index for the OpenShift minor in
  `versions.yaml`. A policy's default source is one of these.
- `operatorhubio-catalog`, the community catalog. Set `<component>-source: operatorhubio-catalog`
  and check the package and channel names there, which can differ from Red Hat's.

## Which groups a pull request runs

`run.sh select <base>` decides from the changed files:

- A change under `tests/kind/`, `autoshift/` outside `values/e2e/`, `components/`,
  `scripts/pg-render.sh`, this workflow, or the `cluster-labels`, `cluster-config-maps` and
  `policy-foundation` policies runs every group.
- A change under `autoshift/values/e2e/<group>/` runs that group.
- A change under `policies/<tier>/<name>/` runs each group whose labels place `<name>`.
- A changed policy in no group is named in the job summary, with its reason when
  `_untestable.yaml` lists it, and does not fail the job.

## Running it locally

Needs Linux (or a Podman machine), Podman with passwordless `sudo` (minc runs rootful Podman through
`sudo` itself), Go, Helm, kubectl, `jq` and mikefarah's `yq` v4. The hub uses about 10 GB of memory.

```bash
make install-policy-generator
tests/kind/run.sh tools                 # minc into .kind-e2e/bin
export PATH="$PWD/.kind-e2e/bin:$PATH"
export PULL_SECRET="$(cat pull-secret.txt)"   # a registry.redhat.io pull secret
tests/kind/run.sh run developer         # cluster, deploy, verify, uninstall
tests/kind/run.sh render developer      # only render, into .kind-e2e/render/, no cluster
tests/kind/run.sh diagnose              # dump policies, OLM objects, events and controller logs
tests/kind/run.sh delete
```

`cluster` takes 20 to 30 minutes from nothing, most of it Red Hat Advanced Cluster Management. It
reuses a running MINC cluster, and every later step is safe to repeat. Use a fresh cluster for each
group when the result matters: what an earlier group installed without a teardown stays on the
cluster.

## Operator survey

The groups cover the operators that run here. The survey measures all of them, one at a time: the `Kind operator
survey` workflow (`.github/workflows/kind-survey.yaml`) installs every operator-install policy, each
on its own MINC hub, from the Red Hat catalogs, and reports how far each one gets. It runs when
the survey itself changes, monthly, and on demand. It never fails on an operator's result, so a red
job means the harness broke.

`survey.sh` finds every `components/operator-install` chart a policy renders and generates a group
folder for it. The group sets each `autoshift.io` label the install kustomization reads, at its value in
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
| `deploy-failed` | Installing the chart failed, or OpenShift GitOps did not sync the policy |
| `harness-error` | The cluster or catalog step failed, so the component has no result |

The job summary holds the table. The `survey-report` artifact holds the same results as JSON, and
each `survey-<name>` artifact holds that component's group folder, deploy log and diagnostics. An operator
that installs is a candidate for a group; the detail on one that does not usually names the
OpenShift API it needs.

To survey one component locally, after `cluster` with `PULL_SECRET` set:

```bash
tests/kind/survey.sh targets              # every component, as JSON
tests/kind/survey.sh profile acm          # only write the generated group folder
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
- **Argo CD:** each group deploys through it, but from a git server inside the cluster, not GitHub.
