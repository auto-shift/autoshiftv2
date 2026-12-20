# Plan: AutoShift end-to-end tests on MINC

Working notes for branch `ci/kind-e2e-tests` (draft PR auto-shift/autoshiftv2#474). Delete this
file before the pull request merges.

## Decisions

- **MINC only.** The tests run on MicroShift in a container ([minc-org/minc](https://github.com/minc-org/minc)),
  not kind. No second cluster type, no fallback.
- **The hub is Red Hat Advanced Cluster Management**, installed by AutoShift's own bootstrap charts
  (`advanced-cluster-management/`, then `openshift-gitops/`), exactly as in `docs/quickstart.md`.
  The upstream Open Cluster Management install (clusteradm) is gone.
- **The pull secret is required.** ACM comes from `registry.redhat.io`. Pull requests from forks get
  no secrets, so the workflows must skip there with a warning, not fail.
- **Renaming is a separate change.** `tests/kind/`, `KIND_WORK_DIR`, `.kind-e2e/`, the `kind`
  clusterset and the `kind-e2e-*` labels keep their names for now.
- **The bootstrap charts install the pinned versions.** The GitOps survey went NonCompliant: the
  bootstrap chart installed the newest `gitops-1.22` (v1.22.7, no `startingCSV`) before the policy
  set `startingCSV: v1.22.6`, and OLM never downgrades. Both bootstrap charts now take
  `startingCSV` (versions.yaml locations on `acm-version` and `gitops-version`), make the
  Subscription Manual while it is set, and run an `approve-install-plan` hook that approves only the
  pinned CSV's InstallPlan. The survey keeps the `_example.yaml` pins. (An unpinned survey run
  installed GitOps v1.22.7 and ACM v5.0.1 cleanly.) Separate change from the harness, same branch
  for now: `advanced-cluster-management/`, `openshift-gitops/`, `policies/stable/openshift-gitops/values.yaml`,
  `versions.yaml`, `docs/quickstart.md`.
- Later: switch from applying rendered policies directly to the real entrypoint (the `autoshift`
  Argo CD Application from an in-cluster git server), and add values folders per test type with
  per-scenario compliance baselines.

## Design: test groups (agreed direction, not built yet)

Goal: test every policy folder that can run on MicroShift, on a hub and a spoke; hub of hubs is out
of scope for this pass (it needs more memory than a GitHub runner has).

- **A group is a values folder in the top-level chart**, the same files developers already write:
  `autoshift/values/e2e/<group>/clustersets/hub.yaml` (a `hubClusterSets` entry, for the hub) and
  optionally `.../managed.yaml` (a `managedClusterSets` entry, for the spoke). A group deploys the
  way the quick start does: `global.yaml` plus every file in the group folder. No new format.
- **Adding a policy to the tests means enabling its labels in a group file**, exactly as a user
  would. Nothing else to register: the runner reads which `autoshift.io/<component>` labels each
  group enables, so a change to `policies/<tier>/<name>/` selects the groups that enable `<name>`.
- **`e2e/base/`** always runs: policy-foundation, cluster-labels, cluster-config-maps, and the ACM
  and GitOps policies taking over the bootstrap installs.
- **Expected results** sit in the group's values file, in a block the chart ignores (as
  `kindTest:` does today): the compliance each policy should reach on MicroShift, and any checks.
- **Untestable policies** (MachineConfigs, bare metal, GPUs, storage) are listed with a reason in
  one file, `autoshift/values/e2e/untestable.yaml`. A policy in neither a group nor that list is
  reported as uncovered and, once the groups exist, fails the check.
- **Deploy through the real entrypoint**: the `autoshift` Argo CD Application from an in-cluster git
  server, with the group's files as `valueFiles`, instead of run.sh applying rendered policies.
- **Every group runs the full cycle**: deploy, verify, then `run.sh uninstall` sets each operator
  label to `uninstall` and waits for the teardown policies (`operands-gone`, `remove-operator`).
  That tests every policy's teardown, and leaves the hub clean, so groups can run one after another
  on one hub instead of a fresh hub each. Built for profiles already; needs the teardown rollout
  (branch `feat/operator-uninstall-rollout`) merged for most policies to have something to remove.
- **Group size** is set by memory: the trimmed hub requests about 10 GB of a 16 GB runner, so a
  group's operators share about 5 GB. A full survey on MINC seeds the groups and their expected results.
- The hand-written profiles in tests/kind/profiles/ become groups; tests/kind/ keeps only the
  harness (run.sh, the OpenShift pieces, versions.env).

## Why each piece exists

MINC already provides OpenShift's OLM, security context constraints, service-ca, the router and
Routes, at the Kubernetes release OpenShift 4.22 runs (1.35). Everything below is what ACM and
GitOps needed on top of that, each found by a failure on the running cluster.

| Piece | Where | Why |
|---|---|---|
| `config.openshift.io` CRDs and singletons (`ClusterVersion`, `Infrastructure`, `APIServer`, `Image`, `Ingress`, `DNS`, `Network`, `Proxy`, `OAuth`, `Console`, `FeatureGate`) | `install_openshift_apis`, `openshift/config.yaml` | multiclusterhub-operator waits for `ClusterVersion` and the APIServer TLS profile; the hypershift operator fails without `images.config.openshift.io cluster` |
| `ClusterVersion` status with `capabilities.enabledCapabilities` including `Console` | `openshift/config-status.yaml` | ACM and the multicluster engine deploy their console components only when `Console` is listed; `acm-cli-downloads` is one of them, and the GitOps chart reads the PolicyGenerator image from it |
| `consoles.operator.openshift.io` CRD and `Console cluster` | `install_openshift_apis`, `config.yaml` | the multicluster engine registers its console plugin there once the console is enabled |
| `Console` config status `consoleURL` | `config-status.yaml` | the multicluster engine logs a failure every reconcile without it |
| `ConsoleCLIDownload oc-cli-downloads` | `config.yaml` | the hypershift add-on manager deploys `hcp-cli-download` only if a ConsoleCLIDownload exists, checked once at its start; the engine is not Available until it runs |
| Prometheus Operator CRDs (v0.91.0, what OKD 4.22 ships) | `install_monitoring_crds` | Red Hat bundles ship ServiceMonitors; OLM fails the InstallPlan on the first one (seen with GitOps) |
| OLM `packageserver` | `install_packageserver` | MicroShift's OLM omits it; ACM finds the multicluster engine's catalog through the PackageManifest API |
| Pull secret in CRI-O (`/etc/crio/openshift-pull-secret`) and the catalogs' secret | `install_catalogs` | every Red Hat image |
| `--set image=quay.io/openshift/origin-cli:<minor>` on both bootstrap charts | `bootstrap` | the charts read `oc` from the `openshift/cli` ImageStream, which MicroShift does not serve |
| Red Hat ISV Container Signing Key added to the node's `policy.json` for registry.redhat.io | `trust_isv_key` | MicroShift trusts only the RPM release keys; the certified index is signed with the ISV key (fingerprint checked against access.redhat.com/security/team/key), so its pull failed `SignatureValidationFailed` |
| CRI-O drop-in `pull_progress_timeout = "2m"`, then a CRI-O restart | `create_minc` | MicroShift sets none; one stalled registry.redhat.io pull left the registration controller in `ContainerCreating` for 38 minutes and the hub never finished |
| `podman update --pids-limit 16384 microshift` | `create_minc` | Podman's default of 2048 processes; the GitOps operator crashed with `pthread_create failed` |

Findings on the operators themselves, checked against the certified indexes:

- `gitlab`: the example pinned `gitlab-operator-kubernetes.v3.6.3`, pruned from the certified
  `stable` channel, which now holds 3.6.5 and 3.7.0. Bumped to 3.7.0, with the CSV stub. 3.7.0 names
  a chart version in `alm-examples` again (10.7.0); 3.6.4 and 3.6.5 leave it empty.
- `jfrog`: `openshiftartifactoryha-operator` is in the v4.20 and v4.21 certified indexes but not
  v4.22. Not a policy bug. List it in `untestable.yaml` for 4.22 until JFrog publishes there.
- `connectivity-link`: the install waits on the `openshift-default` GatewayClass being Accepted,
  which needs the OpenShift ingress operator. MicroShift has none: untestable on MINC.

## Where it stands

Verified by one fresh run from nothing (2026-12-19: `tools`, `delete`, `cluster`, profiles, survey):

- `run.sh cluster` in 757s: MINC up in 2 minutes, catalogs in 1, MultiClusterHub 5.0.1 Running 7
  minutes later, Argo CD `infra-gitops` Available 2 minutes after that. Whole run 31 minutes.
- `autoshift-values` PASS (9s), `cloudnative-pg-certified` PASS (39s). `cloudnative-pg`, run third
  after deleting the certified install, failed: the still-placed certified policy recreated the
  Subscription mid-delete and OLM refused it ("exists and is not referenced by a subscription").
  Rerun from a clean state it passed (39s, InstallPlan from `operatorhubio-catalog`). Locally, to
  chain two profiles that install the same operator, deploy the next profile first (its labels
  move the policy), then delete the Subscription and CSV. CI gives each profile its own cluster.
- A day 2 label change reaches the Subscription at once: switching `cloudnative-pg-source` on the
  running install moved the replicated policy, the OperatorPolicy and the Subscription within one
  15-second check.
- Memory at the end: Podman reports 12.7 GB for the container (cache included), the machine
  about 9 GB used of 16; 2426 processes.
- The pinned bootstrap: ACM installs `v5.0.1`, GitOps `v1.22.6` (its `v1.22.7` InstallPlan waits
  unapproved), the engine stays Automatic. The survey with the `_example.yaml` pins reports `gitops`
  and `acm` installed.
- The validation suite passes (`go test -tags integration` over `tools/`, what `make test` runs;
  `make` is not in the Podman machine), including `TestVersionPins`.
- Memory: about 9 GB used of 16 on the machine (Podman reports about 14 GB for the container,
  cache included).

Not verified:

- Vale: not installed here. Run `make verify` in the devcontainer. A manual check of the added
  prose found no em dashes, contractions or banned terms.
- Memory and time on a 16 GB GitHub runner; MINC's own CI never runs anything ACM-sized.
- The MINC 4.22 image is an early candidate build (`4.22.0-okd-scos.ec.10`), not GA.
- The workflows have not run with these changes.

## Remaining steps

1. Vale (`make verify` in the devcontainer).
2. Commit. The user asked for the git history to be fixed then: draft PR 474 is closed, and patch
   commit 87e1f204 has no `Signed-off-by` line. Ask how to shape the history (one signed-off
   commit, or sign off 87e1f204 and add this on top), whether the bootstrap-chart pin fix goes in
   its own commit or pull request (it changes user-facing charts), and whether to force-push
   `ci/kind-e2e-tests`. Commit with `-s` and the `Co-Authored-By` trailer.
3. Run both workflows on the pull request and check time and memory on the runner.
4. Before merge: delete this file.
5. Separate changes: the renaming; the `autoshift` Application entrypoint; values folders per test
   type; a spoke cluster (minc runs one cluster per host, so a second needs the MINC image run
   directly under another name and port, about 2 GB more); hub of hubs needs a 32 GB runner.
6. Possibly report the gitlab and jfrog pin findings.

## Local environment

- Podman machine on WSL (about 16 GB). Scripts run inside it with
  `podman machine ssh "bash /mnt/c/.../script.sh"`, because PowerShell mangles quotes passed to it.
- `~/kind-tools/env.sh` in the machine sets PATH (helm, kubectl, yq, jq as gojq, minc under
  `~/kind-tools/minc-dl/`), Go, the PolicyGenerator plugin, `KIND_WORK_DIR=~/kind-work` and `REPO`.
  For `run.sh tools`, `KIND_BIN` defaults to `.kind-e2e/bin`.
- The pull secret is `pull-secret.txt` at the repo root, gitignored. Use it only as
  `export PULL_SECRET="$(cat "$REPO/pull-secret.txt")"` inside the machine, and never print it.
- minc runs Podman through `sudo` itself (passwordless in the machine). Running it as root needed
  the user's explicit approval in this session.
- A MINC cluster with ACM and GitOps is still running (context `microshift`). The old kind node
  `autoshift-e2e-control-plane` is stopped and can be removed with `podman rm autoshift-e2e-control-plane`.
