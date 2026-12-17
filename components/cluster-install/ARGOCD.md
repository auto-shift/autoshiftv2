# ArgoCD Deployment Guide

This chart supports deployment via ArgoCD. Set `deployMethod: "argocd"` in your values to enable ArgoCD-specific hook annotations.

## The `deployMethod` Value

By default, `deployMethod` is `"helm"`. When set to `"argocd"`:

- The reset-bmcs pre-install hook uses `argocd.argoproj.io/hook: PreSync` instead of `helm.sh/hook: pre-install`
- Hook delete policies use `argocd.argoproj.io/hook-delete-policy` instead of `helm.sh/hook-delete-policy`

This is necessary because ArgoCD strips `helm.sh/hook`-annotated resources during template rendering, making Helm hooks invisible to ArgoCD sync.

## Sync Waves

Resources are created in order using ArgoCD sync waves:

> **The Application must set `CreateNamespace=true`, with `destination.namespace` equal to the
> chart's `namespace` value.** The chart has no namespace-creating hook. The reset-bmcs PreSync hook
> resources (`resetBMCs: "true"`) are created in the cluster namespace, and ArgoCD only creates that
> namespace before PreSync hooks when `CreateNamespace=true`. The chart's own Namespace object (wave -5)
> then adopts it.

| Wave | Resources | Purpose |
|------|-----------|---------|
| PreSync (-5) | ConfigMap, SA, RBAC (reset-bmcs hook) | Hook supporting resources |
| PreSync (0) | Job (reset-bmcs hook) | BMC reset, media eject, Ironic cleanup |
| -5 | Namespace | Created first during sync |
| -4 | Pull Secret | Required by other resources |
| -3 | BMC Secrets | Required by BareMetalHosts |
| -2 | Cluster Manifests ConfigMap | Required by AgentClusterInstall |
| -1 | ClusterCurator, node-configs ConfigMap | Pre-requisites for provisioning |
| 0 | BareMetalHosts, ClusterDeployment, AgentClusterInstall, InfraEnv, NMStateConfigs, ManagedCluster, etc. | Core cluster resources |
| 1 | configure-bmcs Job + RBAC | Deploy TLS certs to BMCs, unpause BMHs |
| 2 | patch-bmh-image Job + RBAC | Set discovery ISO URL on BMHs |
| 3 | auto-approve-hosts Job + RBAC | Wait for agents, approve them |
| 3 | update-agents Job + RBAC (pull mode) | Patch agents with hostnames/roles |
| 4 | configure-bmc-boot Job + RBAC | Eject media, set boot to HDD+UEFI |
| 5 | update-manifests Job + RBAC (pull mode) | Create import manifests, release holdInstallation |
| 5 | argocd-agent-register Job + RBAC (argocdAgent) | Enroll spoke with ArgoCD principal via mTLS |

Between waves 2 and 3, Ironic/BMO automatically powers on nodes and mounts the discovery ISO. Agents boot and register with the hub.

## Keeping Secrets Out of the Application (`createSecrets`)

With the default `createSecrets: "true"`, the pull secret and BMC passwords sit in the Application's
`valuesObject` (and in Git, if you store the Application there). Set `createSecrets: "false"` to keep
the Application secret-free. Create the secrets by hand in the cluster namespace **before** the
first sync:

```bash
oc create namespace <namespace>
oc create secret generic pull-secret -n <namespace> \
  --type=kubernetes.io/dockerconfigjson --from-file=.dockerconfigjson=pull-secret.json
# one per node: <node.name>-bmc with keys username / password
oc create secret generic <node.name>-bmc -n <namespace> \
  --from-literal=username=<bmc user> --from-literal=password=<bmc password>
```

`pullSecret` and `nodes[].bmcCredentials` are then ignored and can be omitted. The reset-bmcs PreSync
hook reads the `<node.name>-bmc` Secrets through a hook-scoped Role limited to those names.
`configure-bmcs` and `configure-bmc-boot` already read them through the BareMetalHosts'
`credentialsName`. Because the namespace already exists, `CreateNamespace=true` is a no-op, and the
chart's Namespace object adopts it.

## Resource Policies

Resources carry both a Helm and an ArgoCD annotation:

**Namespace** (when `namespaceResourcePolicy: keep`):
```yaml
annotations:
  "helm.sh/resource-policy": keep
  "argocd.argoproj.io/sync-options": "Prune=false"
```

**BareMetalHost** (when `baremetalHostResourcePolicy: keep`):
```yaml
annotations:
  "helm.sh/resource-policy": keep
  "argocd.argoproj.io/sync-options": "Prune=false"
```

`helm.sh/resource-policy: keep` keeps the object on `helm uninstall`. `Prune=false` only stops ArgoCD
from pruning the object during a sync when it drops out of the rendered manifests. It does **not**
protect against Application deletion: with the `resources-finalizer.argocd.argoproj.io` finalizer,
deleting the Application deletes the Namespace and the BareMetalHosts with everything else.

## Deployment Options

### Option 1: Git Repository Source

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: my-cluster
  namespace: argocd
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: default
  source:
    repoURL: https://github.com/your-org/your-repo.git
    targetRevision: main
    path: components/cluster-install
    helm:
      values: |
        clusterName: my-cluster
        namespace: my-cluster
        baseDomain: example.com
        deployMethod: "argocd"
        # ... rest of values
  destination:
    server: https://kubernetes.default.svc
    namespace: my-cluster
  syncPolicy:
    automated:
      prune: false
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
      - RespectIgnoreDifferences=true
  # Job-patched fields (see "Job-patched fields" below); required with selfHeal: true
  ignoreDifferences:
    - group: extensions.hive.openshift.io
      kind: AgentClusterInstall
      jsonPointers:
        - /spec/holdInstallation
        - /spec/manifestsConfigMapRefs
    - group: metal3.io
      kind: BareMetalHost
      jsonPointers:
        - /spec/image
      jqPathExpressions:
        - .metadata.annotations["baremetalhost.metal3.io/paused"]
```

### Option 2: Helm Repository Source

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: my-cluster
  namespace: argocd
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: default
  source:
    repoURL: https://charts.example.com
    chart: cluster-installer
    targetRevision: 0.1.0
    helm:
      values: |
        deployMethod: "argocd"
  destination:
    server: https://kubernetes.default.svc
    namespace: my-cluster
  syncPolicy:
    syncOptions:
      - CreateNamespace=true
      - RespectIgnoreDifferences=true
  # Job-patched fields (see "Job-patched fields" below); required with selfHeal: true
  ignoreDifferences:
    - group: extensions.hive.openshift.io
      kind: AgentClusterInstall
      jsonPointers:
        - /spec/holdInstallation
        - /spec/manifestsConfigMapRefs
    - group: metal3.io
      kind: BareMetalHost
      jsonPointers:
        - /spec/image
      jqPathExpressions:
        - .metadata.annotations["baremetalhost.metal3.io/paused"]
```

## Application Finalizer

Add the `resources-finalizer.argocd.argoproj.io` finalizer to ensure ArgoCD cascade-deletes all managed resources (namespaced and cluster-scoped) when the Application is deleted. Without this finalizer, deleting the Application only removes the Application object itself. The deployed cluster resources, Jobs, ClusterRoles, ClusterRoleBindings, and namespace are left behind and must be cleaned up manually.

```yaml
metadata:
  name: my-cluster
  namespace: argocd
  finalizers:
    - resources-finalizer.argocd.argoproj.io
```

## Cleaning Up / Deleting a Cluster

Deleting the ArgoCD Application with the resources finalizer removes most resources, but two categories require manual cleanup:

**1. ManagedCluster (cluster-scoped, created by ACM)**

ACM's import controller creates and owns the ManagedCluster resource. ArgoCD does not manage it, so the finalizer will not delete it. The ManagedCluster has its own ACM finalizers that keep the namespace alive until processed. Delete it explicitly:

```bash
oc delete managedcluster my-cluster
```

**2. Cluster-scoped RBAC from PreSync hooks**

ClusterRoles and ClusterRoleBindings created by PreSync hooks (reset-bmcs, configure-bmcs, update-agents) may not be tracked as managed resources if the sync did not fully complete (e.g. due to errors during provisioning). Check for and remove any leftovers:

```bash
oc get clusterrole,clusterrolebinding | grep my-cluster
oc delete clusterrole my-cluster-reset-bmcs my-cluster-configure-bmcs my-cluster-update-agents
oc delete clusterrolebinding my-cluster-reset-bmcs my-cluster-configure-bmcs my-cluster-update-agents
```

**3. Namespace**

The chart's Namespace object (sync wave -5) is a managed resource, so the finalizer deletes it, but the deletion stalls until the ManagedCluster's finalizers clear. If the namespace is still there after deleting the ManagedCluster, delete it:

```bash
oc delete ns my-cluster --ignore-not-found
```

**Full teardown sequence:**

```bash
oc delete application.argoproj.io my-cluster -n argocd   # the Application's namespace
oc delete managedcluster my-cluster
# Wait for ManagedCluster finalizers to clear, then (if still present):
oc delete ns my-cluster --ignore-not-found
# Clean up any leftover cluster-scoped resources:
oc delete clusterrole my-cluster-reset-bmcs my-cluster-configure-bmcs my-cluster-update-agents --ignore-not-found
oc delete clusterrolebinding my-cluster-reset-bmcs my-cluster-configure-bmcs my-cluster-update-agents --ignore-not-found
oc get clusterrole,clusterrolebinding | grep my-cluster  # verify none remain
```

## Recommended Sync Policy

```yaml
syncPolicy:
  automated:
    prune: false        # Do not auto-delete (recommended for clusters)
    selfHeal: true      # Auto-sync on drift
  syncOptions:
    - CreateNamespace=true   # ArgoCD creates namespace before PreSync hooks
    - RespectIgnoreDifferences=true
  retry:
    limit: 5
    backoff:
      duration: 5s
      factor: 2
      maxDuration: 3m
```

## Ignore Differences

### Status fields

Add these to prevent ArgoCD from detecting false drift on operator-managed status fields:

```yaml
ignoreDifferences:
  - group: agent-install.openshift.io
    kind: InfraEnv
    jsonPointers:
      - /status
  - group: extensions.hive.openshift.io
    kind: AgentClusterInstall
    jsonPointers:
      - /status
  - group: hive.openshift.io
    kind: ClusterDeployment
    jsonPointers:
      - /status
  - group: metal3.io
    kind: BareMetalHost
    jsonPointers:
      - /status
      - /metadata/annotations/baremetalhost.metal3.io~1status
```

### Job-patched fields (required for selfHeal: true)

The chart uses sync-wave Jobs to imperatively patch fields on resources that ArgoCD manages. Without ignoring these fields, `selfHeal: true` reverts the patches and blocks cluster installation.

| Resource | Field | Patched by | Purpose |
|----------|-------|-----------|---------|
| AgentClusterInstall | `holdInstallation` | update-manifests / argocd-agent (wave 5) | Released to `false` to start installation after prerequisites are ready |
| AgentClusterInstall | `manifestsConfigMapRefs` | update-manifests / argocd-agent (wave 5) | Import manifests added for pull-mode or ArgoCD agent registration |
| BareMetalHost | `spec.image` | patch-bmh-image (wave 2) | Discovery ISO URL set after InfraEnv generates it |
| BareMetalHost | `baremetalhost.metal3.io/paused` | configure-bmcs (wave 1) | Removed to unpause hosts after BMC TLS certs are deployed |

The chart includes `argocd.argoproj.io/ignore-differences` annotations directly on the AgentClusterInstall and BareMetalHost resources, so ArgoCD ignores these fields automatically. This requires `RespectIgnoreDifferences=true` in your Application's syncOptions (included in the recommended sync policy above).

Not every Argo CD version honours resource-level ignore annotations, so also add these rules to your Application spec, alongside the status entries above. The Application examples above include them:

```yaml
ignoreDifferences:
  - group: extensions.hive.openshift.io
    kind: AgentClusterInstall
    jsonPointers:
      - /spec/holdInstallation
      - /spec/manifestsConfigMapRefs
  - group: metal3.io
    kind: BareMetalHost
    jsonPointers:
      - /spec/image
    jqPathExpressions:
      - .metadata.annotations["baremetalhost.metal3.io/paused"]
```

### ManagedCluster labels and annotations

ACM and policy frameworks (e.g. Autoshift) add labels and annotations to the ManagedCluster resource at runtime. The chart includes an `argocd.argoproj.io/ignore-differences` annotation on the ManagedCluster to ignore these fields automatically.

As a fallback, add this to your Application spec:

```yaml
ignoreDifferences:
  - group: cluster.open-cluster-management.io
    kind: ManagedCluster
    jsonPointers:
      - /metadata/labels
      - /metadata/annotations
```

### ManagedClusterSet and `createClusterSet`

The chart can create a ManagedClusterSet when `clusterSet` is specified. By default (`createClusterSet: "true"`), the chart renders the ManagedClusterSet resource. Set `createClusterSet: "false"` to skip creation and only render the ManagedClusterSetBinding.

This is important for ArgoCD because:
- The previous `lookup`-based approach (skip creation if the set already exists) does not work reliably with ArgoCD: ArgoCD renders templates without cluster API access, so `lookup` always returns empty
- If another system (e.g. Autoshift) already manages the ManagedClusterSet, ArgoCD will show the resource as OutOfSync due to the ownership conflict

### Using with Autoshift

When deploying clusters alongside [Autoshift](https://github.com/auto-shift/autoshiftv2), Autoshift manages ManagedClusterSets through its policy framework. Set `createClusterSet: "false"` to avoid conflicts:

```yaml
clusterSet: "ath-hyperconverged"
createClusterSet: "false"
```

Ensure the ManagedClusterSet exists in Autoshift before deploying the cluster chart. The chart will create only the ManagedClusterSetBinding to join the cluster to the existing set.

## Differences from Helm Install

### Hook Execution

- **Helm**: `helm.sh/hook: pre-install` runs the reset-bmcs Job before chart resources
- **ArgoCD** (`deployMethod: "argocd"`): `argocd.argoproj.io/hook: PreSync` runs the reset-bmcs Job in the PreSync phase before the main sync
- **Result**: Same behavior, different mechanism

### Resource Deletion

- **Helm**: `helm.sh/resource-policy: keep` prevents deletion
- **ArgoCD**: `argocd.argoproj.io/sync-options: Prune=false` prevents pruning during a sync only; deleting the Application with the resources finalizer still deletes the object
- **Chart**: Includes both annotations for compatibility

### NOTES.txt Behavior

- **Helm install**: NOTES displayed after install with `lookup` results
- **ArgoCD**: NOTES not displayed; `lookup` may not work during template rendering
- **Workaround**: Check InfraEnv directly for ISO URL:
  ```bash
  kubectl get infraenv my-cluster -n my-cluster -o jsonpath='{.status.isoDownloadURL}'
  ```

## Monitoring

```bash
# Watch application sync
argocd app get my-cluster --watch

# View sync status
argocd app sync my-cluster

# View resources by sync wave
argocd app resources my-cluster
```

## Troubleshooting

### Application OutOfSync

Check if status fields are causing drift:

```bash
argocd app diff my-cluster
```

Add `ignoreDifferences` for operator-managed fields (see above).

### Resources Not Creating in Order

Verify sync waves are being respected:

```bash
argocd app resources my-cluster
```

Resources should appear in wave order: namespace (-5) first, then secrets (-4 to -2), core resources (0), then provisioning Jobs (1-5).

### PreSync Hook Not Running

Ensure `deployMethod: "argocd"` is set. Without it, the reset-bmcs resources use `helm.sh/hook` annotations which ArgoCD strips during rendering.
