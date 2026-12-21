# AutoShift quick start guide

This guide walks through a complete AutoShift installation from start to finish.

> [!TIP]
> **Just want to try AutoShift or see how a values change behaves?** There is a fast, local-only path that installs AutoShift with `helm` from your working copy — edit a values file and re-apply, no commit/push/ArgoCD sync required. It is for **development and demos, not production**. See [Alternative (development): Deploy directly with Helm](#alternative-development-deploy-directly-with-helm).

## Prerequisites

* A Red Hat OpenShift cluster at 4.20+ to act as the **hub** cluster
* [helm](https://helm.sh/docs/intro/install/) installed locally
* The OpenShift CLI [oc](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/html/cli_tools/openshift-cli-oc#installing-openshift-cli) installed locally
* Fork or clone of this repository (for Source installation)

### Minimum hub cluster requirements

All hub clusters **must** have the following configuration in their `hubClusterSets`:

* `gitops: 'true'` - OpenShift GitOps (ArgoCD) is required to deploy AutoShift
* Red Hat Advanced Cluster Management is automatically installed on all hub clustersets by policy (no labels required)

## Choose your installation method

| | **Source (Git)** | **OCI (Registry)** |
|---|---|---|
| **Best for** | Development, customization, getting started | Production, version-pinned deployments |
| **Bootstrap from** | Local git clone | OCI artifacts from Quay |
| **Git clone required** | Yes | No |
| **Customizable policies** | Edit directly in repo | Fork or overlay |
| **Air-gapped support** | Mirror git repo | Mirror OCI registry |

---

## Installation from source

### Step 1: login to the hub cluster

Login to the **hub** cluster through the [`oc` utility](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/html/cli_tools/openshift-cli-oc#cli-logging-in_cli-developer-commands).

```console
oc login --token=sha256~lQ...dI --server=https://api.cluster.example.com:6443
```

> [!NOTE]
> You can also use the devcontainer in `.devcontainer/`, which carries `oc`, `helm` and the rest of the toolchain at the versions this repository pins, for amd64 and arm64. Open the repository in it, or run the prebuilt image from your clone with `podman run -it --rm -v "$PWD:/workspaces/autoshiftv2:Z" -w /workspaces/autoshiftv2 quay.io/autoshift/devcontainer:main`, which mounts the repository the install steps read. From the container, log in as usual with `oc login`, or copy your kubeconfig into it with `podman cp ${cluster_dir}/auth/kubeconfig ${container-name}:/workspaces/.kube/config`.

If installing in a disconnected or internet-disadvantaged environment, update the values in `policies/stable/openshift-gitops/values.yaml` and `advanced-cluster-management/values.yaml` (the Red Hat Advanced Cluster Management bootstrap chart's own values — the Red Hat Advanced Cluster Management policy is a PolicyGenerator dir and no longer carries a `values.yaml`) with the source mirror registry, otherwise leave these values as is. In an air-gapped environment the default catalogs do not exist when these charts install, so set `source` in both files to a mirrored `CatalogSource` you create first, for example from the `cs-*.yaml` files that `oc mirror` writes. AutoShift then moves both subscriptions to its own mirrored catalogs; see [disconnected deployments](disconnected.md).

If your clone of AutoShiftv2 requires credentials or you want to add credentials to any other git repos you can do this in the `openshift-gitops/values.yaml` file before installing. This can also be done in the OpenShift GitOps GUI after install.

### Step 2: install Red Hat Advanced Cluster Management for Kubernetes

> [!IMPORTANT]
> Install Red Hat Advanced Cluster Management **before** OpenShift GitOps. The GitOps bootstrap chart wires the PolicyGenerator plugin into
> Argo CD's repo-server by using an init-container image it reads from Red Hat Advanced Cluster Management's `acm-cli-downloads`
> deployment at install time. If GitOps is installed first that image is empty and the Argo CD instance fails to
> reconcile (`Deployment "<argo>-repo-server" is invalid: spec.template.spec.initContainers[1].image: Required value`),
> so no policies ever render or sync. Wait for that deployment to be available before moving on:
>
> ```console
> oc rollout status deploy/acm-cli-downloads -n open-cluster-management --timeout=15m
> ```
>
> `acm-cli-downloads` is where Red Hat Advanced Cluster Management has shipped the PolicyGenerator binary since 2.15.
> It belongs to the `MultiClusterHub` console component, so it appears partway through the `MultiClusterHub` reconcile
> rather than alongside the operator. Earlier releases of AutoShift read the binary from
> `multicluster-operators-hub-subscription`, which came up sooner; if you are following older notes, that is the change.

> [!NOTE]
> Both bootstrap charts run a short-lived Job that waits for CRDs. The charts resolve its CLI image
> from the cluster's own `openshift/cli` ImageStream at install time. That entry is a digest against
> the release payload, so an ImageDigestMirrorSet rewrites it in a disconnected deployment and it
> needs no internal image registry. This matters on bare metal and wherever the registry
> `managementState` is `Removed`, because
> `image-registry.openshift-image-registry.svc:5000` does not exist there.
> To pin a specific mirrored image instead, set it on **both** bootstrap installs (this step and the
> GitOps step):
> ```console
> helm upgrade --install advanced-cluster-management advanced-cluster-management \
>   --set image=<registry>/openshift4/ose-cli:latest
> helm upgrade --install openshift-gitops openshift-gitops -f policies/stable/openshift-gitops/values.yaml \
>   --set image=<registry>/openshift4/ose-cli:latest
> ```

> [!NOTE]
> Both bootstrap charts install the operator version AutoShift pins, `startingCSV` in each chart's
> values, which matches the `acm-version` and `gitops-version` labels in `_example.yaml`. The
> Subscription is `Manual` while the pin is set, and a second short-lived hook Pod approves only
> the InstallPlan for that version. Without the pin, Operator Lifecycle Manager would install the
> newest release in the channel, and the AutoShift policy, which approves only the pinned version,
> would report the operator NonCompliant; Operator Lifecycle Manager never downgrades. If you change
> a `-version` label, set the same CSV with `--set acm.startingCSV=<csv>` or
> `--set gitops.startingCSV=<csv>`, or set it empty to install the newest release.

Using helm, install OpenShift Red Hat Advanced Cluster Management on the hub cluster:

```console
helm upgrade --install advanced-cluster-management advanced-cluster-management
```

Test if Red Hat Advanced Cluster Management has installed correctly, this may take some time:

```console
oc get mch -A -w
```

This command should return something like this:

```console
NAMESPACE                 NAME              STATUS       AGE     CURRENTVERSION   DESIREDVERSION
open-cluster-management   multiclusterhub   Installing   2m35s                    2.13.2
open-cluster-management   multiclusterhub   Installing   3m41s                    2.13.2
open-cluster-management   multiclusterhub   Installing   5m15s                    2.13.2
open-cluster-management   multiclusterhub   Running      6m28s   2.13.2           2.13.2
```

> [!NOTE]
> `MultiClusterHub` takes roughly 10 min to reach `Running`. You can proceed to the GitOps step as soon as the
> `acm-cli-downloads` deployment is available, which is earlier than `Running`, and you can install AutoShift while
> Red Hat Advanced Cluster Management finishes. You will not be able to verify AutoShift or select a
> `clusterset` until `MultiClusterHub` is `Running`.

### Step 3: install OpenShift GitOps

> [!NOTE]
> Run this **after** the preceding Red Hat Advanced Cluster Management step. The GitOps repo-server stages the
> PolicyGenerator binary from the `acm-cli-downloads` image, so that deployment must already exist (see the ordering
> note there).

> [!IMPORTANT]
> If Red Hat OpenShift GitOps is already installed on the cluster, find out how before running the
> following command. `helm list -A --filter '^openshift-gitops$'` lists a release when this chart
> installed it.
>
> - No release is listed, because the operator was installed from the console, with OLM or by another
>   tool: do not run the following command. Follow
>   [If Red Hat OpenShift GitOps is already installed](#if-red-hat-openshift-gitops-is-already-installed)
>   instead.
> - An `openshift-gitops` release is listed, and the AutoShift `openshift-gitops` policy already
>   enforces the operator `Subscription`: do not run the following command. The policy owns the
>   `Subscription` environment variables, so the bootstrap release does not need an upgrade to change
>   them. Complete steps 1 to 3 of
>   [If Red Hat OpenShift GitOps is already installed](#if-red-hat-openshift-gitops-is-already-installed),
>   make the changes in AutoShift with step 6, then verify the result with step 5.
> - An `openshift-gitops` release is listed, and AutoShift has not taken over yet: upgrade that
>   release with its own values instead of adopting the operator again. Save the values it was
>   installed with:
>   `helm get values openshift-gitops -n <release-namespace> -o yaml > openshift-gitops-values.yaml`.
>   Complete steps 1 to 3 of
>   [If Red Hat OpenShift GitOps is already installed](#if-red-hat-openshift-gitops-is-already-installed),
>   then run the following command with `-n <release-namespace>`, add
>   `-f openshift-gitops-values.yaml` after the existing `-f` option, and add `--set` options for the
>   `gitops.clusterScopedNamespaces` and `gitops.disableDefaultArgoCD` values chosen there. The
>   saved values keep the release's other settings, including `gitops.argoNamespace` and
>   `skipOperatorInstall`. Do not add `--take-ownership`. If the upgrade fails with a conflict on
>   `.spec.config.env`, another field manager also owns that list: run the same command again with
>   `--force-conflicts`. Helm accepts that option only for a release it applies with server-side
>   apply, so do not add it otherwise. Verify the result with step 5 and carry the choices into
>   AutoShift with step 6. If the saved values set `gitops.name` or `gitops.namespace`,
>   use those values in the step 1 and step 5 commands.

Using helm, install OpenShift GitOps:

```console
helm upgrade --install openshift-gitops openshift-gitops -f policies/stable/openshift-gitops/values.yaml
```

#### If Red Hat OpenShift GitOps is already installed

Do not skip this step. AutoShift needs its own Argo CD instance with the PolicyGenerator plugin
sidecar and cluster scope, which an existing installation does not provide. Install the chart in
`skipOperatorInstall` mode so it leaves the existing operator, `OperatorGroup` and `Subscription` in
place and only adds the instance and the `Subscription` environment variables.

This mode needs Helm 4. Helm 4 applies adopted resources with server-side apply, so the existing
`Subscription` receives the rendered environment variables. Helm 3 accepts `--take-ownership` from
version 3.17, but it does not patch an adopted custom resource during `install`: the release reports
success while the `Subscription` keeps its previous configuration.

AutoShift manages the whole `Subscription` environment variable list and sets only
`DISABLE_DEFAULT_ARGOCD_INSTANCE` and `ARGOCD_CLUSTER_CONFIG_NAMESPACES`, at installation and later
through the `openshift-gitops` policy. Make every decision in steps 1 to 3 before you install.

1. Inspect the existing installation. The commands in this section use the default `Subscription`
   name and namespace, both `openshift-gitops-operator`. If the existing operator uses others, find
   them with `oc get subscriptions.operators.coreos.com -A | grep openshift-gitops-operator`, use
   them in the commands in steps 1 and 5, and pass them to step 4 as `--set gitops.name=<name>` and
   `--set gitops.namespace=<namespace>`, so the chart adopts that `Subscription`.

   List the variables the `Subscription` sets:

   ```console
   oc get subscription openshift-gitops-operator -n openshift-gitops-operator -o jsonpath='{.spec.config.env}'
   ```

   If the output contains any variable other than the two above, stop. This mode removes it, there
   is no value to carry it over, and the existing operator may depend on it.

   Then record the values the operator runs with now, including its defaults for variables the
   `Subscription` does not set:

   ```console
   oc get deployment openshift-gitops-operator-controller-manager -n openshift-gitops-operator \
     -o jsonpath='{range .spec.template.spec.containers[0].env[*]}{.name}={.value}{"\n"}{end}'
   ```

   Note `ARGOCD_CLUSTER_CONFIG_NAMESPACES`, the Argo CD namespaces that are cluster-scoped now, and
   `DISABLE_DEFAULT_ARGOCD_INSTANCE`, which is `false` when the default instance in
   `openshift-gitops` exists.

2. Choose `gitops.clusterScopedNamespaces`. The operator grants cluster scope only to the namespaces
   in `ARGOCD_CLUSTER_CONFIG_NAMESPACES`, which the chart sets to `gitops.argoNamespace` plus this
   list. Include every namespace recorded in step 1 whose instance must keep cluster scope. An
   instance left out loses its cluster-wide permissions.

3. Choose `gitops.disableDefaultArgoCD`. Set it to `false` to keep an existing default instance in
   `openshift-gitops`. Setting it to `true` makes the operator remove that instance. Keeping an
   instance cluster-scoped in step 2 does not keep it from being removed.

4. Install the chart with the values from steps 2 and 3:

   ```console
   helm upgrade --install openshift-gitops openshift-gitops -f policies/stable/openshift-gitops/values.yaml \
     --set skipOperatorInstall=true \
     --set gitops.argoNamespace=<argo-namespace> \
     --set 'gitops.clusterScopedNamespaces={<namespace>,<namespace>}' \
     --set gitops.disableDefaultArgoCD=<true-or-false> \
     --take-ownership \
     --force-conflicts
   ```

   `--force-conflicts` is required because server-side apply otherwise stops with a conflict on
   `.spec.config.env` when anything other than Helm, such as a manual edit or a policy, already set
   environment variables on the `Subscription`. It makes Helm replace that list with the values from
   steps 2 and 3, which is why step 1 checks it first.

   Run this step only when no `openshift-gitops` Helm release exists yet. Never change the
   `skipOperatorInstall` setting of an existing release in either direction: switching it on makes
   Helm remove the fields the earlier release owned and breaks the `Subscription`, and switching it
   off adds the chart's channel and source settings to an adopted `Subscription`. Upgrade an
   existing release with its saved values, as the note before the standard command describes.

5. Verify the result. Run the `oc get subscription` command from step 1 again and compare it with
   what you requested:

   - `ARGOCD_CLUSTER_CONFIG_NAMESPACES` lists `<argo-namespace>` and every namespace from step 2,
     and no other namespace.
   - `DISABLE_DEFAULT_ARGOCD_INSTANCE` equals the value from step 3.

   A variable that is missing or holds a different value means the adoption did not update the
   `Subscription`, and the operator keeps its previous configuration.

6. Carry the same choices into AutoShift, so the `openshift-gitops` policy keeps them after it takes
   over:

   - Operator `Subscription`: the policy manages the `Subscription` named by the
     `gitops-subscription-name` label in the cluster set (the bundled cluster sets set
     `openshift-gitops-operator`). If step 1 found another name, set this label to it, or the
     policy manages a different `Subscription` than the one adopted in step 4. The policy takes the
     operator namespace only from `gitops.namespace` in
     `policies/stable/openshift-gitops/values.yaml`, which applies to every cluster and has no
     cluster set or label override. If step 1 found a namespace other than
     `openshift-gitops-operator`, change that value in your AutoShift repository before AutoShift
     takes over, or the policy installs a second `Subscription` in `openshift-gitops-operator`.
   - Argo CD namespace: set `gitopsNamespace` in `autoshift/values/global.yaml`, or
     `config.gitops.namespace` on the self-managed hub cluster set, to `<argo-namespace>`. AutoShift
     deploys into this namespace, and the policy lists it first in
     `ARGOCD_CLUSTER_CONFIG_NAMESPACES`. A different value leaves the instance from step 4 without
     cluster scope. The `gitops-namespace` label overrides both settings, so if the cluster set
     sets it, set it to `<argo-namespace>` or remove it.
   - AutoShift Application: when you create it in
     [Step 4: install AutoShift](#step-4-install-autoshift), set `GITOPS_NAMESPACE` to
     `<argo-namespace>`. The Argo CD instance installed in this section reconciles Applications only
     in its own namespace, so it ignores an Application left in `openshift-gitops`.
   - Cluster scope: set `config.gitops.clusterScopedNamespaces` on the hub cluster set to the list
     from step 2.
   - Default instance, matching step 3. The `gitops-disable-default-argocd` label overrides
     `config.gitops.defaultInstance`, so set both consistently:
     - To keep it (`false` in step 3), set `config.gitops.defaultInstance: true` and set the label
       to `'false'` or remove it.
     - To remove it (`true` in step 3), leave `config.gitops.defaultInstance` unset or `false`, and
       do not set the label to `'false'`.

   See the [values reference](values-reference.md#openshift-gitops).

After the installation is complete, verify that all the pods in the `openshift-gitops` namespace are running. This can take a few minutes depending on your network to even return anything.

```console
oc get pods -n openshift-gitops
```

This command should return something like this:

```console
NAME                                                      READY   STATUS    RESTARTS   AGE
cluster-7978b47968-9zsts                                  1/1     Running   0          2m32s
gitops-plugin-5fd947c7f7-j2m2w                            1/1     Running   0          2m32s
infra-gitops-application-controller-0                     1/1     Running   0          2m31s
infra-gitops-applicationset-controller-569d557545-v6h9n   1/1     Running   0          2m31s
infra-gitops-dex-server-795959b7b6-2klqf                  1/1     Running   0          2m31s
infra-gitops-redis-648748fc4c-8s87h                       1/1     Running   0          2m31s
infra-gitops-repo-server-54b97c8bd5-fdx49                 2/2     Running   0          2m31s
infra-gitops-repo-server-54b97c8bd5-h2frr                 2/2     Running   0          2m31s
infra-gitops-repo-server-54b97c8bd5-kbnhp                 2/2     Running   0          2m31s
infra-gitops-server-7b67dbd55f-2rtkb                      1/1     Running   0          2m31s
```

Verify that the pod/s in the `openshift-gitops-operator` namespace are running.

```console
oc get pods -n openshift-gitops-operator
```

This command should return something like this:

```
NAME                                                            READY   STATUS    RESTARTS   AGE
openshift-gitops-operator-controller-manager-664966d547-vr4vb   2/2     Running   0          65m
```

Test if OpenShift GitOps was installed correctly, this may take some time:

```console
oc get argocd -A
```

This command should return something like this:

```console
NAMESPACE          NAME               AGE
openshift-gitops   infra-gitops       29s
```

If this is not the case you may need to run `helm upgrade ...` command again.

### Step 4: install AutoShift

> [!TIP]
> The previously installed OpenShift GitOps and Red Hat Advanced Cluster Management will be controlled by AutoShift after it is installed for version upgrading

> [!TIP]
> **Just developing or demoing?** Skip the following ArgoCD Application and install AutoShift with `helm` straight from your working copy. Edit a values file and re-apply, no commit/push/ArgoCD sync required. See [Alternative (development): Deploy directly with Helm](#alternative-development-deploy-directly-with-helm) just below.

Update your values file with desired feature flags and repo URL as defined in the [Autoshift Cluster Labels Values Reference](values-reference.md).

Using helm and the values you set for cluster labels, install AutoShift. Here is an example that uses the hub values file:

```console
export APP_NAME="autoshift"
# Running a fork? Set this to your fork. It becomes both the source of the chart and the
# repository every generated Application clones for policies.
export REPO_URL="https://github.com/auto-shift/autoshiftv2.git"
export TARGET_REVISION="main"
export VALUES_FILE="values/global.yaml"
export VALUES_FILE_2="values/clustersets/hub.yaml"
export VALUES_FILE_3="values/clustersets/managed.yaml"
export ARGO_PROJECT="default"
export GITOPS_NAMESPACE="openshift-gitops"
cat << EOF | oc apply -f -
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: $APP_NAME
  namespace: $GITOPS_NAMESPACE
  labels:
    # Keep this Application out of Red Hat Advanced Cluster Management hub backups. Argo CD
    # resources are backed up, so without this label a standby hub restores THIS Application and
    # adopts the active hub's whole configuration. Everything AutoShift creates itself already
    # carries the label; this one is created by hand, so set it here.
    velero.io/exclude-from-backup: "true"
spec:
  destination:
    namespace: $GITOPS_NAMESPACE
    server: https://kubernetes.default.svc
  source:
    path: autoshift
    repoURL: $REPO_URL
    targetRevision: $TARGET_REVISION
    helm:
      valueFiles:
        - $VALUES_FILE
        - $VALUES_FILE_2
        - $VALUES_FILE_3
      # Injected by Argo CD from this Application's own source, so the repository and revision
      # are declared once. Substitution works in parameters, not in a `values:` block.
      # The backslashes keep the shell from expanding these before oc sees them; in a plain
      # manifest file, write them as $ARGOCD_APP_SOURCE_REPO_URL with no backslash.
      parameters:
        - name: autoshiftGitRepo
          value: \$ARGOCD_APP_SOURCE_REPO_URL
        - name: autoshiftGitBranchTag
          value: \$ARGOCD_APP_SOURCE_TARGET_REVISION
  sources: []
  project: $ARGO_PROJECT
  syncPolicy:
    automated:
      prune: false
      selfHeal: true
EOF
```

#### Alternative (development): deploy directly with Helm

> [!WARNING]
> This path is for **development and demos only, not production**. It installs the AutoShift ApplicationSet with `helm` from your local working copy instead of creating the `autoshift` ArgoCD Application. Production deployments should use the preceding ArgoCD Application so that AutoShift is self-managed and reconciled by GitOps.

Instead of pointing an ArgoCD Application at values files committed in Git, you can render the `autoshift` chart directly against your **local** values files. This you can edit a values file and re-apply immediately — no commit, push, or ArgoCD sync round-trip — which is the fastest way to see how a values change behaves.

Run this from the **root of your clone**:

```console
helm upgrade --install autoshift ./autoshift \
  -n openshift-gitops \
  -f autoshift/values/global.yaml \
  -f autoshift/values/clustersets/hub.yaml \
  -f autoshift/values/clustersets/managed.yaml
```

Add any per-cluster override files the same way (for example `-f autoshift/values/clusters/my-cluster.yaml`). To iterate, edit a values file and re-run the same command — Helm re-renders the ApplicationSet with your new values.

> [!IMPORTANT]
> Only **values** are read locally. The ApplicationSet still pulls the policy **charts** from Git (`autoshiftGitRepo` / `autoshiftGitBranchTag`, default `auto-shift/autoshiftv2` @ `main`). So local edits to *values files* take effect on the next `helm upgrade`, but edits to *policy templates* only apply after you push them and point the chart at that branch:
> ```console
> helm upgrade --install autoshift ./autoshift -n openshift-gitops \
>   --set autoshiftGitRepo=https://github.com/<you>/autoshiftv2.git \
>   --set `autoshiftGitBranchTag`=<your-branch> \
>   -f autoshift/values/global.yaml \
>   -f autoshift/values/clustersets/hub.yaml \
>   -f autoshift/values/clustersets/managed.yaml
> ```

Because Helm owns the ApplicationSet in this mode, there is **no** `autoshift` ArgoCD Application — so `oc get application.argoproj.io autoshift` (used in Step 6) will not exist. Verify with the ApplicationSet and the generated per-policy Applications instead:

```console
oc get applicationset autoshift-policies -n openshift-gitops
oc get applications.argoproj.io -n openshift-gitops
```

To remove it: `helm uninstall autoshift -n openshift-gitops`.

### Step 5: assign clusters to ClusterSets

Given the labels and cluster sets specified in the supplied values file, Red Hat Advanced Cluster Management cluster sets will be created. Assign the hub cluster to its clusterset in the values, with a cluster file such as `values/clusters/local-cluster.yaml` added to `valueFiles`:

```yaml
clusters:
  local-cluster:          # the hub's ManagedCluster name, local-cluster unless MultiClusterHub names it otherwise
    config:
      clusterSet: 'hub'   # the name of your hub clusterset
```

AutoShift then puts the hub in that clusterset itself. See [declarative ClusterSet assignment](cluster-set-assignment.md#the-hubs-own-cluster). Without that file, label the hub by hand:

```console
# Replace 'hub' with the name of your clusterset
oc label managedcluster local-cluster cluster.open-cluster-management.io/clusterset=hub --overwrite
```

Managed clusters take a `clusterSet` in their cluster values the same way, or a label:

```console
oc label managedcluster <cluster-name> cluster.open-cluster-management.io/clusterset=managed --overwrite
```

Alternatively, you can assign clusters through the Red Hat Advanced Cluster Management Console at **All Clusters > Infrastructure > Clusters > Cluster Sets**. When provisioning a new cluster from Red Hat Advanced Cluster Management, you can also select the desired clusterset at time of creation.

### Step 6: verify

```bash
# Check ArgoCD Application
oc get application.argoproj.io autoshift -n openshift-gitops

# Check individual policy Applications
oc get applications.argoproj.io -n openshift-gitops | grep autoshift

# Check ACM policies
oc get policies -A

# View policy compliance
oc get policies -n open-cluster-policies
```

that is it. Welcome to OpenShift Platform Plus and all of its many capabilities!

---

## Installation from OCI release

For production or version-pinned deployments, AutoShift can be installed directly from OCI artifacts hosted on Quay — no git clone required.

### Option a: using the install scripts

Download the scripts from the [latest release](https://github.com/auto-shift/autoshiftv2/releases) and run them:

```bash
curl -sL https://github.com/auto-shift/autoshiftv2/releases/latest/download/install-bootstrap.sh -O
curl -sL https://github.com/auto-shift/autoshiftv2/releases/latest/download/install-autoshift.sh -O
chmod +x install-*.sh

# Bootstrap Red Hat Advanced Cluster Management, then GitOps
./install-bootstrap.sh

# Wait for ACM to be ready
oc get mch -A -w

# Install AutoShift (accepts: hub, minimal, sbx, hubofhubs)
./install-autoshift.sh hub
```

> [!IMPORTANT]
> If the charts are in a private registry, create the Argo CD credentials before running
> `install-autoshift.sh`. The script writes the main Application in the Helm form, so it needs both
> credential templates described in
> [Private registry authentication](releases.md#with-the-install-script). If the registry uses a
> private certificate authority, set up [Custom CA certificate](releases.md#custom-ca-certificate)
> first.

### Option b: manual OCI installation

If you prefer to run the commands directly without the scripts:

#### Step 1: login to the hub cluster

```console
oc login --token=sha256~lQ...dI --server=https://api.cluster.example.com:6443
```

#### Step 2: bootstrap Red Hat Advanced Cluster Management from OCI

```bash
export OCI_REPO="oci://quay.io/autoshift"
# export VERSION="X.Y.Z"   # Uncomment to pin the bootstrap charts to a version

helm upgrade --install advanced-cluster-management ${OCI_REPO}/bootstrap/advanced-cluster-management \
    ${VERSION:+--version ${VERSION}} \
    --create-namespace \
    --wait \
    --timeout 15m
```

Wait for Red Hat Advanced Cluster Management to be ready:

```console
oc get mch -A -w
```

> [!NOTE]
> This does take roughly 10 min to install. You can proceed to installing AutoShift while this is installing but you will not be able to verify AutoShift or select a `clusterset` until this is finished.

#### Step 3: bootstrap GitOps from OCI

> [!NOTE]
> Red Hat Advanced Cluster Management is installed first in both installation methods, so there
> is one order to remember. OCI mode does not strictly require it: OCI deploys prerendered Helm
> charts rather than the PolicyGenerator `ConfigManagementPlugin`, so the GitOps repo-server has
> no dependency on the Red Hat Advanced Cluster Management image. That dependency, and therefore
> the hard ordering requirement, applies to Source installations.

```bash
helm upgrade --install openshift-gitops ${OCI_REPO}/bootstrap/openshift-gitops \
    ${VERSION:+--version ${VERSION}} \
    --create-namespace \
    --wait \
    --timeout 10m
```

> [!NOTE]
> As with the source install, the bootstrap CRD-wait Job resolves its CLI image from the cluster's own
> `openshift/cli` ImageStream, so it needs no internal image registry. To pin a specific mirrored
> image instead, add `--set image=<registry>/openshift4/ose-cli:latest` to **both** bootstrap installs
> (Step 2 and Step 3).

Verify GitOps is running:

```console
oc get pods -n openshift-gitops
oc get argocd -A
```

#### Step 4: give Argo CD access to a private registry

Skip this step for the public `quay.io/autoshift` charts.

For a private registry, the policy Applications and the main Application all pull from it, so Argo
CD needs:

1. **Trust**, when the registry certificate is signed by a private certificate authority. Set the
   `gitops-cluster-ca-bundle` label as described in
   [Custom CA certificate](releases.md#custom-ca-certificate), and wait for the repo server to
   restart.
2. **Credentials**: one `repo-creds` Secret whose URL starts with `oci://`, as described in
   [Private registry authentication](releases.md#recommended-one-credential). Use a read-only
   account.

#### Step 5: deploy AutoShift from OCI

Create the ArgoCD Application pointing to the OCI registry. The key difference from source mode is `autoshiftOciRepo`, which both selects OCI mode and says where the policy charts are published. Change it if you release your own charts. `autoshiftOciVersion` is required, because no `latest` tag is published, and is injected from the Application's own `targetRevision`.

The Application uses the native OCI source form, `repoURL: oci://...` with `path: .`, the same form
as the policy Applications it generates. A private registry then needs only one credential:

```console
export OCI_REGISTRY="quay.io/autoshift"
export VERSION="X.Y.Z"   # Required in OCI mode: pin the release version
cat << EOF | oc apply -f -
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: autoshift
  namespace: openshift-gitops
  labels:
    # Keep this Application out of Red Hat Advanced Cluster Management hub backups. Argo CD
    # resources are backed up, so without this label a standby hub restores THIS Application and
    # adopts the active hub's whole configuration. Everything AutoShift creates itself already
    # carries the label; this one is created by hand, so set it here.
    velero.io/exclude-from-backup: "true"
spec:
  project: default
  source:
    repoURL: oci://${OCI_REGISTRY}/autoshift
    path: .
    targetRevision: "${VERSION}"
    helm:
      valueFiles:
        - values/global.yaml
        - values/clustersets/hub.yaml
        - values/clustersets/managed.yaml
      values: |
        # Where the policy charts are published. Change this if you release your own charts.
        autoshiftOciRepo: oci://${OCI_REGISTRY}/policies
      # Injected from this Application's own targetRevision, so the release is pinned once.
      # The backslash keeps the shell from expanding it; in a plain manifest file, drop it.
      parameters:
        - name: autoshiftOciVersion
          value: \$ARGOCD_APP_SOURCE_TARGET_REVISION
  destination:
    server: https://kubernetes.default.svc
    namespace: openshift-gitops
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
EOF
```

**Other composition examples:**

```yaml
# Minimal hub only:
valueFiles:
  - values/global.yaml
  - values/clustersets/hub-minimal.yaml

# Baremetal SNO + managed:
valueFiles:
  - values/global.yaml
  - values/clustersets/hub-baremetal-sno.yaml
  - values/clustersets/managed.yaml

# Hub of hubs:
valueFiles:
  - values/global.yaml
  - values/clustersets/hubofhubs.yaml
  - values/clustersets/hub1.yaml
  - values/clustersets/hub2.yaml
```

#### Step 6: assign clusters to ClusterSets

Assign the hub cluster through `clusters.<hub cluster name>.config.clusterSet` in the values, as in
[step 5 of the basic install](#step-5-assign-clusters-to-clustersets), or label it by hand:

```console
# Replace 'hub' with the name of your clusterset
oc label managedcluster local-cluster cluster.open-cluster-management.io/clusterset=hub --overwrite
```

Managed clusters take a `clusterSet` in their cluster values the same way, or a label:

```console
oc label managedcluster <cluster-name> cluster.open-cluster-management.io/clusterset=managed --overwrite
```

#### Step 7: verify

```bash
# Check ArgoCD Application
oc get application.argoproj.io autoshift -n openshift-gitops

# Check individual policy Applications
oc get applications.argoproj.io -n openshift-gitops | grep autoshift

# Check ACM policies
oc get policies -A
```

For private registry credentials, custom CA certificates, and disconnected environments, see the [Release and OCI Guide](releases.md).

---

## Troubleshooting

### GitOps pods not starting
```bash
oc get pods -n openshift-gitops
oc get events -n openshift-gitops --sort-by=.lastTimestamp
```

### Red Hat Advanced Cluster Management not installing
```bash
oc get mch -A
oc get pods -n open-cluster-management
```

### Policies not applying
```bash
# Check cluster labels
oc get managedcluster local-cluster --show-labels

# Check placement
oc get placement -n open-cluster-policies

# Check policy status
oc describe policy <policy-name> -n open-cluster-policies
```

### ArgoCD application not syncing
```bash
oc get application.argoproj.io autoshift -n openshift-gitops -o yaml
oc describe application.argoproj.io autoshift -n openshift-gitops
```

## Next steps

- Review the [Autoshift Cluster Labels Values Reference](values-reference.md) for all available configuration labels
- See the [Developer Guide](developer-guide.md) for creating custom policies
- See the [Gradual Rollout Guide](gradual-rollout.md) for deploying multiple versions side-by-side
