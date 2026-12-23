# openshift-gitops (policy)

**This policy is a plain Helm chart, not a PolicyGenerator policy, on purpose.**

Almost every other policy under `policies/` is rendered by PolicyGenerator (`cluster-config-maps`,
`cluster-labels` and `policy-foundation` are the other Helm charts): a `policy-generator-config.yaml`
is discovered by the ArgoCD **PolicyGenerator ConfigManagementPlugin (CMP)** sidecar, which runs
`kustomize` + PolicyGenerator to wrap plain manifests into Red Hat Advanced Cluster Management for Kubernetes `Policy` objects. `openshift-gitops`
**cannot** work that way, because it is the chart that *creates that machinery in the first place*.

## Why not PolicyGenerator

`openshift-gitops` bootstraps the two things PolicyGenerator depends on:

1. **OpenShift GitOps (ArgoCD) itself**: the engine that runs every AutoShift ArgoCD Application,
   including the ApplicationSet that deploys all the other `policies/*`.
2. **The PolicyGenerator CMP**: `templates/policy-gitops-cmp-plugin.yaml` places the
   `ConfigManagementPlugin` named `policy-generator` onto every hub (plus its sidecar wiring on the
   ArgoCD CR through `policy-gitops-systems-argocd.yaml`). Until this exists, no
   `policy-generator-config.yaml` anywhere in the repo can be rendered.

   It ships as a `Policy` rather than a ConfigMap that ArgoCD applies, for two reasons. A managed
   hub never runs the bootstrap chart and never syncs this chart in-cluster, so ArgoCD cannot reach
   it. And on any hub, an ArgoCD copy cannot heal a missing ConfigMap: the repo-server fails to
   mount it and stops, and ArgoCD needs that repo-server to render this chart. The
   `config-policy-controller` carries the required ConfigMap inside the `Policy` itself, so it
   restores it with ArgoCD still down.

That is a chicken-and-egg: PolicyGenerator cannot render the chart whose job is to install
PolicyGenerator. So this chart emits its `Policy` objects **directly as Helm templates**.

The root-level `openshift-gitops/` chart, which `helm install` runs during **bootstrap phase 1**, exists
for the same reason: ArgoCD, and therefore the CMP, do not exist at that point.

## Dual role (bootstrap + Day 2)

- **Day 0 bootstrap:** the root-level `openshift-gitops/` chart is `helm install`-ed to stand up ArgoCD
  and ship a Day 0 copy of the CMP config.
- **Day 2 self-heal:** this `policies/stable/openshift-gitops/` chart is deployed as a self-healing
  ArgoCD Application that continuously reconciles the GitOps configuration: the operator install, the
  ArgoCD instances, the PolicyGenerator CMP, the user CA bundle, and the console link.

## Consequences for authors

Because the `Policy` objects here are hand-written Helm templates (not PolicyGenerator output):

- **Hub templates must be Helm-escaped**: write `{{ "{{hub" }} … {{ "hub}}" }}` (and `{{ "{{hub-" }}`
  for the trim form), because Helm renders the file before the hub ever sees it. Contrast the raw
  `{{hub … hub}}` you can write in a PolicyGenerator manifest.
- **The operator install is hand-written too** (`policy-gitops-operator-install.yaml`), not the shared
  `components/operator-install` chart; the whole `OperatorPolicy` lives inline in a Helm template.
- Placements, `PlacementBinding`s, and `remediationAction` are authored by hand here, not generated.

Version pinning still behaves like every other operator: set `config.gitops.versions` (and optional
`config.gitops.startingCSV`), else the `autoshift.io/gitops-version` label is used. This is implemented inline
in `policy-gitops-operator-install.yaml`.

## Argo CD agent

`policy-gitops-operator-install.yaml` adds each principal namespace, for infra and for each team, to
`ARGOCD_CLUSTER_CONFIG_NAMESPACES`, because OpenShift GitOps reconciles `sourceNamespaces` only for
a cluster-scoped instance. Comments belong **above** that env key, never inside its value: it is a
folded scalar, hub templates have no comment syntax, and a `#` line there is folded into the value.

See [Argo CD agent](../../../docs/gitops-agent.md) for the user-facing guide and
[gitops-dev](../gitops-dev/README.md) for the per-team agents.
