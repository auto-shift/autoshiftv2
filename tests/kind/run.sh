#!/usr/bin/env bash
# End-to-end tests for AutoShift policies on MicroShift in a container (MINC), bootstrapped as a real
# hub: Red Hat Advanced Cluster Management and OpenShift GitOps from AutoShift's own bootstrap charts.
# A policy is rendered from the same values files a real hub uses, applied, and watched until it
# reaches the state its profile expects.
#
# Usage: tests/kind/run.sh <command> [args]
#
#   select [BASE_REF]   Print the profiles a change needs, as JSON. With no BASE_REF, every profile.
#   tools               Install minc at the version in versions.env into $KIND_BIN.
#   cluster             Create the MINC cluster, add what MicroShift lacks, the pull secret and the
#                       catalogs, then bootstrap ACM and GitOps. Needs PULL_SECRET (registry.redhat.io).
#   render PROFILE      Render what PROFILE applies into $KIND_WORK_DIR/render/, with no cluster.
#   deploy PROFILE      Render and apply the AutoShift foundation, labels, configs and the profile's policies.
#   verify PROFILE      Wait for the profile's expected compliance, then run its checks.
#   uninstall PROFILE   Set each operator label to uninstall and wait for the teardown to finish.
#   run PROFILE         cluster, deploy, verify and uninstall in one go.
#   diagnose [DIR]      Write cluster state to DIR (default $KIND_WORK_DIR/diagnostics).
#   delete              Delete the MINC cluster.
#
# PROFILE is a name in tests/kind/profiles/ (without .yaml) or a path to a values file.
# See tests/kind/README.md for the profile format and how the values files fit in.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
KIND_DIR="$ROOT/tests/kind"
# shellcheck source=versions.env
source "$KIND_DIR/versions.env"

# minc names its kubeconfig context "microshift".
CONTEXT="${MINC_CONTEXT:-microshift}"
# The release name sets the policy namespace (policies-<release>). 9 characters keeps it inside the
# naming validator's limit, the same reason the validation suite uses "autoshift".
RELEASE="${AUTOSHIFT_RELEASE:-autoshift}"
POLICY_NS="policies-${RELEASE}"
WORK="${KIND_WORK_DIR:-$ROOT/.kind-e2e}"
KIND_BIN="${KIND_BIN:-$WORK/bin}"
BASE_VALUES="$KIND_DIR/values/kind-hub.yaml"
GLOBAL_VALUES="$ROOT/autoshift/values/global.yaml"
DEFAULT_TIMEOUT="${KIND_TIMEOUT:-600}"
export PATH="$KIND_BIN:$PATH"

# Changes under these paths can alter every profile's result, so they select all of them.
GLOBAL_PATHS=(
  tests/kind/
  .github/workflows/kind-e2e.yaml
  autoshift/
  components/
  scripts/pg-render.sh
  policies/stable/cluster-labels/
  policies/stable/cluster-config-maps/
  policies/stable/policy-foundation/
)

log()  { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die()  { log "ERROR: $*"; exit 1; }
warn() { if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::warning::$*"; else log "WARNING: $*"; fi; }
group()    { if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::group::$*"; else log "== $*"; fi; }
endgroup() { if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::endgroup::"; fi; }
k() { kubectl --context "$CONTEXT" "$@"; }

need() {
  local t
  for t in "$@"; do command -v "$t" >/dev/null 2>&1 || die "$t is not installed (try: tests/kind/run.sh tools)"; done
  # The Python yq wrapper shares the name and reads none of these expressions the same way.
  if [[ " $* " == *" yq "* ]] && ! yq --version 2>&1 | grep -q mikefarah; then
    die "yq on PATH is not mikefarah/yq v4 (https://github.com/mikefarah/yq)"
  fi
}

# Run until it succeeds or the deadline passes. Usage: retry SECONDS DESCRIPTION -- command...
retry() {
  local secs="$1" desc="$2"; shift 3
  local end=$(( $(date +%s) + secs ))
  until "$@" >/dev/null 2>&1; do
    (( $(date +%s) < end )) || { log "timed out after ${secs}s: $desc"; return 1; }
    sleep 5
  done
}

profile_file() {
  local p="$1"
  if [[ -f "$p" ]]; then echo "$p"; return; fi
  [[ -f "$KIND_DIR/profiles/$p.yaml" ]] || die "no profile $p in tests/kind/profiles/"
  echo "$KIND_DIR/profiles/$p.yaml"
}

profile_name() { basename "$1" .yaml; }

json_list() { if (( $# )); then printf '%s\n' "$@" | jq -R . | jq -s -c .; else echo '[]'; fi; }

policy_dir() {
  local name="$1" d
  for d in "$ROOT"/policies/*/"$name"; do
    [[ -d "$d" ]] && { echo "$d"; return; }
  done
  die "no policy directory named $name under policies/"
}

# ---------------------------------------------------------------------------------------------
# select: which profiles a change needs
# ---------------------------------------------------------------------------------------------
cmd_select() {
  need yq git jq
  local base="${1:-}" changed=() all=false f p
  local profiles=()
  for f in "$KIND_DIR"/profiles/*.yaml; do profiles+=("$f"); done

  if [[ -z "$base" ]]; then
    all=true
  else
    mapfile -t changed < <(git -C "$ROOT" diff --name-only "$base"...HEAD)
    for f in "${changed[@]}"; do
      for p in "${GLOBAL_PATHS[@]}"; do
        [[ "$f" == "$p"* ]] && all=true
      done
    done
  fi

  local selected=() covered=() prof name pol extra
  for prof in "${profiles[@]}"; do
    name="$(profile_name "$prof")"
    local hit=$all
    mapfile -t pols < <(yq '.kindTest.policies[]?' "$prof")
    mapfile -t extra < <(yq '.kindTest.paths[]?' "$prof")
    for pol in "${pols[@]}"; do covered+=("$pol"); done
    if [[ $hit == false ]]; then
      for f in "${changed[@]}"; do
        for pol in "${pols[@]}"; do
          [[ "$f" =~ ^policies/[^/]+/"$pol"/ ]] && hit=true
        done
        for p in "${extra[@]}"; do
          [[ -n "$p" && "$f" == "$p"* ]] && hit=true
        done
      done
    fi
    [[ $hit == true ]] && selected+=("$name")
  done

  # Policies the change touches that no profile exercises: reported, not failed, so a new policy
  # does not need a kind profile to merge.
  local uncovered=() changedPolicies=()
  for f in "${changed[@]}"; do
    [[ "$f" =~ ^policies/[^/]+/([^/]+)/ ]] && changedPolicies+=("${BASH_REMATCH[1]}")
  done
  if (( ${#changedPolicies[@]} )); then
    mapfile -t changedPolicies < <(printf '%s\n' "${changedPolicies[@]}" | sort -u)
    for pol in "${changedPolicies[@]}"; do
      [[ " ${covered[*]} " == *" $pol "* ]] || uncovered+=("$pol")
    done
  fi

  printf '{"profiles":%s,"uncovered":%s}\n' "$(json_list "${selected[@]}")" "$(json_list "${uncovered[@]}")"
}

# ---------------------------------------------------------------------------------------------
# tools and cluster
# ---------------------------------------------------------------------------------------------
cmd_tools() {
  need curl sha256sum
  mkdir -p "$KIND_BIN"
  local arch asset
  case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "MINC has no release for $(uname -m)" ;;
  esac
  asset="minc_linux_${arch}"
  local base="https://github.com/minc-org/minc/releases/download/${MINC_VERSION}"
  curl -fsSL -o "$KIND_BIN/minc" "$base/$asset"
  # The release publishes its checksums; refuse a binary that does not match.
  ( cd "$KIND_BIN" && curl -fsSL "$base/sha256sum.txt" | grep " ${asset}\$" | sed "s/${asset}\$/minc/" | sha256sum -c - >/dev/null ) \
    || { rm -f "$KIND_BIN/minc"; die "minc ${MINC_VERSION} failed its checksum"; }
  chmod +x "$KIND_BIN/minc"
  minc version
}

# MicroShift in a container (MINC): OpenShift's own API server, OLM, security context constraints,
# service-ca and router in one container, at the Kubernetes release OpenShift ships. minc runs
# Podman through sudo, and writes the "microshift" context into the default kubeconfig.
create_minc() {
  if minc status 2>/dev/null | grep -q '"apiserver": *"running"'; then
    log "MINC cluster already running; reusing it"
  else
    group "Create the MINC cluster (${MINC_IMAGE_TAG})"
    minc config set microshift-version "$MINC_IMAGE_TAG" >/dev/null
    minc create
    endgroup
  fi
  # Podman's default limit of 2048 processes is far below what a hub with Red Hat Advanced Cluster
  # Management and OpenShift GitOps runs, and threads past it fail with "pthread_create failed".
  # minc has no setting for it, so it is raised on the running container.
  sudo podman update --pids-limit "$MINC_PIDS_LIMIT" microshift >/dev/null
  # CRI-O never times out a pull that stops making progress (pull_progress_timeout is 0), so one
  # stalled connection to registry.redhat.io leaves a pod in ContainerCreating for good. With a
  # timeout the pull is canceled and the kubelet retries it. Running containers survive the restart.
  if ! sudo podman exec microshift test -f /etc/crio/crio.conf.d/20-autoshift-e2e.conf; then
    printf '[crio.image]\npull_progress_timeout = "2m"\n' \
      | sudo podman exec -i microshift sh -c 'cat > /etc/crio/crio.conf.d/20-autoshift-e2e.conf'
    sudo podman exec microshift systemctl restart crio
  fi
  retry 300 "MINC node Ready" -- \
    bash -c "kubectl --context $CONTEXT get nodes -o jsonpath='{.items[0].status.conditions[?(@.type==\"Ready\")].status}' | grep -qx True"
  log "MINC $(k version -o json | yq -p json '.serverVersion.gitVersion') ready"
}

# The monitoring.coreos.com APIs, which every OpenShift cluster serves. Only the CRDs: nothing here
# scrapes, so a ServiceMonitor or PrometheusRule is stored and does nothing, but an operator bundle
# that ships one installs. The Go module proxy serves the CRDs, so this needs no GitHub download.
install_monitoring_crds() {
  group "Install the Prometheus Operator ${PROMETHEUS_OPERATOR_VERSION} CRDs"
  local mod
  mkdir -p "$WORK/gomod"
  mod="$(cd "$WORK/gomod" && GOFLAGS=-mod=mod go mod download -json \
    "github.com/prometheus-operator/prometheus-operator@${PROMETHEUS_OPERATOR_VERSION}" | yq -p json '.Dir')"
  [[ -d "$mod/example/prometheus-operator-crd" ]] || die "Prometheus Operator CRDs not found in $mod"
  k apply --server-side --force-conflicts -f "$mod/example/prometheus-operator-crd" >/dev/null
  k wait --for=condition=Established crd --all --timeout=120s >/dev/null
  endgroup
}

# The OpenShift APIs MicroShift does not serve and Red Hat operators read: config.openshift.io (with
# the singletons in openshift/config.yaml), console.openshift.io and the console operator's config.
# CRDs only, from openshift/api at OPENSHIFT_API_VERSION: nothing reconciles them, so the objects
# and their status are written here as the cluster-version and console operators would.
install_openshift_apis() {
  group "Install the OpenShift config and console APIs"
  local mod group f files=() minor version id url file
  mkdir -p "$WORK/gomod"
  mod="$(cd "$WORK/gomod" && GOFLAGS=-mod=mod go mod download -json \
    "github.com/openshift/api@${OPENSHIFT_API_VERSION}" | yq -p json '.Dir')"
  for group in config console; do
    for f in "$mod/$group"/v1/zz_generated.crd-manifests/*.crd.yaml; do
      case "$(basename "$f")" in
        # One variant per CRD: the Default feature set, or the only file when there are no variants.
        *-Default.crd.yaml) files+=("$f") ;;
        *-TechPreviewNoUpgrade.crd.yaml|*-DevPreviewNoUpgrade.crd.yaml|*-CustomNoUpgrade.crd.yaml|*-OKD.crd.yaml|*-Hypershift.crd.yaml) ;;
        *) files+=("$f") ;;
      esac
    done
  done
  # The console operator's own config, where operators register console plugins. Only this one of
  # the operator.openshift.io CRDs: the rest configure OpenShift operators MicroShift does not run.
  files+=("$mod"/operator/v1/zz_generated.crd-manifests/0000_50_console_01_consoles.crd.yaml)
  (( ${#files[@]} > 1 )) || die "no OpenShift CRDs found in $mod"
  for file in "${files[@]}"; do
    # MicroShift already serves some of these (its own copies are left as they are).
    k apply --server-side --force-conflicts -f "$file" >/dev/null
  done
  k wait --for=condition=Established crd --all --timeout=120s >/dev/null

  minor="$(yq '.inputs.openshift' "$ROOT/versions.yaml")"
  version="${minor}.0"
  id="$(k get clusterversions.config.openshift.io version -o jsonpath='{.spec.clusterID}' 2>/dev/null || true)"
  [[ -n "$id" ]] || id="$(cat /proc/sys/kernel/random/uuid)"
  url="$(k config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
  for file in config.yaml config-status.yaml; do
    sed -e "s|\${OPENSHIFT_VERSION}|${version}|g" -e "s|\${OPENSHIFT_MINOR}|${minor}|g" \
        -e "s|\${CLUSTER_ID}|${id}|g" -e "s|\${API_SERVER_URL}|${url}|g" "$KIND_DIR/openshift/$file" \
      > "$WORK/openshift-$file"
  done
  k apply --server-side --force-conflicts -f "$WORK/openshift-config.yaml" >/dev/null
  k apply --server-side --force-conflicts --subresource=status -f "$WORK/openshift-config-status.yaml" >/dev/null
  log "OpenShift ${version} singletons: $(k get clusterversions.config.openshift.io version -o jsonpath='{.status.desired.version}')"
  endgroup
}

# OLM's packageserver, which serves the PackageManifest API. Every OpenShift cluster runs it and
# MicroShift leaves it out; Red Hat Advanced Cluster Management finds the multicluster engine's
# catalog through it. Rendered from OLM's own chart, run on the OLM image MicroShift already uses.
install_packageserver() {
  group "Install OLM's packageserver"
  local ns=openshift-operator-lifecycle-manager mod img
  img="$(k -n "$ns" get deploy olm-operator -o jsonpath='{.spec.template.spec.containers[0].image}')"
  [[ -n "$img" ]] || die "no olm-operator in $ns"
  mkdir -p "$WORK/gomod"
  mod="$(cd "$WORK/gomod" && GOFLAGS=-mod=mod go mod download -json \
    "github.com/operator-framework/operator-lifecycle-manager@${OLM_VERSION}" | yq -p json '.Dir')"
  [[ -d "$mod/deploy/chart" ]] || die "OLM chart not found in $mod"
  helm template olm "$mod/deploy/chart" --set namespace="$ns" --set catalog_namespace=openshift-marketplace \
    --set operator_namespace=openshift-operators --set package.replicaCount=1 \
    --set package.image.ref="$img" --set package.image.pullPolicy=IfNotPresent \
    | yq 'select((.kind == "ClusterServiceVersion" or .kind == "NetworkPolicy") and .metadata.name == "packageserver")' \
    | k apply --server-side --force-conflicts -f - >/dev/null
  retry 300 "packageserver CSV" -- \
    bash -c "kubectl --context $CONTEXT -n $ns get csv packageserver -o jsonpath='{.status.phase}' | grep -qx Succeeded"
  retry 120 "PackageManifest API" -- k get packagemanifests -n openshift-marketplace
  endgroup
}

# MicroShift's CRI-O checks registry.redhat.io signatures against Red Hat's RPM release keys only.
# The certified operator index is signed with Red Hat's ISV Container Signing Key instead
# (https://access.redhat.com/solutions/6542281), so its pull fails with "Invalid GPG signature".
# The key is kept in the repository (fingerprint DC1F EDE4 C5BD 3225 F7E9 1275 1AC4 9713 55A3 4A82,
# from https://access.redhat.com/security/team/key/) and added to the trusted keys, so signatures
# are still checked.
trust_isv_key() {
  local key=/etc/pki/rpm-gpg/RPM-GPG-KEY-redhat-isv-container tmp
  sudo podman cp "$KIND_DIR/openshift/RPM-GPG-KEY-redhat-isv-container" "microshift:$key"
  tmp="$(mktemp)"
  sudo podman exec microshift cat /etc/containers/policy.json \
    | KEY="$key" yq -p json -o json '
        .transports.docker["registry.redhat.io"][0].keyPaths |= ((. // []) + [strenv(KEY)] | unique)' > "$tmp"
  grep -q "$key" "$tmp" || die "could not add the ISV key to the MINC signature policy"
  sudo podman cp "$tmp" microshift:/etc/containers/policy.json
  rm -f "$tmp"
}

# The pull secret goes to CRI-O, which pulls every image on the node, and to the catalog pods. It is
# required: Red Hat Advanced Cluster Management, the hub every test runs on, comes from
# registry.redhat.io. A fork pull request gets no secrets, so the workflows skip there.
install_catalogs() {
  [[ -n "${PULL_SECRET:-}" ]] || die "PULL_SECRET is not set: it must hold a registry.redhat.io pull secret"
  group "Add the pull secret and the catalogs"
  local ocp tmp name index
  ocp="$(yq '.inputs.openshift' "$ROOT/versions.yaml")"
  tmp="$(mktemp)"; chmod 600 "$tmp"
  printf '%s' "$PULL_SECRET" > "$tmp"
  sudo podman cp "$tmp" microshift:/etc/crio/openshift-pull-secret
  sudo podman exec microshift chmod 600 /etc/crio/openshift-pull-secret
  k -n openshift-marketplace create secret generic redhat-pull-secret --type=kubernetes.io/dockerconfigjson \
    --from-file=.dockerconfigjson="$tmp" --dry-run=client -o yaml | k apply -f - >/dev/null
  rm -f "$tmp"
  trust_isv_key
  for name in redhat-operators certified-operators operatorhubio-catalog; do
    case "$name" in
      redhat-operators)      index="registry.redhat.io/redhat/redhat-operator-index:v${ocp}" ;;
      certified-operators)   index="registry.redhat.io/redhat/certified-operator-index:v${ocp}" ;;
      # The community catalog, which profiles that test an upstream operator use.
      operatorhubio-catalog) index="quay.io/operatorhubio/catalog:latest" ;;
    esac
    k apply -f - >/dev/null <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: ${name}
  namespace: openshift-marketplace
spec:
  sourceType: grpc
  image: ${index}
  secrets: [redhat-pull-secret]
  grpcPodConfig:
    securityContextConfig: restricted
EOF
  done
  for name in redhat-operators certified-operators operatorhubio-catalog; do
    retry 900 "$name ready" -- \
      bash -c "kubectl --context $CONTEXT -n openshift-marketplace get catalogsource $name -o jsonpath='{.status.connectionState.lastObservedState}' | grep -qx READY"
  done
  endgroup
}

# Turn off the hub components a one-node policy test never uses. With them, Red Hat Advanced
# Cluster Management, its engine and OpenShift GitOps request about 15 GB of the node's 16 GB, and
# an operator under test cannot schedule. Hive also breaks the node outright on MicroShift: its
# operator stamps the kube-apiserver CAs onto the hive admission APIService instead of the service
# CA that signs hive's certificate, discovery of that group fails, and so does every namespace
# deletion. The console stays: the GitOps policy reads its PolicyGenerator image from
# acm-cli-downloads. AutoShift's own ACM policy only ever enables components, never these.
trim_hub() {
  local off mce
  off() { printf '{"name":"%s","enabled":false},' "$@" | sed 's/,$//'; }
  k -n open-cluster-management patch multiclusterhubs.operator.open-cluster-management.io multiclusterhub \
    --type merge -p "{\"spec\":{\"overrides\":{\"components\":[$(off search insights submariner-addon volsync multicluster-observability)]}}}" >/dev/null
  mce="$(k get multiclusterengines.multicluster.openshift.io -o jsonpath='{.items[0].metadata.name}')"
  k patch multiclusterengines.multicluster.openshift.io "$mce" \
    --type merge -p "{\"spec\":{\"overrides\":{\"components\":[$(off hive hypershift hypershift-local-hosting assisted-service discovery console-mce)]}}}" >/dev/null
  retry 600 "hive removed" -- bash -c "! kubectl --context $CONTEXT get apiservice v1.admission.hive.openshift.io >/dev/null 2>&1"
  retry 900 "MultiClusterHub Running after the trim" -- \
    bash -c "kubectl --context $CONTEXT get multiclusterhubs.operator.open-cluster-management.io -A -o jsonpath='{.items[0].status.phase}' | grep -qx Running"
  log "hub trimmed: $(k describe node | awk '/Allocated resources/ {a=1} a && /^  memory/ {print $2, $3; exit}') of node memory requested"
}

# Steps 2 and 3 of the quick start, with AutoShift's own bootstrap charts. The charts read their oc
# image from the openshift/cli ImageStream, which MicroShift does not serve, so it is passed the way
# the quick start documents for a cluster without one.
bootstrap() {
  local cli
  cli="quay.io/openshift/origin-cli:$(yq '.inputs.openshift' "$ROOT/versions.yaml")"
  group "Install Red Hat Advanced Cluster Management with the bootstrap chart"
  helm upgrade --install advanced-cluster-management "$ROOT/advanced-cluster-management" \
    --kube-context "$CONTEXT" --set image="$cli" --timeout 30m >/dev/null
  # acm-cli-downloads belongs to the MultiClusterHub console component, so it appears partway
  # through the reconcile; the GitOps chart reads the PolicyGenerator image from it.
  retry 1800 "acm-cli-downloads" -- k -n open-cluster-management get deploy acm-cli-downloads
  k -n open-cluster-management rollout status deploy/acm-cli-downloads --timeout=15m >/dev/null
  retry 1200 "MultiClusterHub Running" -- \
    bash -c "kubectl --context $CONTEXT get multiclusterhubs.operator.open-cluster-management.io -A -o jsonpath='{.items[0].status.phase}' | grep -qx Running"
  retry 600 "local-cluster available" -- \
    bash -c "kubectl --context $CONTEXT get managedcluster local-cluster -o jsonpath='{.status.conditions[?(@.type==\"ManagedClusterConditionAvailable\")].status}' | grep -qx True"
  log "MultiClusterHub $(k get multiclusterhubs.operator.open-cluster-management.io -A -o jsonpath='{.items[0].status.currentVersion}') Running"
  trim_hub
  endgroup

  group "Install OpenShift GitOps with the bootstrap chart"
  helm upgrade --install openshift-gitops "$ROOT/openshift-gitops" \
    -f "$ROOT/policies/stable/openshift-gitops/values.yaml" \
    --kube-context "$CONTEXT" --set image="$cli" --timeout 20m >/dev/null
  local argo
  argo="$(yq '.gitops.argoName // ""' "$ROOT/policies/stable/openshift-gitops/values.yaml")"
  [[ -n "$argo" ]] || argo="$(yq '.gitops.argoName' "$ROOT/openshift-gitops/values.yaml")"
  retry 900 "Argo CD $argo Available" -- \
    bash -c "kubectl --context $CONTEXT -n openshift-gitops get argocds.argoproj.io $argo -o jsonpath='{.status.phase}' | grep -qx Available"
  log "Argo CD $argo Available"
  endgroup
}

cmd_cluster() {
  need minc kubectl helm yq go sudo podman
  [[ -n "${PULL_SECRET:-}" ]] || die "PULL_SECRET is not set: it must hold a registry.redhat.io pull secret"
  mkdir -p "$WORK"
  create_minc
  install_monitoring_crds
  install_openshift_apis
  install_packageserver
  install_catalogs
  bootstrap
}

# ---------------------------------------------------------------------------------------------
# deploy: the values files are the only input, as on a real hub
# ---------------------------------------------------------------------------------------------

# Render the top-level chart and pull out what each Argo CD Application would hand its chart.
render_top() {
  local prof="$1" out="$WORK/render/$(profile_name "$1")"
  rm -rf "$out"; mkdir -p "$out"
  helm template "$RELEASE" "$ROOT/autoshift" \
    -f "$GLOBAL_VALUES" -f "$BASE_VALUES" -f "$prof" > "$out/autoshift.yaml"
  # The dedicated Applications for labels and configs, and the valuesObject every Helm policy gets.
  yq "select(.kind == \"Application\" and .metadata.name == \"${RELEASE}-cluster-labels\") | .spec.sources[0].helm.valuesObject" \
    "$out/autoshift.yaml" > "$out/cluster-labels.values.yaml"
  yq "select(.kind == \"Application\" and .metadata.name == \"${RELEASE}-cluster-config-maps\") | .spec.sources[0].helm.valuesObject" \
    "$out/autoshift.yaml" > "$out/cluster-config-maps.values.yaml"
  yq 'select(.kind == "ApplicationSet") | .spec.generators[] | select(.git.files[0].path | test("Chart.yaml$")) | .git.template.spec.sources[0].helm.valuesObject' \
    "$out/autoshift.yaml" > "$out/policy.values.yaml"
  # The PolicyGenerator plugin env (POLICY_NAMESPACE, REMEDIATION, ...) from the kustomization generator.
  yq 'select(.kind == "ApplicationSet") | .spec.generators[] | select(.git.files[0].path | test("kustomization.yaml$")) | .git.template.spec.sources[0].plugin.env[] | .name + "=" + (.value | @sh)' \
    "$out/autoshift.yaml" > "$out/policygen.env"
  [[ -s "$out/policy.values.yaml" && -s "$out/policygen.env" ]] \
    || die "could not read the ApplicationSet from the rendered chart (is this git mode?)"
  echo "$out"
}

# Render one policy directory the way Argo CD would: PolicyGenerator dirs through pg-render.sh with
# the ApplicationSet's plugin env, Helm holdouts with the ApplicationSet's valuesObject.
render_policy() {
  local dir="$1" out="$2" name
  name="$(basename "$dir")"
  if [[ -f "$dir/kustomization.yaml" ]]; then
    ( set -a; source "$out/policygen.env"; set +a; "$ROOT/scripts/pg-render.sh" "$dir" )
  elif [[ -f "$dir/Chart.yaml" ]]; then
    local values="$out/policy.values.yaml"
    [[ -f "$out/$name.values.yaml" ]] && values="$out/$name.values.yaml"
    # Argo CD uses the Application name as the Helm release name.
    helm template "${RELEASE}-${name}" "$dir" -f "$values"
  else
    die "$dir has neither kustomization.yaml nor Chart.yaml"
  fi
}

apply_rendered() {
  local file="$1"
  [[ -s "$file" ]] || return 0
  # Policies and Placements need their CRDs, which exist; retry covers the webhook warming up.
  retry 120 "apply $(basename "$file")" -- k apply --server-side --force-conflicts -f "$file" \
    || k apply --server-side --force-conflicts -f "$file"
}

wait_compliant() {
  local policy="$1" want="$2" timeout="$3"
  retry "$timeout" "$policy $want" -- \
    bash -c "kubectl --context $CONTEXT -n $POLICY_NS get policies.policy.open-cluster-management.io $policy -o jsonpath='{.status.compliant}' | grep -qx $want"
}

# Render everything a profile applies into $WORK/render/<profile>/, with no cluster needed.
cmd_render() {
  need helm yq
  local prof out pol dir
  prof="$(profile_file "$1")"
  out="$(render_top "$prof")"
  render_policy "$ROOT/policies/stable/policy-foundation" "$out" > "$out/policy-foundation.yaml"
  helm template "${RELEASE}-cluster-labels" "$ROOT/policies/stable/cluster-labels" \
    -f "$out/cluster-labels.values.yaml" > "$out/cluster-labels.yaml"
  helm template "${RELEASE}-cluster-config-maps" "$ROOT/policies/stable/cluster-config-maps" \
    -f "$out/cluster-config-maps.values.yaml" > "$out/cluster-config-maps.yaml"
  while IFS= read -r pol; do
    [[ -z "$pol" ]] && continue
    dir="$(policy_dir "$pol")"
    render_policy "$dir" "$out" > "$out/policy-$pol.yaml" || die "rendering $pol failed"
  done < <(yq '.kindTest.policies[]?' "$prof")
  echo "$out"
}

# Every profile runs on a Red Hat Advanced Cluster Management hub, which needs the pull secret.
skipped() { [[ -z "${PULL_SECRET:-}" ]]; }

cmd_deploy() {
  need kubectl helm yq
  local prof out pol name hubset manifest
  prof="$(profile_file "$1")"; name="$(profile_name "$prof")"
  if skipped "$prof"; then
    warn "PULL_SECRET is not set (a fork pull request gets no secrets), so there is no hub: profile $name skipped"
    return 0
  fi

  group "Render the top-level chart with global.yaml, kind-hub.yaml and $name"
  out="$(cmd_render "$prof")"
  log "rendered into ${out#"$ROOT"/}"
  endgroup

  group "Apply the AutoShift foundation, labels and configs"
  apply_rendered "$out/policy-foundation.yaml"
  # On a real hub the installer places local-cluster in its clusterset. That is the one step the
  # values cannot do here: the cluster-set-assignment policy is itself placed by a label that
  # cluster-labels only stamps once the cluster is in a set.
  hubset="$(yq '.hubClusterSets | keys | .[0]' "$out/cluster-labels.values.yaml")"
  k label managedcluster local-cluster "cluster.open-cluster-management.io/clusterset=${hubset}" --overwrite >/dev/null
  apply_rendered "$out/cluster-labels.yaml"
  apply_rendered "$out/cluster-config-maps.yaml"
  wait_compliant policy-selfmanagedhub-labels Compliant 300 || { policy_details policy-selfmanagedhub-labels; die "cluster-labels did not apply"; }
  wait_compliant policy-cluster-configs Compliant 300 || { policy_details policy-cluster-configs; die "cluster-config-maps did not apply"; }
  retry 120 "local-cluster.rendered-config" -- k -n "$POLICY_NS" get configmap local-cluster.rendered-config
  log "local-cluster labels: $(k get managedcluster local-cluster -o json | yq -p json -o json -I0 '.metadata.labels | with_entries(select(.key | test("^autoshift.io/")))')"
  endgroup

  while IFS= read -r manifest; do
    [[ -z "$manifest" ]] && continue
    log "apply profile manifest $manifest"
    k apply --server-side --force-conflicts -f "$KIND_DIR/$manifest" >/dev/null
  done < <(yq '.kindTest.manifests[]?' "$prof")

  while IFS= read -r pol; do
    [[ -z "$pol" ]] && continue
    group "Apply policy $pol"
    yq -N '[.kind, .metadata.name] | join(" ")' "$out/policy-$pol.yaml" | sed 's/^/  /' >&2 || true
    apply_rendered "$out/policy-$pol.yaml"
    endgroup
  done < <(yq '.kindTest.policies[]?' "$prof")
}

# ---------------------------------------------------------------------------------------------
# verify
# ---------------------------------------------------------------------------------------------
run_check() {
  local prof="$1" i="$2" deadline="$3"
  local desc resource ns jp equals contains matches cmd
  desc="$(yq ".kindTest.checks[$i].name" "$prof")"
  resource="$(yq ".kindTest.checks[$i].resource" "$prof")"
  ns="$(yq ".kindTest.checks[$i].namespace // \"\"" "$prof")"
  jp="$(yq ".kindTest.checks[$i].jsonpath" "$prof")"
  equals="$(yq ".kindTest.checks[$i].equals // \"\"" "$prof")"
  contains="$(yq ".kindTest.checks[$i].contains // \"\"" "$prof")"
  matches="$(yq ".kindTest.checks[$i].matches // \"\"" "$prof")"
  ns="${ns//\$\{POLICY_NAMESPACE\}/$POLICY_NS}"
  local got="" remaining
  while :; do
    got="$(k ${ns:+-n "$ns"} get "$resource" -o "jsonpath=$jp" 2>/dev/null || true)"
    if [[ -n "$equals" && "$got" == "$equals" ]] \
      || [[ -n "$contains" && "$got" == *"$contains"* ]] \
      || [[ -n "$matches" && "$got" =~ $matches ]]; then
      log "PASS  $desc"
      return 0
    fi
    remaining=$(( deadline - $(date +%s) ))
    (( remaining > 0 )) || break
    sleep 5
  done
  log "FAIL  $desc"
  log "      $resource ${ns:+in $ns} $jp = '${got:0:300}'"
  log "      want ${equals:+equals '$equals'}${contains:+contains '$contains'}${matches:+matches /$matches/}"
  return 1
}

cmd_verify() {
  need kubectl yq
  local prof name timeout failed=0 pol state deadline n i
  prof="$(profile_file "$1")"; name="$(profile_name "$prof")"
  if skipped "$prof"; then return 0; fi
  timeout="$(yq ".kindTest.timeout // $DEFAULT_TIMEOUT" "$prof")"
  deadline=$(( $(date +%s) + timeout ))
  group "Verify $name"
  for state in Compliant NonCompliant; do
    while IFS= read -r pol; do
      [[ -z "$pol" ]] && continue
      local left=$(( deadline - $(date +%s) )); (( left < 5 )) && left=5
      if wait_compliant "$pol" "$state" "$left"; then
        log "PASS  $pol is $state"
      else
        log "FAIL  $pol is not $state: $(k -n "$POLICY_NS" get policies.policy.open-cluster-management.io "$pol" -o jsonpath='{.status.compliant}' 2>/dev/null || echo missing)"
        policy_details "$pol"
        failed=1
      fi
    done < <(yq ".kindTest.expect.$( [[ $state == Compliant ]] && echo compliant || echo nonCompliant )[]?" "$prof")
  done
  n="$(yq '.kindTest.checks | length' "$prof")"
  for (( i = 0; i < n; i++ )); do
    run_check "$prof" "$i" "$deadline" || failed=1
  done
  endgroup
  if (( failed )); then
    die "profile $name failed"
  fi
  log "profile $name passed"
}

# The messages the policy framework reports for one root policy, newest first.
policy_details() {
  local pol="$1"
  k -n local-cluster get policies.policy.open-cluster-management.io "${POLICY_NS}.${pol}" -o json 2>/dev/null \
    | yq -p json '.status.details[]? | "  " + .templateMeta.name + ": " + (.history[0].message // "no history")' >&2 || true
}

cmd_diagnose() {
  local dir="${1:-$WORK/diagnostics}"
  mkdir -p "$dir"
  log "writing diagnostics to $dir"
  k get managedcluster -o yaml > "$dir/managedclusters.yaml" 2>&1 || true
  k get policies.policy.open-cluster-management.io -A -o yaml > "$dir/policies.yaml" 2>&1 || true
  k get placements.cluster.open-cluster-management.io,placementdecisions.cluster.open-cluster-management.io -A -o yaml > "$dir/placements.yaml" 2>&1 || true
  k get configurationpolicies.policy.open-cluster-management.io,operatorpolicies.policy.open-cluster-management.io -A -o yaml > "$dir/template-policies.yaml" 2>&1 || true
  k -n "$POLICY_NS" get configmaps -o yaml > "$dir/policy-namespace-configmaps.yaml" 2>&1 || true
  k get subscriptions.operators.coreos.com,installplans.operators.coreos.com,clusterserviceversions.operators.coreos.com,catalogsources.operators.coreos.com,operatorgroups.operators.coreos.com -A -o yaml > "$dir/olm.yaml" 2>&1 || true
  k get pods -A -o wide > "$dir/pods.txt" 2>&1 || true
  k get events -A --sort-by=.lastTimestamp > "$dir/events.txt" 2>&1 || true
  k -n open-cluster-management-agent-addon logs -l app=config-policy-controller --tail=500 > "$dir/config-policy-controller.log" 2>&1 || true
  k -n open-cluster-management logs -l app=grc,component=ocm-policy-propagator --tail=500 > "$dir/governance-policy-propagator.log" 2>&1 || true
  k get multiclusterhubs.operator.open-cluster-management.io,multiclusterengines.multicluster.openshift.io -A -o yaml > "$dir/hub.yaml" 2>&1 || true
  k -n openshift-operator-lifecycle-manager logs deploy/catalog-operator --tail=300 > "$dir/catalog-operator.log" 2>&1 || true
  k -n openshift-operator-lifecycle-manager logs deploy/olm-operator --tail=300 > "$dir/olm-operator.log" 2>&1 || true
}

# ---------------------------------------------------------------------------------------------
# uninstall: remove what the profile installed through the policies' own teardown
# ---------------------------------------------------------------------------------------------
# Redeploys the profile with each operator label set to 'uninstall', and waits for the teardown
# policies from components/operator-uninstall to finish. remove-operator is an OperatorPolicy
# mustnothave, so Compliant means the Subscription and CSV are gone; operands-gone is the inform
# barrier that only goes Compliant once every operand is. This tests each policy's teardown and
# leaves the hub clean for the next profile. A profile opts out with kindTest.uninstall: false.
cmd_uninstall() {
  need kubectl yq
  local prof name timeout out dir rp prefix short pols=() failed=0 pol deadline left
  prof="$(profile_file "$1")"; name="$(profile_name "$prof")"
  if skipped "$prof"; then return 0; fi
  if [[ "$(yq '.kindTest.uninstall // true' "$prof")" == false ]]; then
    log "profile $name opts out of the uninstall step"; return 0
  fi
  timeout="$(yq ".kindTest.timeout // $DEFAULT_TIMEOUT" "$prof")"
  out="$WORK/uninstall/$name.yaml"; mkdir -p "$(dirname "$out")"
  cp "$prof" "$out"
  while IFS= read -r pol; do
    [[ -z "$pol" ]] && continue
    dir="$(policy_dir "$pol")"; rp="$dir/placement-remove-operator.yaml"
    [[ -f "$rp" ]] || { log "$pol has no teardown policies, nothing to uninstall"; continue; }
    prefix="$(sed -n "s/.*key: 'autoshift.io\/\([a-z0-9-]*\)'.*/\1/p" "$rp" | head -1)"
    short="$(sed -n 's/.*name: policy-\([a-z0-9-]*\)-remove-operator$/\1/p' "$dir/policy-generator-config.yaml" | head -1)"
    [[ -n "$prefix" && -n "$short" ]] || die "could not read the teardown label and policy names from $dir"
    P="$prefix" yq -i '.hubClusterSets.kind.labels[strenv(P)] = "uninstall"' "$out"
    pols+=("policy-$short-operands-gone" "policy-$short-remove-operator")
  done < <(yq '.kindTest.policies[]?' "$prof")
  (( ${#pols[@]} )) || { log "profile $name installs nothing with a teardown"; return 0; }

  cmd_deploy "$out" >/dev/null
  group "Uninstall $name"
  deadline=$(( $(date +%s) + timeout ))
  for pol in "${pols[@]}"; do
    left=$(( deadline - $(date +%s) )); (( left < 5 )) && left=5
    if wait_compliant "$pol" Compliant "$left"; then
      log "PASS  $pol is Compliant"
    else
      log "FAIL  $pol is not Compliant: $(k -n "$POLICY_NS" get policies.policy.open-cluster-management.io "$pol" -o jsonpath='{.status.compliant}' 2>/dev/null || echo missing)"
      policy_details "$pol"
      failed=1
    fi
  done
  endgroup
  (( failed )) && die "profile $name did not uninstall"
  log "profile $name uninstalled"
}

cmd_delete() { need minc; minc delete; }

cmd_run() {
  local prof
  prof="$(profile_file "$1")"
  cmd_cluster
  cmd_deploy "$prof"
  cmd_verify "$prof"
  cmd_uninstall "$prof"
}

main() {
  local cmd="${1:-}"; shift || true
  case "$cmd" in
    select)   cmd_select "$@" ;;
    tools)    cmd_tools ;;
    cluster)  cmd_cluster ;;
    render)   [[ $# -eq 1 ]] || die "usage: run.sh render PROFILE"; cmd_render "$1" ;;
    deploy)   [[ $# -eq 1 ]] || die "usage: run.sh deploy PROFILE"; cmd_deploy "$1" ;;
    verify)   [[ $# -eq 1 ]] || die "usage: run.sh verify PROFILE"; cmd_verify "$1" ;;
    uninstall) [[ $# -eq 1 ]] || die "usage: run.sh uninstall PROFILE"; cmd_uninstall "$1" ;;
    run)      [[ $# -eq 1 ]] || die "usage: run.sh run PROFILE"; cmd_run "$1" ;;
    diagnose) cmd_diagnose "$@" ;;
    delete)   cmd_delete ;;
    *) sed -n '2,21p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; [[ -z "$cmd" ]] || exit 1 ;;
  esac
}

# survey.sh sources this file for its functions, so run main only when executed.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
