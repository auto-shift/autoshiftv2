#!/usr/bin/env bash
# Kind end-to-end tests for AutoShift policies: a kind cluster with OLM and the Open Cluster
# Management governance policy framework, where a policy is rendered from the same values files a
# real hub uses, applied, and watched until it reaches the state its profile expects.
#
# Usage: tests/kind/run.sh <command> [args]
#
#   select [BASE_REF]   Print the profiles a change needs, as JSON. With no BASE_REF, every profile.
#   tools               Install kind and clusteradm at the versions in versions.env into $KIND_BIN.
#   cluster             Create the kind cluster, then install OLM and the policy framework.
#   catalogs [PROFILE]  Add the Red Hat catalogs when PULL_SECRET holds a registry.redhat.io secret
#                       (and, given PROFILE, only when that profile sets kindTest.catalog: redhat).
#   render PROFILE      Render what PROFILE applies into $KIND_WORK_DIR/render/, with no cluster.
#   deploy PROFILE      Render and apply the AutoShift foundation, labels, configs and the profile's policies.
#   verify PROFILE      Wait for the profile's expected compliance, then run its checks.
#   run PROFILE         cluster, catalogs, deploy and verify in one go.
#   diagnose [DIR]      Write cluster state to DIR (default $KIND_WORK_DIR/diagnostics).
#   delete              Delete the kind cluster.
#
# PROFILE is a name in tests/kind/profiles/ (without .yaml) or a path to a values file.
# See tests/kind/README.md for the profile format and how the values files fit in.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
KIND_DIR="$ROOT/tests/kind"
# shellcheck source=versions.env
source "$KIND_DIR/versions.env"

CLUSTER="${KIND_CLUSTER_NAME:-autoshift-e2e}"
CONTEXT="kind-${CLUSTER}"
# The release name sets the policy namespace (policies-<release>). 9 characters keeps it inside the
# naming validator's limit, the same reason the validation suite uses "autoshift".
RELEASE="${AUTOSHIFT_RELEASE:-autoshift}"
POLICY_NS="policies-${RELEASE}"
WORK="${KIND_WORK_DIR:-$ROOT/.kind-e2e}"
KIND_BIN="${KIND_BIN:-$WORK/bin}"
KIND_CONFIG="${KIND_CONFIG:-$KIND_DIR/kind-config.yaml}"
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
  need go
  mkdir -p "$KIND_BIN"
  GOBIN="$KIND_BIN" go install "sigs.k8s.io/kind@${KIND_VERSION}"
  GOBIN="$KIND_BIN" go install "open-cluster-management.io/clusteradm/cmd/clusteradm@${OCM_VERSION}"
  kind version
  clusteradm version 2>/dev/null | head -1
}

install_olm() {
  group "Install OLM ${OLM_VERSION}"
  # The quickstart manifests pin an image that predates gzip bundle unpacking, so OLM is installed
  # from its own chart at the release tag. The Go module proxy serves the chart, so this needs
  # no GitHub release download.
  local mod chart img="quay.io/operator-framework/olm:${OLM_VERSION}"
  mkdir -p "$WORK/gomod"
  mod="$(cd "$WORK/gomod" && GOFLAGS=-mod=mod go mod download -json \
    "github.com/operator-framework/operator-lifecycle-manager@${OLM_VERSION}" | yq -p json '.Dir')"
  chart="$mod/deploy/chart"
  [[ -d "$chart" ]] || die "OLM chart not found in $mod"

  # openshift-marketplace is the global catalog namespace, as on OpenShift, so the source-namespace
  # labels AutoShift policies default to resolve unchanged, for the community catalog too.
  k create namespace openshift-marketplace --dry-run=client -o yaml | k apply -f - >/dev/null
  k apply --server-side --force-conflicts -f "$chart/crds" >/dev/null
  k wait --for=condition=Established crd --all --timeout=120s >/dev/null
  helm template olm "$chart" \
    --set namespace=olm --set catalog_namespace=openshift-marketplace --set operator_namespace=operators \
    --set olm.image.ref="$img" --set catalog.image.ref="$img" --set package.image.ref="$img" \
    --set olm.image.pullPolicy=IfNotPresent --set catalog.image.pullPolicy=IfNotPresent \
    --set package.image.pullPolicy=IfNotPresent --set package.replicaCount=1 \
    | k apply --server-side --force-conflicts -f - >/dev/null
  k -n olm rollout status deploy/olm-operator --timeout=300s
  k -n olm rollout status deploy/catalog-operator --timeout=300s
  retry 300 "packageserver CSV" -- \
    bash -c "kubectl --context $CONTEXT -n olm get csv packageserver -o jsonpath='{.status.phase}' | grep -qx Succeeded"
  retry 600 "operatorhubio-catalog ready" -- \
    bash -c "kubectl --context $CONTEXT -n openshift-marketplace get catalogsource operatorhubio-catalog -o jsonpath='{.status.connectionState.lastObservedState}' | grep -qx READY"
  endgroup
}

install_ocm() {
  group "Install Open Cluster Management ${OCM_VERSION} and the policy framework"
  local bundle="${OCM_VERSION#v}" token server
  clusteradm init --wait --context "$CONTEXT" --bundle-version "$bundle" >/dev/null
  token="$(clusteradm get token --context "$CONTEXT" -o json | yq -p json '.["hub-token"]')"
  # Join through the API server address in the kubeconfig, which this host can reach under Docker and
  # rootless Podman alike; a node's container IP is not reachable from the host under rootless
  # Podman. --force-internal-endpoint-lookup makes the klusterlet use the in-cluster address instead.
  server="$(k config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
  clusteradm join --context "$CONTEXT" --hub-token "$token" --hub-apiserver "$server" \
    --cluster-name local-cluster --bundle-version "$bundle" --force-internal-endpoint-lookup \
    --wait >/dev/null
  retry 300 "local-cluster CSR" -- clusteradm accept --context "$CONTEXT" --clusters local-cluster
  retry 300 "local-cluster joined" -- \
    bash -c "kubectl --context $CONTEXT get managedcluster local-cluster -o jsonpath='{.status.conditions[?(@.type==\"ManagedClusterJoined\")].status}' | grep -qx True"
  clusteradm install hub-addon --context "$CONTEXT" --names governance-policy-framework \
    --bundle-version "$bundle" >/dev/null
  clusteradm addon enable --context "$CONTEXT" --names governance-policy-framework \
    --clusters local-cluster >/dev/null
  clusteradm addon enable --context "$CONTEXT" --names config-policy-controller \
    --clusters local-cluster >/dev/null
  retry 600 "policy add-ons available" -- bash -c "
    for a in governance-policy-framework config-policy-controller; do
      kubectl --context $CONTEXT -n local-cluster get managedclusteraddon \$a \
        -o jsonpath='{.status.conditions[?(@.type==\"Available\")].status}' | grep -qx True || exit 1
    done"
  endgroup
}

cmd_cluster() {
  need kind kubectl helm clusteradm yq go docker
  mkdir -p "$WORK"
  if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
    log "kind cluster $CLUSTER already exists; reusing it"
  else
    group "Create kind cluster $CLUSTER"
    kind create cluster --name "$CLUSTER" --config "$KIND_CONFIG" \
      ${KIND_NODE_IMAGE:+--image "$KIND_NODE_IMAGE"} --wait 180s
    endgroup
  fi
  install_olm
  install_ocm
}

# Red Hat catalogs need a registry.redhat.io pull secret. The secret goes to the catalog pods and to
# the kubelet, which pulls the operator images. A fork pull request gets no secrets, so profiles
# that need these catalogs are skipped there and say so.
cmd_catalogs() {
  if [[ -n "${1:-}" && "$(yq '.kindTest.catalog // "community"' "$(profile_file "$1")")" != "redhat" ]]; then
    log "profile $1 uses the community catalog: no Red Hat catalogs needed"
    return 0
  fi
  if [[ -z "${PULL_SECRET:-}" ]]; then
    log "PULL_SECRET is not set: only the community catalog (operatorhubio-catalog) is available"
    return 0
  fi
  group "Add the Red Hat catalogs"
  local ocp node
  ocp="$(yq '.inputs.openshift' "$ROOT/versions.yaml")"
  printf '%s' "$PULL_SECRET" > "$WORK/pull-secret.json"
  chmod 600 "$WORK/pull-secret.json"
  for node in $(kind get nodes --name "$CLUSTER"); do
    docker cp "$WORK/pull-secret.json" "$node:/var/lib/kubelet/config.json"
    docker exec "$node" systemctl restart kubelet
  done
  k -n openshift-marketplace create secret generic redhat-pull-secret --type=kubernetes.io/dockerconfigjson \
    --from-file=.dockerconfigjson="$WORK/pull-secret.json" --dry-run=client -o yaml | k apply -f - >/dev/null
  rm -f "$WORK/pull-secret.json"
  local name index
  for name in redhat-operators certified-operators; do
    case "$name" in
      redhat-operators)    index="registry.redhat.io/redhat/redhat-operator-index:v${ocp}" ;;
      certified-operators) index="registry.redhat.io/redhat/certified-operator-index:v${ocp}" ;;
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
  for name in redhat-operators certified-operators; do
    retry 900 "$name ready" -- \
      bash -c "kubectl --context $CONTEXT -n openshift-marketplace get catalogsource $name -o jsonpath='{.status.connectionState.lastObservedState}' | grep -qx READY"
  done
  endgroup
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

skipped() {
  local prof="$1"
  [[ "$(yq '.kindTest.catalog // "community"' "$prof")" == "redhat" && -z "${PULL_SECRET:-}" ]]
}

cmd_deploy() {
  need kubectl helm yq
  local prof out pol name hubset manifest
  prof="$(profile_file "$1")"; name="$(profile_name "$prof")"
  if skipped "$prof"; then
    warn "profile $name needs the Red Hat catalogs and PULL_SECRET is not set (a fork pull request gets no secrets): skipped"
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
  k -n open-cluster-management-hub logs -l app=governance-policy-propagator --tail=500 > "$dir/governance-policy-propagator.log" 2>&1 || true
  k -n olm logs deploy/catalog-operator --tail=300 > "$dir/catalog-operator.log" 2>&1 || true
  k -n olm logs deploy/olm-operator --tail=300 > "$dir/olm-operator.log" 2>&1 || true
}

cmd_delete() { need kind; kind delete cluster --name "$CLUSTER"; }

cmd_run() {
  local prof
  prof="$(profile_file "$1")"
  cmd_cluster
  cmd_catalogs "$prof"
  cmd_deploy "$prof"
  cmd_verify "$prof"
}

main() {
  local cmd="${1:-}"; shift || true
  case "$cmd" in
    select)   cmd_select "$@" ;;
    tools)    cmd_tools ;;
    cluster)  cmd_cluster ;;
    catalogs) cmd_catalogs "$@" ;;
    render)   [[ $# -eq 1 ]] || die "usage: run.sh render PROFILE"; cmd_render "$1" ;;
    deploy)   [[ $# -eq 1 ]] || die "usage: run.sh deploy PROFILE"; cmd_deploy "$1" ;;
    verify)   [[ $# -eq 1 ]] || die "usage: run.sh verify PROFILE"; cmd_verify "$1" ;;
    run)      [[ $# -eq 1 ]] || die "usage: run.sh run PROFILE"; cmd_run "$1" ;;
    diagnose) cmd_diagnose "$@" ;;
    delete)   cmd_delete ;;
    *) sed -n '2,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; [[ -z "$cmd" ]] || exit 1 ;;
  esac
}

# survey.sh sources this file for its functions, so run main only when executed.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
