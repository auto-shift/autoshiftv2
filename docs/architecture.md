# Architecture

AutoShift introduces no control plane of its own. It is a composition of two Red Hat products:
[Red Hat OpenShift GitOps](https://docs.redhat.com/en/documentation/red_hat_openshift_gitops)
declaratively manages
[Red Hat Advanced Cluster Management for Kubernetes](https://docs.redhat.com/en/documentation/red_hat_advanced_cluster_management_for_kubernetes),
which in turn manages the fleet. Everything AutoShift adds is Helm charts, policies, and a values
file convention on top of that pair.

Understanding the architecture therefore means understanding four things: what runs where, how
configuration reaches a cluster, how a cluster is selected, and how the model scales out.

> [!TIP]
> The diagrams are wide and dense. Select any image to open it at full size.

## The platform underneath

Two product architectures do the actual work.

**Red Hat Advanced Cluster Management** supplies the hub and managed cluster model. A hub cluster
runs the central controllers. Every other cluster runs a klusterlet agent registered to exactly
one hub, which is the constraint that shapes the hub-of-hubs topology described later on this
page. See
[Multicluster architecture](https://docs.redhat.com/en/documentation/red_hat_advanced_cluster_management_for_kubernetes/latest/html/about/welcome-to-red-hat-advanced-cluster-management-for-kubernetes#multicluster-architecture).

Its governance policy framework is what distributes AutoShift's policies. A policy propagator on
the hub creates a replicated policy in each managed cluster namespace, and a configuration policy
controller on the managed cluster enforces it and reports compliance back. Reading
[Governance policy framework architecture](https://docs.redhat.com/en/documentation/red_hat_advanced_cluster_management_for_kubernetes/latest/html/governance/governance#governance-architecture)
is worthwhile before treating any AutoShift policy behavior as unexpected, because most of what
looks like AutoShift is this framework.

**Red Hat OpenShift GitOps** supplies Argo CD. AutoShift runs its own infrastructure instance
rather than the operator's default one, and uses an ApplicationSet to turn a directory of policy
charts into one Application each.

## What runs where

The source of truth sits in Git or an Open Container Initiative (OCI) registry. The hub cluster
runs the AutoShift framework: the GitOps delivery chain, the Advanced Cluster Management fleet
services, and AutoShift's own policies. Managed clusters run a policy agent and whatever Day 2
stack their labels select.

The column that surprises most readers is the hub's own Day 2 stack. The hub is self-managed, so
it receives the same Day 2 policies as any spoke. It is not a bare control plane.

[![What AutoShift manages on the hub and on a managed cluster](diagrams/autoshift-logical.drawio.svg)](diagrams/autoshift-logical.drawio.svg)

## How configuration reaches a cluster

Deployment happens in three phases. Advanced Cluster Management and OpenShift GitOps are
installed with Helm, an Argo CD Application is created for the `autoshift` chart, and the
ApplicationSet then discovers every directory under `policies/` and deploys each as its own
Application. Ordering matters in the first phase: Advanced Cluster Management must be installed
first, because the GitOps repository server resolves its policy generator sidecar image from an
Advanced Cluster Management deployment.

After the fan-out, the framework manages itself. The `openshift-gitops` and
`advanced-cluster-management` policies take over the two operators that were installed by hand,
which is the dashed self-management line in the diagram that follows.

[![How AutoShift deploys configuration to a fleet](diagrams/autoshift-schematic.drawio.svg)](diagrams/autoshift-schematic.drawio.svg)

Two delivery modes exist. A source install renders charts through the policy generator plugin. An
OCI install consumes pre-rendered charts published to a registry and involves no plugin. See
[Releases and OCI](releases.md).

## How a cluster is selected

Labels are the control plane, and they are the mechanism everything else rests on. A value in a
values file becomes a ConfigMap, then a label on a `ManagedCluster`, then a `PlacementDecision`,
then a policy on that cluster. No feature label is ever applied to a `ManagedCluster` by hand.

[![AutoShift config and label flow](diagrams/autoshift-config-and-labels.drawio.svg)](diagrams/autoshift-config-and-labels.drawio.svg)

Configuration that does not fit in a label goes in a `config:` block instead, which AutoShift
renders into a ConfigMap that policies read through hub templates. Both paths are covered in
[Config and labels](config-and-labels.md), and every available label and config key is listed in the
[Values reference](values-reference.md).

## GitOps for application teams

AutoShift runs two kinds of Red Hat OpenShift GitOps instance, for two different audiences. The
infrastructure instance configures the platform, holds cluster-admin, and owns the ApplicationSet
that deploys every AutoShift policy. A team instance belongs to one application team, stays
namespaced, and deploys that team's own workloads, which AutoShift does not manage.

Both are driven the same way. The `gitops-infra` label carries the mode for the infrastructure
instance, and a `gitops-dev-team-<team>` label carries it for each team, so one cluster can run
several team instances alongside the infrastructure one.

[![Infrastructure and team GitOps](diagrams/autoshift-gitops-infra-vs-team.drawio.svg)](diagrams/autoshift-gitops-infra-vs-team.drawio.svg)

The value of that label picks the mode, and the mode decides where the instance runs and which side
owns the `Application` resources. A standalone instance runs on the cluster and answers to nothing
else. Push keeps the instance on the hub and deploys across the cluster boundary. The two agent
modes run an instance on the cluster and connect it to a principal on the hub, which gives one view
of every cluster and differ only in whether the hub or the cluster owns the Application.

[![AutoShift GitOps modes](diagrams/autoshift-gitops-modes.drawio.svg)](diagrams/autoshift-gitops-modes.drawio.svg)

Enrollment is a separate question from mode. A team deploys only to the clusters whose labels name
it, so two teams can share a cluster while each keeps its own instance and namespaces. Both are
covered in [Argo CD Agent](gitops-agent.md).

## Scaling the fleet

Both of the following reduce to the same primitive: which cluster set a cluster belongs to.

### Gradual rollout

Two AutoShift deployments run side by side on one hub, each owning its own versioned cluster
sets. A wave is one commit that changes `config.versionTag` for a set of clusters, moving them
from one deployment to the other. Covered in full in [Gradual rollout](gradual-rollout.md).

[![AutoShift gradual rollout](diagrams/autoshift-gradual-rollout.drawio.svg)](diagrams/autoshift-gradual-rollout.drawio.svg)

### Hub-of-hubs

Hubs stack. A global hub manages other hubs, each running its own AutoShift instance. The single
Advanced Cluster Management constraint noted earlier shapes the whole topology: because a cluster
is managed by exactly one hub, a spoke hub cannot manage itself, so everything that must run on
it is placed from the layer that follows. Covered in full in
[Hub-of-hubs topology](hub-of-hubs.md).

[![AutoShift hub-of-hubs schematic](diagrams/autoshift-hub-of-hubs.drawio.svg)](diagrams/autoshift-hub-of-hubs.drawio.svg)

## Delivering secrets

AutoShift installs External Secrets Operator on the clusters that enable it. The most secure method
has each cluster pull from a secret store, such as Vault or a cloud secret manager, with its own
identity, so no hub holds a copy. A policy copy (`fromSecret` or `copySecretData`) comes next,
and suits the first credential a cluster needs. The hub relay through the hub API server is the
least secure method and the last resort, for secrets that cross several hub tiers. The security
comparison and configuration are in the
[External Secrets Operator policy](../policies/stable/external-secrets-operator/README.md#choose-how-secrets-reach-a-cluster).

[![Secret delivery options for External Secrets Operator, by security](diagrams/autoshift-eso-delivery-options.drawio.svg)](diagrams/autoshift-eso-delivery-options.drawio.svg)

[![Hub relay across tiers for External Secrets Operator](diagrams/autoshift-eso-hub-relay.drawio.svg)](diagrams/autoshift-eso-hub-relay.drawio.svg)

## Delivering into a disconnected site

AutoShift ships the same content two ways. A connected hub pulls charts straight from the registry.
A disconnected site never reaches the internet, so a release is assembled on a connected machine,
mirrored, and carried across the boundary as files. Everything on the low side then resolves against
the internal registry, and the policies behave identically once the images and charts are present.
The mirroring workflow is documented in
[Releases and OCI](releases.md#disconnected-and-air-gapped-environments).

[![AutoShift disconnected delivery](diagrams/autoshift-oci-disconnected.drawio.svg)](diagrams/autoshift-oci-disconnected.drawio.svg)

## Where to go next

- [Quick start](quickstart.md) to install
- [Values reference](values-reference.md) for every label and config key
- [Provisioning clusters](cluster-install.md) for creating clusters from the same values files
- [Developer guide](developer-guide.md) for adding a policy
