# leader-worker-set

Installs the Leader Worker Set (LWS) Operator and deploys its controller.
LeaderWorkerSet runs a group of pods as one unit, a leader with its workers, which is how
distributed inference spreads one model across several pods. Red Hat OpenShift AI needs it for
distributed inference with llm-d, which Models-as-a-Service uses.

## Prerequisites

cert-manager. The OpenShift "AI workloads" documentation, chapter
[Leader Worker Set Operator](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/optimize-install_leader_worker_set_operator_intro),
says: "Before you install the Leader Worker Set Operator, you must install the cert-manager
Operator for Red Hat OpenShift because it is required to configure services and manage metrics
collection." Enable the cert-manager policy (label `cert-manager: 'true'`) alongside
`leader-worker-set`. The readiness policy reports the prerequisite when it is missing: it checks
the ClusterServiceVersion the cert-manager Subscription installed, and a cluster without that
Subscription reports the Subscription missing instead.

## Policies

| Policy | Mode | What it does |
|---|---|---|
| `policy-lws-operator-install` | enforce | The `openshift-lws-operator` namespace, an OwnNamespace OperatorGroup and the `leader-worker-set` subscription |
| `policy-lws-instance` | enforce | The `LeaderWorkerSetOperator` named `cluster`, which tells the Operator to deploy the controller. Waits for the Operator |
| `policy-lws-ready` | inform | The `LeaderWorkerSetOperator` reports `Available` and nothing `Degraded`, the `lws-controller-manager` Deployment has an available replica, and cert-manager is installed |

`lws` abbreviates the policy names to stay within the 40-character limit.

## Enabling

```yaml
hubClusterSets:
  hub:
    labels:
      leader-worker-set: 'true'
      leader-worker-set-subscription-name: leader-worker-set
      leader-worker-set-channel: stable-v1.0
      leader-worker-set-source: redhat-operators
      leader-worker-set-source-namespace: openshift-marketplace
      # leader-worker-set-version: 'leader-worker-set.v1.0.1'   # optional CSV pin
```

Set labels in values files only. The `cluster-labels` policy stamps them onto each cluster. A
pinned version sets `startingCSV` and `versions`, so upgrades become explicit:

```bash
oc get packagemanifests leader-worker-set -o jsonpath='{.status.channels[*].currentCSV}'
```

## Installing the Operator is not enough

The subscription brings up the Operator, which does nothing until a `LeaderWorkerSetOperator` custom
resource tells it to deploy the controller. Without it the CSV is `Succeeded`, the install policy is
Compliant, and no LeaderWorkerSet workload can ever be scheduled. `policy-lws-instance` creates the
resource with the singleton name `cluster` and `managementState: Managed`, as the CSV's own example
does.

`policy-lws-ready` asserts the controller the Operator deploys, the `lws-controller-manager`
Deployment in `openshift-lws-operator`, and the custom resource's own status. It depends on
`policy-lws-instance` rather than on the install, so a missing controller is reported against the
custom resource rather than the subscription.

## Configuration

The custom resource's spec is read from `config.leader-worker-set.operator` in the cluster's
rendered-config, merged over a base of `managementState: Managed` and both log levels `Normal`. Any
spec field is accepted; maps merge key by key and the configured value wins. Removing one of those three
from config returns it to its base value. Any other field removed from config stays on the object until
you clear it.

```yaml
hubClusterSets:
  hub:
    config:
      leader-worker-set:
        operator:
          logLevel: Debug            # the controller: Normal, Debug, Trace, TraceAll
          operatorLogLevel: Normal   # the Operator itself
```

## Install mode

`leader-worker-set` v1.0.1 declares `OwnNamespace=True` and `AllNamespaces=False`. The shared
operator-install chart defaults to an AllNamespaces OperatorGroup, which OLM refuses: the CSV sits in
`Failed` with `UnsupportedOperatorGroup` while the policy reports only that the CSV was not found.
This policy sets `targetNamespaces: [openshift-lws-operator]`.

## Verifying

```bash
oc get csv -n openshift-lws-operator
oc get leaderworkersetoperator cluster
oc get deployment openshift-lws-operator -n openshift-lws-operator
oc get crd leaderworkersets.leaderworkerset.x-k8s.io
```
