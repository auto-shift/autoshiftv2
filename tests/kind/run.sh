#!/usr/bin/env bash
# End-to-end tests for AutoShift policies on MicroShift in a container (MINC), bootstrapped as a real
# hub: Red Hat Advanced Cluster Management and OpenShift GitOps from AutoShift's own bootstrap charts.
# A group is a folder in autoshift/values/e2e/ holding the values files a user writes. The autoshift
# Application deploys the checkout with global.yaml and the group's files, from a git server in the
# cluster, exactly as a real hub deploys from GitHub, and each policy is watched until it reaches the
# state the group's test.yaml expects.
#
# Usage: tests/kind/run.sh <command> [args]
#
#   select [BASE_REF]   Print the groups a change needs, as JSON. With no BASE_REF, every group.
#   tools               Install minc at the version in versions.env into $KIND_BIN.
#   cluster             Create the MINC cluster, add what MicroShift lacks, the pull secret and the
#                       catalogs, then bootstrap ACM and GitOps. Needs PULL_SECRET (registry.redhat.io).
#   render GROUP        Render the group's policies into $KIND_WORK_DIR/render/, with no cluster.
#   deploy GROUP        Push the checkout to the in-cluster git server and apply the autoshift
#                       Application, so OpenShift GitOps deploys AutoShift with the group's values.
#   verify GROUP        Wait for the group's expected compliance, then run its checks.
#   uninstall GROUP     Set each operator label to uninstall and wait for the teardown to finish.
#   run GROUP           cluster, deploy, verify and uninstall in one go.
#   diagnose [DIR]      Write cluster state to DIR (default $KIND_WORK_DIR/diagnostics).
#   delete              Delete the MINC cluster.
#
# GROUP is a folder in autoshift/values/e2e/, base among them, by name or path. See
# tests/kind/README.md for the group layout and how the values files fit in.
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
# Where the top-level chart, its ApplicationSet and Applications live: gitopsNamespace in the values.
GITOPS_NS="openshift-gitops"
WORK="${KIND_WORK_DIR:-$ROOT/.kind-e2e}"
KIND_BIN="${KIND_BIN:-$WORK/bin}"
E2E_DIR="$ROOT/autoshift/values/e2e"
GLOBAL_VALUES="$ROOT/autoshift/values/global.yaml"
DEFAULT_TIMEOUT="${KIND_TIMEOUT:-600}"
export PATH="$KIND_BIN:$PATH"

# Changes under these paths can alter every group's result, so they select all of them. A change
# under autoshift/values/e2e/ selects only the group whose folder it changes.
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


# A group is a folder in autoshift/values/e2e/, laid out like autoshift/values/ itself: an
# optional global.yaml, clustersets/*.yaml and clusters/*.yaml, the values files a user writes, plus
# test.yaml, what the test expects, which the chart never sees. GROUP is the folder's name or path.
group_dir() {
  local g="$1"
  [[ -d "$g" ]] || g="$E2E_DIR/$g"
  [[ -f "$g/test.yaml" && "$(basename "$g")" != _* ]] || die "no group $1 in autoshift/values/e2e/ (a folder with a test.yaml)"
  (cd "$g" && pwd)
}

group_name() { basename "$1"; }

# The group's values files, relative to its folder, in the order Argo CD layers them.
group_values() {
  local dir="$1" f
  [[ -f "$dir/global.yaml" ]] && echo global.yaml
  for f in "$dir"/clustersets/*.yaml "$dir"/clusters/*.yaml; do
    [[ -f "$f" ]] && echo "${f#"$dir"/}"
  done
  return 0
}

# The labels the group's clustersets turn on, one name per line.
group_labels() {
  local dir="$1" f
  for f in "$dir"/clustersets/*.yaml; do
    [[ -f "$f" ]] && yq '.hubClusterSets // {} | .[] | .labels // {} | to_entries | .[] | select(.value != "false" and .value != "") | .key' "$f"
  done | sort -u
}

# The hub clusterset the group's local-cluster joins: the first under hubClusterSets.
hub_set() { cat "$1"/clustersets/*.yaml | yq ea '. as $i ireduce ({}; . * $i) | .hubClusterSets | keys | .[0]'; }

# Every group, base first.
all_groups() {
  local d
  echo base
  for d in "$E2E_DIR"/*/; do
    d="${d%/}"
    [[ -f "$d/test.yaml" && "$(basename "$d")" != _* && "$(basename "$d")" != base ]] && basename "$d"
  done
  return 0
}

json_list() { if (( $# )); then printf '%s\n' "$@" | jq -R . | jq -s -c .; else echo '[]'; fi; }

policy_dir() {
  local name="$1" d
  for d in "$ROOT"/policies/*/"$name"; do
    [[ -d "$d" ]] && { echo "$d"; return; }
  done
  die "no policy directory named $name under policies/"
}

# Every policy directory the ApplicationSet would discover, by the same marker files.
all_policies() {
  local d
  for d in "$ROOT"/policies/*/*/; do
    [[ -f "$d/kustomization.yaml" || -f "$d/Chart.yaml" ]] && basename "$d"
  done
}

# The label that turns a policy on, without the autoshift.io/ prefix: the one named after its
# directory when a placement selects on it, else the one its placements select on most often.
# Others a placement names, such as a guard on another component, do not count.
policy_label() {
  local name="$1" keys
  keys="$(grep -ho "key: 'autoshift\.io/[a-z0-9-]*'" "$(policy_dir "$name")"/placement*.yaml 2>/dev/null \
    | sed "s#^key: 'autoshift\.io/##; s#'\$##" | grep -v -x -E 'self-managed|cluster-type' || true)"
  [[ -n "$keys" ]] || return 0
  if grep -qx "$name" <<<"$keys"; then echo "$name"; return; fi
  sort <<<"$keys" | uniq -c | sort -k1,1nr -k2 | awk 'NR == 1 {print $2}'
}

# The policies a group runs: those whose label (policy_label) the group file turns on.
# Every policy deploys, as on a real hub; these are the ones the group's labels place.
group_policies() {
  local dir="$1" pol l on
  on=" $(group_labels "$dir" | tr '\n' ' ') "
  while IFS= read -r pol; do
    l="$(policy_label "$pol")"
    if [[ -z "$l" ]]; then
      # No label of its own: it places on every hub, so every group deploys it and base owns it.
      [[ "$(group_name "$dir")" == base ]] && echo "$pol"
    elif [[ "$on" == *" $l "* ]]; then
      echo "$pol"
    fi
  done < <(all_policies)
  return 0
}

# ---------------------------------------------------------------------------------------------
# select: which groups a change needs
# ---------------------------------------------------------------------------------------------
# A changed policy selects the groups whose labels place it. A change under GLOBAL_PATHS selects
# every group, and a changed group file selects that group alone. A changed policy in no group is
# reported, with the reason from _untestable.yaml when it is listed there, and does not fail.
cmd_select() {
  need yq git jq
  local base="${1:-}" changed=() all=false f p g pol
  local groups=() selected=() uncovered=() listed=()
  mapfile -t groups < <(all_groups)

  if [[ -z "$base" ]]; then
    all=true
  else
    mapfile -t changed < <(git -C "$ROOT" diff --name-only "$base"...HEAD)
    for f in "${changed[@]}"; do
      [[ "$f" == autoshift/values/e2e/* ]] && continue
      for p in "${GLOBAL_PATHS[@]}"; do
        [[ "$f" == "$p"* ]] && all=true
      done
    done
  fi

  local changedPolicies=()
  for f in "${changed[@]}"; do
    [[ "$f" =~ ^policies/[^/]+/([^/]+)/ ]] && changedPolicies+=("${BASH_REMATCH[1]}")
  done
  (( ${#changedPolicies[@]} )) && mapfile -t changedPolicies < <(printf '%s\n' "${changedPolicies[@]}" | sort -u)

  local covered=" "
  for g in "${groups[@]}"; do
    local dir hit=$all pols
    dir="$(group_dir "$g")"
    pols=" $(group_policies "$dir" | tr '\n' ' ') "
    covered+="${pols# }"
    for f in "${changed[@]}"; do
      [[ "$f" == "autoshift/values/e2e/$g/"* ]] && hit=true
    done
    for pol in "${changedPolicies[@]}"; do
      [[ "$pols" == *" $pol "* ]] && hit=true
    done
    [[ $hit == true ]] && selected+=("$g")
  done

  for pol in "${changedPolicies[@]}"; do
    [[ "$covered" == *" $pol "* ]] && continue
    local why
    why="$(P="$pol" yq '(.untestable[strenv(P)] // .untested[strenv(P)]) // ""' "$E2E_DIR/_untestable.yaml")"
    if [[ -n "$why" ]]; then listed+=("$pol: $why"); else uncovered+=("$pol"); fi
  done

  printf '{"groups":%s,"listed":%s,"uncovered":%s}\n' \
    "$(json_list "${selected[@]}")" "$(json_list "${listed[@]}")" "$(json_list "${uncovered[@]}")"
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
  group "Install the OpenShift config, console and template APIs"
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
  # Two of the operator.openshift.io CRDs: the console operator's config, where operators register
  # console plugins, and the DNS operator's, which openshift-dns configures on every cluster. The
  # rest configure OpenShift operators MicroShift does not run. Nothing reconciles either here.
  files+=("$mod"/operator/v1/zz_generated.crd-manifests/0000_50_console_01_consoles.crd.yaml)
  files+=("$mod"/operator/v1/zz_generated.crd-manifests/0000_70_dns_00_dnses.crd.yaml)
  # The Template API, served by openshift-apiserver on OpenShift, with no CRD in openshift/api.
  files+=("$KIND_DIR/openshift/templates.yaml")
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
      # The community catalog, for a group that tests an upstream operator.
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
# render: what a group deploys, with no cluster
# ---------------------------------------------------------------------------------------------

# Render the top-level chart and pull out what each Argo CD Application would hand its chart.
render_top() {
  local dir="$1" out="$WORK/render/$(group_name "$1")" files=(-f "$GLOBAL_VALUES") f
  rm -rf "$out"; mkdir -p "$out"
  while IFS= read -r f; do files+=(-f "$dir/$f"); done < <(group_values "$dir")
  helm template "$RELEASE" "$ROOT/autoshift" "${files[@]}" > "$out/autoshift.yaml"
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

wait_compliant() {
  local policy="$1" want="$2" timeout="$3"
  retry "$timeout" "$policy $want" -- \
    bash -c "kubectl --context $CONTEXT -n $POLICY_NS get policies.policy.open-cluster-management.io $policy -o jsonpath='{.status.compliant}' | grep -qx $want"
}

# Render the group's policies into $WORK/render/<group>/, with no cluster: what OpenShift GitOps
# renders in the cluster, for reading here. The survey takes policy names from it.
cmd_render() {
  need helm yq
  local dir out pol
  dir="$(group_dir "$1")"
  out="$(render_top "$dir")"
  render_policy "$ROOT/policies/stable/policy-foundation" "$out" > "$out/policy-foundation.yaml"
  helm template "${RELEASE}-cluster-labels" "$ROOT/policies/stable/cluster-labels" \
    -f "$out/cluster-labels.values.yaml" > "$out/cluster-labels.yaml"
  helm template "${RELEASE}-cluster-config-maps" "$ROOT/policies/stable/cluster-config-maps" \
    -f "$out/cluster-config-maps.values.yaml" > "$out/cluster-config-maps.yaml"
  while IFS= read -r pol; do
    [[ -z "$pol" ]] && continue
    render_policy "$(policy_dir "$pol")" "$out" > "$out/policy-$pol.yaml" || die "rendering $pol failed"
  done < <(group_policies "$dir")
  echo "$out"
}

# ---------------------------------------------------------------------------------------------
# deploy: the autoshift Application, from a git server in the cluster
# ---------------------------------------------------------------------------------------------

# Every group runs on a Red Hat Advanced Cluster Management hub, which needs the pull secret.
skipped() { [[ -z "${PULL_SECRET:-}" ]]; }

# The git server OpenShift GitOps deploys from: openshift/git-server.yaml, inside the cluster.
GIT_NS=autoshift-e2e-git
GIT_URL="http://git-server.${GIT_NS}.svc:8080/autoshift.git"

git_server() {
  sed "s#GIT_SERVER_IMAGE#${GIT_SERVER_IMAGE}#" "$KIND_DIR/openshift/git-server.yaml" | k apply -f - >/dev/null
  k -n "$GIT_NS" rollout status deploy/git-server --timeout=300s >/dev/null || die "the git server did not start"
}

# Commit the working tree, uncommitted changes included, to the git server's main branch and print
# the commit id. Only what git would track goes in, so nothing gitignored (pull-secret.txt, .tools/,
# the work directory) reaches the cluster. EXTRA is an optional group folder from outside the
# checkout, such as one the survey writes, added at autoshift/values/e2e/_run/<name>/. Line endings are
# normalized as a commit to GitHub would store them, and a fixed author and date make the id depend
# on the content alone, so an unchanged tree redeploys the same revision. Earlier commits stay.
push_snapshot() {
  local extra="${1:-}" pod tarball="$WORK/snapshot.tar" stage="$WORK/snapshot-extra"
  git_server
  pod="$(k -n "$GIT_NS" get pod -l app=git-server -o name | head -1)"
  [[ -n "$pod" ]] || die "no git server pod"
  mkdir -p "$WORK"
  ( cd "$ROOT" && git ls-files -z -co --exclude-standard \
      | while IFS= read -r -d '' f; do
          [[ -f "$f" && "$f" != pull-secret.txt && "$f" != autoshift/values/e2e/_run/* ]] && printf '%s\0' "$f"
        done \
      | tar --null -T - -cf "$tarball" )
  if [[ -n "$extra" ]]; then
    rm -rf "$stage"; mkdir -p "$stage/autoshift/values/e2e/_run"
    cp -r "$extra" "$stage/autoshift/values/e2e/_run/$(basename "$extra")"
    tar -rf "$tarball" -C "$stage" "autoshift/values/e2e/_run/$(basename "$extra")"
  fi
  k -n "$GIT_NS" exec -i "$pod" -- sh -ec '
      export HOME=/tmp GIT_AUTHOR_NAME=e2e GIT_AUTHOR_EMAIL=e2e@localhost GIT_AUTHOR_DATE=2000-01-01T00:00:00Z \
        GIT_COMMITTER_NAME=e2e GIT_COMMITTER_EMAIL=e2e@localhost GIT_COMMITTER_DATE=2000-01-01T00:00:00Z
      rm -rf /tmp/w && mkdir /tmp/w && tar -xf - -C /tmp/w && cd /tmp/w
      git init -q -b main && git -c core.autocrlf=input -c core.safecrlf=false add -A && git commit -q -m snapshot
      [ -d /srv/git/autoshift.git ] || git init -q --bare -b main /srv/git/autoshift.git
      git push -q -f /srv/git/autoshift.git main
      git rev-parse HEAD' < "$tarball"
}

# The Application a user creates in the quick start: global.yaml, then the group folder's values
# files. REL is the folder's path under autoshift/. OVERRIDES is a values file whose contents go in
# as valuesObject, which Argo CD layers over the valueFiles: the uninstall step sets the operator
# labels to uninstall through it.
autoshift_application() {
  local repo="$1" rev="$2" dir="$3" rel="$4" overrides="${5:-}" f
  local files=("values/global.yaml")
  while IFS= read -r f; do files+=("$rel/$f"); done < <(group_values "$dir")
  cat <<YAML
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: ${RELEASE}
  namespace: ${GITOPS_NS}
  labels:
    velero.io/exclude-from-backup: "true"
spec:
  project: default
  destination:
    namespace: ${GITOPS_NS}
    server: https://kubernetes.default.svc
  source:
    path: autoshift
    repoURL: ${repo}
    targetRevision: ${rev}
    helm:
      valueFiles:
$(printf '        - %s\n' "${files[@]}")
      parameters:
        - name: autoshiftGitRepo
          value: \$ARGOCD_APP_SOURCE_REPO_URL
        - name: autoshiftGitBranchTag
          value: \$ARGOCD_APP_SOURCE_TARGET_REVISION
$( [[ -n "$overrides" ]] && { echo "      valuesObject:"; yq -o yaml '.' "$overrides" | sed 's/^/        /'; } )
  syncPolicy:
    automated:
      prune: false
      selfHeal: true
YAML
}

# Wait for the autoshift Application and every Application it generates to sync the revision under
# test. A render error in the PolicyGenerator plugin or a failed sync shows up here, as itself.
wait_synced() {
  local rev="$1" want="$2" timeout="$3" end got
  end=$(( $(date +%s) + timeout ))
  while :; do
    got="$(k -n "$GITOPS_NS" get applications.argoproj.io -o json 2>/dev/null \
      | jq --arg rev "$rev" --arg top "$RELEASE" '[.items[] | select(.metadata.name == $top or .metadata.labels.app == ($top + "-policies"))
          | select(.status.sync.status == "Synced" and (.status.sync.revision // .status.sync.revisions[0]) == $rev)] | length' 2>/dev/null || echo 0)"
    (( got >= want )) && { log "$got Applications synced at ${rev:0:12}"; return 0; }
    (( $(date +%s) < end )) || break
    sleep 10
  done
  log "only $got of $want Applications synced at ${rev:0:12}; the ones that are not:"
  k -n "$GITOPS_NS" get applications.argoproj.io -o json \
    | jq -r --arg rev "$rev" --arg top "$RELEASE" '.items[] | select(.metadata.name == $top or .metadata.labels.app == ($top + "-policies"))
        | select(.status.sync.status != "Synced" or (.status.sync.revision // .status.sync.revisions[0]) != $rev)
        | "  \(.metadata.name): \(.status.sync.status // "-") \(.status.health.status // "-")"
        + ([.status.conditions[]? | " \(.type): \(.message)"] | join(""))
        + (if (.status.operationState.phase // "Succeeded") == "Succeeded" then "" else " \(.status.operationState.message // "")" end)' >&2
  return 1
}

# ---------------------------------------------------------------------------------------------
# spokes: managed clusters a group imports into the hub
# ---------------------------------------------------------------------------------------------

# A spoke is a second MicroShift container, started from the hub's own image the way minc starts
# the hub, under its own name, hostname and API port: minc has a setting for none of them. The
# hub is reachable from it on the Podman network at the hub container's IP, which the hub's
# serving certificate names, and a KlusterletConfig points the spoke's agent there instead of at
# the hub's 127.0.0.1.nip.io URL, which inside the spoke is the spoke itself.
spoke_container() { echo "microshift-$1"; }
spoke_kubeconfig() { echo "$WORK/spoke-$1.kubeconfig"; }
spoke_k() { local name="$1"; shift; kubectl --kubeconfig "$(spoke_kubeconfig "$name")" --context "$name" "$@"; }

create_spoke() {
  local name="$1" index="$2" c image tmp port host
  c="$(spoke_container "$name")"; port=$(( 7443 + index )); host="127.0.0.$(( 2 + index )).nip.io"
  if ! sudo podman container exists "$c"; then
    group "Start spoke $name ($host, API on port $port)"
    image="$(sudo podman inspect microshift --format '{{.ImageName}}')"
    sudo podman run -d --privileged --security-opt unmask=all --name "$c" --hostname "$host" \
      -p "127.0.0.1:${port}:6443" -v /var -v /var/lib/containers/storage:/host-container \
      "$image" /sbin/init >/dev/null
    endgroup
  fi
  sudo podman update --pids-limit "$MINC_PIDS_LIMIT" "$c" >/dev/null
  # The klusterlet's images come from registry.redhat.io, as on the hub.
  if ! sudo podman exec "$c" test -f /etc/crio/openshift-pull-secret; then
    tmp="$(mktemp)"; chmod 600 "$tmp"; printf '%s' "$PULL_SECRET" > "$tmp"
    sudo podman cp "$tmp" "$c:/etc/crio/openshift-pull-secret"; rm -f "$tmp"
    sudo podman exec "$c" chmod 600 /etc/crio/openshift-pull-secret
    printf '[crio.image]\npull_progress_timeout = "2m"\n' \
      | sudo podman exec -i "$c" sh -c 'cat > /etc/crio/crio.conf.d/20-autoshift-e2e.conf'
    sudo podman exec "$c" systemctl restart crio
  fi
  retry 900 "spoke $name kubeconfig" -- sudo podman exec "$c" test -f /var/lib/microshift/resources/kubeadmin/kubeconfig
  mkdir -p "$WORK"
  # The spoke's own kubeconfig file, its context named after the spoke, so the hub's installers run
  # against it unchanged with KUBECONFIG and CONTEXT set.
  sudo podman exec "$c" cat /var/lib/microshift/resources/kubeadmin/kubeconfig \
    | sed "s#https://localhost:6443#https://localhost:${port}#" \
    | NAME="$name" yq '.contexts[0].name = strenv(NAME) | .current-context = strenv(NAME)' > "$(spoke_kubeconfig "$name")"
  chmod 600 "$(spoke_kubeconfig "$name")"
  retry 600 "spoke $name node Ready" -- \
    bash -c "kubectl --kubeconfig $(spoke_kubeconfig "$name") get nodes -o jsonpath='{.items[0].status.conditions[?(@.type==\"Ready\")].status}' | grep -qx True"
}

# Import the spoke as a user imports a cluster: a ManagedCluster, the policy addons through a
# KlusterletAddonConfig, and ACM's generated import manifests applied to the spoke. No autoshift.io
# label is set: the clusterset and every label come from the group's values.
import_spoke() {
  local name="$1" hub_ip
  hub_ip="$(sudo podman inspect microshift --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')"
  group "Import spoke $name into the hub"
  k apply -f - >/dev/null <<YAML
apiVersion: config.open-cluster-management.io/v1alpha1
kind: KlusterletConfig
metadata:
  name: autoshift-e2e-spoke
spec:
  hubKubeAPIServerConfig:
    url: https://${hub_ip}:6443
    serverVerificationStrategy: UseAutoDetectedCABundle
---
apiVersion: cluster.open-cluster-management.io/v1
kind: ManagedCluster
metadata:
  name: ${name}
  annotations:
    agent.open-cluster-management.io/klusterlet-config: autoshift-e2e-spoke
spec:
  hubAcceptsClient: true
YAML
  retry 300 "namespace $name" -- k get namespace "$name"
  k apply -f - >/dev/null <<YAML
apiVersion: agent.open-cluster-management.io/v1
kind: KlusterletAddonConfig
metadata:
  name: ${name}
  namespace: ${name}
spec:
  clusterName: ${name}
  clusterNamespace: ${name}
  applicationManager:
    enabled: false
  certPolicyController:
    enabled: false
  policyController:
    enabled: true
  searchCollector:
    enabled: false
YAML
  retry 300 "import secret for $name" -- k -n "$name" get secret "$name-import"
  k -n "$name" get secret "$name-import" -o jsonpath='{.data.crds\.yaml}' | base64 -d | spoke_k "$name" apply -f - >/dev/null
  retry 120 "klusterlet CRD on $name" -- spoke_k "$name" get crd klusterlets.operator.open-cluster-management.io
  k -n "$name" get secret "$name-import" -o jsonpath='{.data.import\.yaml}' | base64 -d | spoke_k "$name" apply -f - >/dev/null
  retry 900 "spoke $name Available" -- \
    bash -c "kubectl --context $CONTEXT get managedcluster $name -o jsonpath='{.status.conditions[?(@.type==\"ManagedClusterConditionAvailable\")].status}' | grep -qx True"
  local addon
  for addon in governance-policy-framework config-policy-controller; do
    retry 900 "$addon on $name" -- \
      bash -c "kubectl --context $CONTEXT -n $name get managedclusteraddon $addon -o jsonpath='{.status.conditions[?(@.type==\"Available\")].status}' | grep -qx True"
  done
  endgroup
}

group_spokes() { yq '.spokes[]?' "$1/test.yaml"; }

# The clusterset a spoke's cluster file names, which cluster-set-assignment puts it in.
spoke_set() { cat "$1"/clusters/*.yaml | yq ea ". as \$i ireduce ({}; . * \$i) | .clusters[\"$2\"].config.clusterSet // \"\""; }

cmd_spokes() {
  local dir="$1" name i=0
  while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    create_spoke "$name" "$i"
    # What MicroShift lacks and an OpenShift spoke serves, as on the hub.
    ( export KUBECONFIG="$(spoke_kubeconfig "$name")" CONTEXT="$name"; install_monitoring_crds; install_openshift_apis )
    import_spoke "$name"
    i=$(( i + 1 ))
  done < <(group_spokes "$dir")
}

# Deploy a group the way a real hub deploys AutoShift: the autoshift Application from git, which
# installs the top-level chart, whose ApplicationSet OpenShift GitOps syncs through the
# PolicyGenerator plugin. Every policy deploys, as on a hub; the group's labels decide which place.
# AUTOSHIFT_GIT_REPO and AUTOSHIFT_GIT_REVISION (a commit id) deploy from another repository, such
# as the branch on GitHub, instead of the checkout; the group file must then be in that commit.
cmd_deploy() {
  need kubectl yq jq git
  local dir name repo rev rel manifest want overrides="${2:-}" extra="" excluded
  dir="$(group_dir "$1")"; name="$(group_name "$dir")"
  if skipped; then
    warn "PULL_SECRET is not set (a fork pull request gets no secrets), so there is no hub: group $name skipped"
    return 0
  fi
  case "$dir" in
    "$E2E_DIR"/*) rel="values/e2e/$name" ;;
    *) extra="$dir"; rel="values/e2e/_run/$name" ;;
  esac

  group "Push the checkout to the git server OpenShift GitOps deploys from"
  if [[ -n "${AUTOSHIFT_GIT_REPO:-}" ]]; then
    [[ -z "$extra" ]] || die "a group folder outside the checkout needs the in-cluster git server"
    repo="$AUTOSHIFT_GIT_REPO"; rev="${AUTOSHIFT_GIT_REVISION:?set AUTOSHIFT_GIT_REVISION to a commit id}"
  else
    repo="$GIT_URL"; rev="$(push_snapshot "$extra")" || die "could not push the checkout to the git server"
  fi
  log "deploying $repo at $rev"
  endgroup

  while IFS= read -r manifest; do
    [[ -z "$manifest" ]] && continue
    log "apply group manifest $manifest"
    k apply --server-side --force-conflicts -f "$KIND_DIR/$manifest" >/dev/null
  done < <(yq '.manifests[]?' "$dir/test.yaml")

  # Spokes join first: cluster-set-assignment stamps only a cluster that is registered.
  cmd_spokes "$dir"

  group "Apply the autoshift Application with global.yaml and the $name folder"
  mkdir -p "$WORK/deploy"
  autoshift_application "$repo" "$rev" "$dir" "$rel" "$overrides" > "$WORK/deploy/$name.application.yaml"
  k apply -f "$WORK/deploy/$name.application.yaml" >/dev/null || die "could not apply the autoshift Application"
  # The autoshift Application, plus one Application per policy directory: the ApplicationSet's, and
  # the dedicated cluster-labels and cluster-config-maps ones.
  # excludePolicies, from global.yaml or the group's own, leaves some out.
  local globals=("$GLOBAL_VALUES")
  [[ -f "$dir/global.yaml" ]] && globals+=("$dir/global.yaml")
  excluded="$(yq ea '. as $d ireduce ([]; . + ($d.excludePolicies // [])) | unique | length' "${globals[@]}")"
  want=$(( 1 + $(all_policies | wc -l) - excluded ))
  wait_synced "$rev" "$want" "${SYNC_TIMEOUT:-1200}" || die "OpenShift GitOps did not sync group $name"
  endgroup

  group "Wait for the labels and configs"
  wait_compliant policy-selfmanagedhub-labels Compliant 300 || { policy_details policy-selfmanagedhub-labels; die "cluster-labels did not apply"; }
  wait_compliant policy-cluster-configs Compliant 300 || { policy_details policy-cluster-configs; die "cluster-config-maps did not apply"; }
  # clusters/local-cluster.yaml names the clusterset, and cluster-set-assignment puts it there.
  retry 300 "local-cluster in clusterset $(hub_set "$dir")" -- \
    bash -c "kubectl --context $CONTEXT get managedcluster local-cluster -o jsonpath='{.metadata.labels.cluster\\.open-cluster-management\\.io/clusterset}' | grep -qx '$(hub_set "$dir")'" \
    || die "local-cluster did not join clusterset $(hub_set "$dir")"
  retry 120 "local-cluster.rendered-config" -- k -n "$POLICY_NS" get configmap local-cluster.rendered-config
  log "local-cluster labels: $(k get managedcluster local-cluster -o json | yq -p json -o json -I0 '.metadata.labels | with_entries(select(.key | test("^autoshift.io/")))')"
  local spoke set
  while IFS= read -r spoke; do
    [[ -z "$spoke" ]] && continue
    set="$(spoke_set "$dir" "$spoke")"
    [[ -n "$set" ]] || die "spoke $spoke has no config.clusterSet in $dir/clusters/"
    retry 300 "$spoke in clusterset $set" -- \
      bash -c "kubectl --context $CONTEXT get managedcluster $spoke -o jsonpath='{.metadata.labels.cluster\\.open-cluster-management\\.io/clusterset}' | grep -qx '$set'" \
      || die "spoke $spoke did not join clusterset $set"
    retry 120 "$spoke.rendered-config" -- k -n "$POLICY_NS" get configmap "$spoke.rendered-config"
  done < <(group_spokes "$dir")
  endgroup
}

# ---------------------------------------------------------------------------------------------
# verify
# ---------------------------------------------------------------------------------------------
run_check() {
  local file="$1" i="$2" deadline="$3"
  local desc resource ns jp equals contains matches cmd
  desc="$(yq ".checks[$i].name" "$file")"
  resource="$(yq ".checks[$i].resource" "$file")"
  ns="$(yq ".checks[$i].namespace // \"\"" "$file")"
  jp="$(yq ".checks[$i].jsonpath" "$file")"
  equals="$(yq ".checks[$i].equals // \"\"" "$file")"
  contains="$(yq ".checks[$i].contains // \"\"" "$file")"
  matches="$(yq ".checks[$i].matches // \"\"" "$file")"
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
  local file name timeout failed=0 pol state deadline n i
  file="$(group_dir "$1")/test.yaml"; name="$(group_name "$(group_dir "$1")")"
  if skipped; then return 0; fi
  timeout="$(yq ".timeout // $DEFAULT_TIMEOUT" "$file")"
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
    done < <(yq ".expect.$( [[ $state == Compliant ]] && echo compliant || echo nonCompliant )[]?" "$file")
  done
  n="$(yq '.checks | length' "$file")"
  for (( i = 0; i < n; i++ )); do
    run_check "$file" "$i" "$deadline" || failed=1
  done
  endgroup
  if (( failed )); then
    die "group $name failed"
  fi
  log "group $name passed"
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
  k -n "$GITOPS_NS" get applicationsets.argoproj.io,applications.argoproj.io -o yaml > "$dir/argocd-applications.yaml" 2>&1 || true
  k -n "$GITOPS_NS" logs -l app.kubernetes.io/name=infra-gitops-repo-server -c policy-generator --tail=300 > "$dir/policy-generator-plugin.log" 2>&1 || true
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
# uninstall: remove what the group installed through the policies' own teardown
# ---------------------------------------------------------------------------------------------
# Redeploys the group with each operator label set to 'uninstall', through the autoshift
# Application's valuesObject, and waits for the teardown policies from components/operator-uninstall
# to finish. remove-operator is an OperatorPolicy mustnothave, so Compliant means the Subscription
# and CSV are gone; operands-gone is the inform barrier that only goes Compliant once every operand
# is. This tests each policy's teardown and leaves the hub clean for the next group. A policy whose
# teardown cannot finish on MicroShift is listed under e2e.uninstall.skip, with the reason in
# _untestable.yaml.
cmd_uninstall() {
  need kubectl yq
  local gdir file name timeout overrides dir rp prefix short pols=() prefixes=() failed=0 pol deadline left skip set
  gdir="$(group_dir "$1")"; file="$gdir/test.yaml"; name="$(group_name "$gdir")"; set="$(hub_set "$gdir")"
  if skipped; then return 0; fi
  timeout="$(yq ".timeout // $DEFAULT_TIMEOUT" "$file")"
  skip=" $(yq '.uninstall.skip[]?' "$file" | tr '\n' ' ') "
  overrides="$WORK/uninstall/$name.yaml"; mkdir -p "$(dirname "$overrides")"
  echo '{}' > "$overrides"
  while IFS= read -r pol; do
    [[ -z "$pol" ]] && continue
    if [[ "$skip" == *" $pol "* ]]; then log "$pol: uninstall skipped, its teardown cannot finish on MicroShift"; continue; fi
    dir="$(policy_dir "$pol")"; rp="$dir/placement-remove-operator.yaml"
    [[ -f "$rp" ]] || { log "$pol has no teardown policies, nothing to uninstall"; continue; }
    prefix="$(sed -n "s/.*key: 'autoshift.io\/\([a-z0-9-]*\)'.*/\1/p" "$rp" | head -1)"
    short="$(sed -n 's/.*name: policy-\([a-z0-9-]*\)-remove-operator$/\1/p' "$dir/policy-generator-config.yaml" | head -1)"
    [[ -n "$prefix" && -n "$short" ]] || die "could not read the teardown label and policy names from $dir"
    S="$set" P="$prefix" yq -i '.hubClusterSets[strenv(S)].labels[strenv(P)] = "uninstall"' "$overrides"
    prefixes+=("$prefix")
    pols+=("policy-$short-operands-gone" "policy-$short-remove-operator")
  done < <(group_policies "$gdir")
  (( ${#pols[@]} )) || { log "group $name installs nothing with a teardown"; return 0; }

  cmd_deploy "$gdir" "$overrides" >/dev/null
  group "Uninstall $name"
  for prefix in "${prefixes[@]}"; do
    retry 300 "autoshift.io/$prefix=uninstall on local-cluster" -- \
      bash -c "kubectl --context $CONTEXT get managedcluster local-cluster -o jsonpath='{.metadata.labels.autoshift\.io/$prefix}' | grep -qx uninstall" \
      || die "the uninstall label for $prefix never reached local-cluster"
  done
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
  (( failed )) && die "group $name did not uninstall"
  log "group $name uninstalled"
}

cmd_delete() {
  need minc
  local c
  for c in $(sudo podman ps -a --format '{{.Names}}' | grep '^microshift-' || true); do
    log "delete spoke container $c"; sudo podman rm -f -v "$c" >/dev/null
  done
  minc delete
}

cmd_run() {
  local dir
  dir="$(group_dir "$1")"
  cmd_cluster
  cmd_deploy "$dir"
  cmd_verify "$dir"
  cmd_uninstall "$dir"
}

main() {
  local cmd="${1:-}"; shift || true
  case "$cmd" in
    select)   cmd_select "$@" ;;
    tools)    cmd_tools ;;
    cluster)  cmd_cluster ;;
    render)   [[ $# -eq 1 ]] || die "usage: run.sh render GROUP"; cmd_render "$1" ;;
    deploy)   [[ $# -eq 1 ]] || die "usage: run.sh deploy GROUP"; cmd_deploy "$1" ;;
    verify)   [[ $# -eq 1 ]] || die "usage: run.sh verify GROUP"; cmd_verify "$1" ;;
    uninstall) [[ $# -eq 1 ]] || die "usage: run.sh uninstall GROUP"; cmd_uninstall "$1" ;;
    run)      [[ $# -eq 1 ]] || die "usage: run.sh run GROUP"; cmd_run "$1" ;;
    diagnose) cmd_diagnose "$@" ;;
    delete)   cmd_delete ;;
    *) sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; [[ -z "$cmd" ]] || exit 1 ;;
  esac
}

# survey.sh sources this file for its functions, so run main only when executed.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
