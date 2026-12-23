# gitops-dev (policy)

Self-contained per-team Argo CD instances.

## What it builds

Each team named under `config.gitops.teams.<team>` gets an Argo CD instance in
`openshift-gitops-<team>`, with its RBAC, console link and cluster registration. The
`gitops-dev-team-<team>` label decides where that instance lands:

| Label value | What this chart builds |
|---|---|
| `hub` | The team instance on a hub, managing spokes by push |
| `standalone` | The team instance on a spoke, reporting to nothing |
| `agent`, `agent-autonomous`, `agent-managed` | Nothing. The agent modes are built by [gitops-agent](../gitops-agent/README.md) |

Set `config.gitops.teams.<team>.repo.cluster_ca_bundle: true` to make the team's repo server trust
the cluster's CA bundle, for Git servers signed by a private certificate authority. The policy
creates a `user-ca-bundle` ConfigMap in the team namespace with the
`config.openshift.io/inject-trusted-cabundle` label, which the Cluster Network Operator fills, and
lists it under `spec.repo.systemCATrust.configMaps`. The operator adds the bundle to the repo
server's truststore, including its plugin sidecars, and restarts the repo server when the bundle
changes. Setting it back to `false` leaves `systemCATrust` on the `ArgoCD` resource, because the
policy uses `musthave`; remove it by hand.

infra takes the `standalone` branch but never the `hub` branch: its hub instance is `infra-gitops`,
owned by `policy-gitops-systems-argocd`, and a second one here would fight it.

For the agent modes, and for the mode catalog as a whole, see
[Argo CD agent](../../../docs/gitops-agent.md).

## Files

| Path | Policy | What it builds |
|---|---|---|
| `manifests/` | `policy-gitops-dev` | The team's Argo CD instance, RBAC, console link and cluster registration |

The agent policies are in [gitops-agent](../gitops-agent/README.md), because they serve infra and
teams.

## Things that will bite you

**The preamble is MIRRORED** between this chart and `gitops-agent`. It derives the team-to-mode map
that both depend on, including the synthetic `infra` entry. It is kept in three places:
`gitops-dev.yaml` here, and `agent-hub/` and `agent-spoke/` there. Change it in one and you must change it
in all three, or they disagree about which teams exist.

## Testing

The validation suite resolves this chart against every example profile, so a rendering break shows
up in `cd tools && go test -tags integration ./...`. What it cannot see is which branch a live
cluster takes, because that depends on the `cluster-type` label the `cluster-labels` policy stamps
at runtime. Check both `hub` and `standalone` against a real hub and a real spoke.
