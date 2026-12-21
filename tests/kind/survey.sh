#!/usr/bin/env bash
# Operator survey: install each operator-install policy on its own MINC hub, from the Red Hat
# catalogs, and record how far it gets. The survey measures; it does not gate. A run exits 0
# whatever the operator does, and the report says which operators run on MicroShift and why the
# rest stop.
#
# Usage: tests/kind/survey.sh <command> [args]
#
#   targets [NAMES...]  Print the components to survey as a JSON list: every operator-install
#                       component under policies/, or only the names given.
#   profile COMPONENT   Write the group folder the survey generates for COMPONENT, print its path.
#   run COMPONENT       Deploy COMPONENT on the current cluster (run.sh cluster first),
#                       wait for its operator, and write $KIND_WORK_DIR/survey/COMPONENT/result.json.
#   report DIR [JSON]   Print a Markdown summary of every result.json under DIR. JSON, the targets
#                       list, marks a component with no result as a harness error.
#
# A component is the `name` an operator-install helmChart passes to components/operator-install.
# Its group sets every autoshift.io label the install kustomization reads, at its value in
# autoshift/values/clustersets/_example.yaml, plus the labels the install policy's placement requires.
set -euo pipefail

# shellcheck source=run.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run.sh"

SURVEY_DIR="$WORK/survey"
SURVEY_TIMEOUT="${SURVEY_TIMEOUT:-900}"
EXAMPLE="$ROOT/autoshift/values/clustersets/_example.yaml"

# component<TAB>policy directory name<TAB>install file, one line per component. The install file is
# the kustomization that renders components/operator-install, or, for a Helm holdout that writes its
# own OperatorPolicy (openshift-gitops), the template that holds it.
survey_index() {
  local f c rel
  {
    while IFS= read -r f; do
      c="$(yq '[.helmCharts[]? | select(.name == "operator-install") | .valuesInline.name][0] // ""' "$f")"
      [[ -z "$c" ]] && continue
      rel="${f#"$ROOT"/policies/}"; rel="${rel#*/}"
      printf '%s\t%s\t%s\n' "$c" "${rel%%/*}" "$f"
    done < <(find "$ROOT/policies" -path '*/manifests/*' -name kustomization.yaml | sort)
    # Helm templates are not YAML, so the holdouts are found by text.
    while IFS= read -r f; do
      c="$(grep -oE 'name: install-operator-[a-z0-9-]+' "$f" | head -1 | sed 's/^name: install-operator-//')"
      [[ -z "$c" ]] && continue
      rel="${f#"$ROOT"/policies/}"; rel="${rel#*/}"
      printf '%s\t%s\t%s\n' "$c" "${rel%%/*}" "$f"
    done < <(grep -l 'kind: OperatorPolicy' "$ROOT"/policies/*/*/templates/*.yaml 2>/dev/null | sort)
  } | awk -F'\t' '!seen[$1]++'
}

survey_lookup() {
  local line
  line="$(survey_index | awk -F'\t' -v c="$1" '$1 == c' | head -1)"
  [[ -n "$line" ]] || die "no operator-install component named $1 under policies/"
  echo "$line"
}

survey_targets() {
  need yq jq
  local all=() want c
  mapfile -t all < <(survey_index | cut -f1)
  if (( $# == 0 )); then json_list "${all[@]}"; return; fi
  local picked=()
  for want in "$@"; do
    for c in "${all[@]}"; do [[ "$c" == "$want" ]] && picked+=("$c"); done
    [[ " ${picked[*]} " == *" $want "* ]] || die "no operator-install component named $want"
  done
  json_list "${picked[@]}"
}

survey_profile() {
  need yq
  local comp="$1" line pol kfile dir cfg install placement out key val
  line="$(survey_lookup "$comp")"
  IFS=$'\t' read -r _ pol kfile <<<"$line"
  dir="$(policy_dir "$pol")"
  out="$SURVEY_DIR/$comp"
  mkdir -p "$out"
  local holdout=false
  if [[ "$kfile" == */templates/* ]]; then
    # A Helm holdout: the template names its policy, and its Placement is a Helm template that yq
    # cannot read, so the labels come only from the template's own autoshift.io reads below. That
    # covers the enable label, which the Placement selects on and the template documents.
    holdout=true
    install="$(grep -oE 'policy-[a-z0-9-]*operator-install' "$kfile" | head -1)"
    placement="${kfile#"$dir"/}"
  else
    cfg="$dir/policy-generator-config.yaml"
    install="$(yq '[.policies[].name | select(test("operator-install$"))][0] // ""' "$cfg")"
    placement="$(yq ".policies[] | select(.name == \"$install\") | .placement.placementPath // \"\"" "$cfg")"
    [[ -n "$placement" ]] || placement="$(yq '.policyDefaults.placement.placementPath // "placement.yaml"' "$cfg")"
  fi
  [[ -n "$install" ]] || die "$pol declares no *-operator-install policy"
  # An install policy that waits on another policy never places on its own, so the result names them.
  local deps="[]"
  $holdout || deps="$(yq -o json -I0 "[.policies[] | select(.name == \"$install\") | .dependencies[]?.name]" "$cfg")"

  # The labels the install kustomization reads, at their _example.yaml values. The mirror switches
  # stay unset: the survey installs from the live catalogs.
  : > "$out/labels.txt"
  while IFS= read -r key; do
    val="$(yq ".hubClusterSets.hub.labels[\"$key\"] // \"\"" "$EXAMPLE")"
    [[ -n "$val" ]] && printf '%s=%s\n' "$key" "$val" >> "$out/labels.txt"
  done < <(grep -oE 'autoshift\.io/[a-z0-9-]+' "$kfile" | sed 's|^autoshift\.io/||' | sort -u \
             | grep -vxE 'disconnected-mirror|mirror-catalog-suffix' || true)
  # Then what the install policy's placement requires, which wins over _example.yaml: the example
  # ships most components disabled. cluster-type is derived by the chart, so it is left alone.
  $holdout || yq '(.spec.predicates[]?.requiredClusterSelector.labelSelector.matchExpressions[]?
        | select(.operator == "In" and (.key | test("^autoshift\.io/")))
        | (.key | sub("^autoshift\.io/"; "")) + "=" + .values[0]),
      (.spec.predicates[]?.requiredClusterSelector.labelSelector.matchLabels // {} | to_entries[]
        | select(.key | test("^autoshift\.io/"))
        | (.key | sub("^autoshift\.io/"; "")) + "=" + .value)' "$dir/$placement" \
    | grep -v '^cluster-type=' >> "$out/labels.txt" || true

  # A group folder, laid out like the ones in autoshift/values/e2e/, with base's hub settings.
  local prof="$out/group" hub="$prof/clustersets/hub.yaml"
  rm -rf "$prof"; mkdir -p "$prof/clustersets" "$prof/clusters"
  printf '# Generated by tests/kind/survey.sh profile %s. Do not edit.\n' "$comp" > "$hub"
  yq -n '.hubClusterSets.hub.labels."self-managed" = "true"' >> "$hub"
  while IFS='=' read -r key val; do
    [[ -z "$key" ]] && continue
    KEY="$key" VAL="$val" yq -i '.hubClusterSets.hub.labels[strenv(KEY)] = strenv(VAL)' "$hub"
  done < "$out/labels.txt"
  cp "$E2E_DIR/base/clusters/local-cluster.yaml" "$prof/clusters/"
  yq -n ".description = \"Operator survey: $comp\"" > "$prof/test.yaml"

  # The install namespace. A holdout's comes from its render, once survey_run has one.
  local ns=""
  $holdout || ns="$(yq '[.helmCharts[] | select(.name == "operator-install") | .valuesInline.namespace][0]' "$kfile")"
  yq -n -o json ".component = \"$comp\" | .policy = \"$pol\" | .installPolicy = \"$install\"
    | .namespace = \"$ns\"
    | .placement = \"$placement\" | .kustomization = \"${kfile#"$ROOT"/}\" | .dependencies = $deps" > "$out/meta.json"
  echo "$prof"
}

# One JSON snapshot of where the component's install stands, read straight from OLM and the policy
# framework, so a result still means something when the operator breaks the policy controllers.
survey_observe() {
  local out="$1" ns install comp subs sub csvname csv ip opol pols pods events
  comp="$(jq -r .component "$out/meta.json")"
  ns="$(jq -r .namespace "$out/meta.json")"
  install="$(jq -r .installPolicy "$out/meta.json")"
  subs="$(k -n "$ns" get subscriptions.operators.coreos.com -o json 2>/dev/null || echo '{"items":[]}')"
  sub="$(jq -c '.items[0] // {} | {name: .metadata.name, state: .status.state,
      installedCSV: .status.installedCSV, currentCSV: .status.currentCSV,
      installPlan: .status.installPlanRef.name,
      conditions: [(.status.conditions // [])[] | select(.status == "True") | {type, message: ((.message // "")[0:400])}]}' <<<"$subs")"
  csvname="$(jq -r '.installedCSV // .currentCSV // ""' <<<"$sub")"
  csv='{}'
  if [[ -n "$csvname" ]]; then
    csv="$(k -n "$ns" get clusterserviceversions.operators.coreos.com "$csvname" -o json 2>/dev/null \
      | jq -c '{name: .metadata.name, phase: .status.phase, reason: .status.reason, message: ((.status.message // "")[0:400]),
          missing: [(.status.requirementStatus // [])[] | select(.status != "Present" and .status != "Satisfied")
            | "\(.kind)/\(.name) (\(.group)/\(.version)) \(.status)"]}' \
      || echo "{\"name\":\"$csvname\"}")"
  fi
  ip='{}'
  if [[ "$(jq -r '.installPlan // ""' <<<"$sub")" != "" ]]; then
    ip="$(k -n "$ns" get installplans.operators.coreos.com "$(jq -r .installPlan <<<"$sub")" -o json 2>/dev/null \
      | jq -c '{name: .metadata.name, phase: .status.phase, approved: .spec.approved,
          message: ([(.status.conditions // [])[] | select(.status != "True") | .message] | join("; ") | .[0:400])}' || echo '{}')"
  fi
  opol="$(k get operatorpolicies.policy.open-cluster-management.io -A -o json 2>/dev/null \
    | jq -c --arg n "install-operator-$comp" '[.items[] | select(.metadata.name == $n)][0] // {}
        | {compliant: .status.compliant,
           message: ([(.status.conditions // [])[] | select(.type == "Compliant") | .message][0] // "" | .[0:400])}' \
    || echo '{}')"
  pols="$(k -n "$POLICY_NS" get policies.policy.open-cluster-management.io -o json 2>/dev/null \
    | jq -c --slurpfile names "$out/policies.json" \
        '[.items[] | select(.metadata.name as $n | $names[0] | any(.[]; . == $n)) | {(.metadata.name): (.status.compliant // "Pending")}] | add // {}' \
    || echo '{}')"
  pods="$(k -n "$ns" get pods -o json 2>/dev/null | jq -c '[.items[] | {pod: .metadata.name, phase: .status.phase,
      containers: [((.status.initContainerStatuses // []) + (.status.containerStatuses // []))[]
        | select(.ready != true and .state.terminated.reason != "Completed")
        | {name, waiting: .state.waiting.reason, lastExit: .lastState.terminated.reason, restarts: .restartCount,
           message: ((.state.waiting.message // .lastState.terminated.message // "")[0:300])}]}
      | select((.phase != "Running" and .phase != "Succeeded") or (.containers | length > 0))]' || echo '[]')"
  events="$(k -n "$ns" get events --field-selector type=Warning -o json 2>/dev/null \
    | jq -c '[.items | sort_by(.lastTimestamp // .eventTime) | reverse | .[0:8][]
        | {object: (.involvedObject.kind + "/" + .involvedObject.name), reason, message: ((.message // "")[0:300])}]' || echo '[]')"
  jq -n -c --argjson sub "$sub" --argjson csv "$csv" --argjson ip "$ip" --argjson op "$opol" \
    --argjson pols "$pols" --argjson pods "$pods" --argjson events "$events" --arg install "$install" \
    '{subscription: $sub, csv: $csv, installPlan: $ip, operatorPolicy: $op,
      installPolicy: ($pols[$install] // "missing"), policies: $pols, pods: $pods, events: $events}'
}

survey_result() {
  local out="$1" status="$2" seconds="$3" observed="${4:-}" logtail="${5:-}"
  [[ -n "$observed" ]] || observed='{}'
  jq -n --slurpfile meta "$out/meta.json" --argjson obs "$observed" --arg status "$status" \
    --argjson seconds "$seconds" --arg logtail "$logtail" '
    def first_pod_problem: [($obs.pods // [])[] | .pod as $p | .containers[]
        | "\($p)/\(.name): \(.waiting // .lastExit // "not ready")\(if (.message // "") != "" then " " + .message else "" end)"][0];
    $meta[0] + $obs + {status: $status, seconds: $seconds, logTail: $logtail,
      detail: (
        if $status == "installed" then "CSV \($obs.csv.name) Succeeded"
        elif $status == "installed-policy-noncompliant" then ($obs.operatorPolicy.message // "")
        elif $status == "csv-failed" then
          ([first_pod_problem // empty, "\($obs.csv.reason // ""): \($obs.csv.message // "")",
            (($obs.events // [])[0] // empty | "event: \(.object) \(.reason): \(.message)"),
            ($logtail | split("\n") | map(select(. != "")) | .[-3:] | join(" / ") | select(. != "") | "log: " + .)]
           | join(" | "))
        elif $status == "operator-not-ready" then
          (if (($obs.csv.missing // []) | length) > 0 then "missing: " + ($obs.csv.missing | join(", "))
           else ([first_pod_problem // "\($obs.csv.phase // ""): \($obs.csv.message // "")",
                  (($obs.events // [])[0] // empty | "event: \(.object) \(.reason): \(.message)")] | join(" | ")) end)
        elif $status == "not-resolved" then ([($obs.subscription.conditions // [])[] | .message] | join("; ")
             | if . == "" then ($obs.installPlan.message // "no InstallPlan") else . end)
        elif $status == "no-subscription" then
          ($obs.operatorPolicy.message // ""
           | if . != "" then .
             elif (($meta[0].dependencies // []) | length) > 0 then
               "install policy \($obs.installPolicy // "missing"): it waits on " + ($meta[0].dependencies
                 | map(. + " (" + ($obs.policies[.] // "not in this policy directory") + ")") | join(", "))
             else "install policy \($obs.installPolicy // "missing")" end)
        elif $status == "deploy-failed" then $logtail
        elif $status == "skipped" then "PULL_SECRET is not set"
        else "" end)}' > "$out/result.json"
  log "$(jq -r '"\(.component): \(.status): \(.detail)"' "$out/result.json")"
  # One annotation per component, so the result reads from the run page and the public checks API
  # without downloading an artifact.
  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
    jq -r '"::notice title=survey \(.component): \(.status)::\(.csv.name // "no CSV") \((.detail // "") | gsub("[\r\n]+"; " ") | .[0:1000])"' "$out/result.json"
  fi
}

survey_run() {
  need kubectl helm yq jq
  local comp="$1" prof out start now deadline obs csv op failed_since=0 stuck_since=0 status
  prof="$(survey_profile "$comp")"
  out="$SURVEY_DIR/$comp"
  start="$(date +%s)"
  if [[ -z "${PULL_SECRET:-}" ]]; then
    survey_result "$out" skipped 0
    return 0
  fi

  group "Deploy $comp"
  sed 's/^/  /' "$prof/clustersets/hub.yaml" >&2
  # A separate process: run.sh dies on the first error, and a failed deploy is a survey result.
  if ! "$KIND_DIR/run.sh" deploy "$prof" > "$out/deploy.log" 2>&1; then
    endgroup
    survey_result "$out" deploy-failed "$(( $(date +%s) - start ))" '' "$(tail -n 8 "$out/deploy.log")"
    "$KIND_DIR/run.sh" diagnose "$out/diagnostics" || true
    return 0
  fi
  endgroup
  local rendered ns
  # OpenShift GitOps renders what it deploys inside the cluster; the policy names come from the same
  # render done here.
  "$KIND_DIR/run.sh" render "$prof" > /dev/null 2>> "$out/deploy.log" || {
    survey_result "$out" harness-error "$(( $(date +%s) - start ))" '' "could not render $comp locally"
    return 0
  }
  rendered="$WORK/render/$(group_name "$prof")/policy-$(jq -r .policy "$out/meta.json").yaml"
  yq ea -o json -I0 '[select(.kind == "Policy") | .metadata.name]' "$rendered" > "$out/policies.json"
  if [[ -z "$(jq -r .namespace "$out/meta.json")" ]]; then
    ns="$(yq ea "[select(.kind == \"Policy\") | .spec[\"policy-templates\"][].objectDefinition
      | select(.kind == \"OperatorPolicy\" and .metadata.name == \"install-operator-$comp\")
      | .spec.subscription.namespace // .spec.operatorGroup.namespace][0] // \"\"" "$rendered" \
      | grep -v -e '^$' -e '^null$' | head -1 || true)"
    jq --arg ns "$ns" '.namespace = $ns' "$out/meta.json" > "$out/meta.json.tmp" && mv "$out/meta.json.tmp" "$out/meta.json"
  fi

  group "Wait for $comp (up to ${SURVEY_TIMEOUT}s)"
  deadline=$(( start + SURVEY_TIMEOUT ))
  while :; do
    obs="$(survey_observe "$out")"
    csv="$(jq -r '.csv.phase // ""' <<<"$obs")"
    op="$(jq -r '.operatorPolicy.compliant // ""' <<<"$obs")"
    now="$(date +%s)"
    log "csv=${csv:-none} operatorPolicy=${op:-none} installPolicy=$(jq -r .installPolicy <<<"$obs")"
    [[ "$csv" == Succeeded && "$op" == Compliant ]] && break
    # OLM retries a Failed CSV, so give it three minutes before calling it.
    if [[ "$csv" == Failed ]]; then
      (( failed_since )) || failed_since="$now"
      (( now - failed_since >= 180 )) && break
    else
      failed_since=0
    fi
    # No CSV because OLM cannot resolve the package, or because no Subscription was ever created
    # (the install policy waits on a dependency): neither clears up by waiting the full timeout.
    if [[ -z "$csv" ]] && jq -e '(.subscription.name // "") == ""
        or any(.subscription.conditions[]?; .type == "ResolutionFailed")' <<<"$obs" >/dev/null; then
      (( stuck_since )) || stuck_since="$now"
      (( now - stuck_since >= 180 )) && break
    else
      stuck_since=0
    fi
    (( now >= deadline )) && break
    sleep 15
  done
  endgroup

  if [[ "$csv" == Succeeded && "$op" == Compliant ]]; then
    # The operand policies are informational: give them a minute to report, then record them.
    sleep 60
    obs="$(survey_observe "$out")"
    status=installed
  elif [[ "$csv" == Succeeded ]]; then status=installed-policy-noncompliant
  elif [[ "$csv" == Failed ]]; then status=csv-failed
  elif [[ -n "$csv" ]]; then status=operator-not-ready
  elif [[ -n "$(jq -r '.subscription.name // ""' <<<"$obs")" ]]; then status=not-resolved
  else status=no-subscription
  fi

  local logtail=""
  if [[ "$status" != installed ]]; then
    # The last lines of the first crashing container usually name the missing OpenShift API.
    local ns pod ctr
    ns="$(jq -r .namespace "$out/meta.json")"
    read -r pod ctr < <(jq -r '[.pods[] | .pod as $p | .containers[] | select(.restarts > 0) | "\($p) \(.name)"][0] // ""' <<<"$obs") || true
    if [[ -n "${pod:-}" ]]; then
      logtail="$(k -n "$ns" logs "$pod" -c "$ctr" --previous --tail=15 2>&1 | cut -c1-300 || true)"
    fi
    "$KIND_DIR/run.sh" diagnose "$out/diagnostics" || true
  fi
  survey_result "$out" "$status" "$(( $(date +%s) - start ))" "$obs" "$logtail"
}

survey_report() {
  need jq
  local dir="$1" targets="${2:-[]}" results
  results="$(find "$dir" -name result.json -print0 | xargs -0 -r cat | jq -s -c '.')"
  jq -r -n --argjson r "$results" --argjson t "$targets" '
    def cell: tostring | gsub("[\r\n]+"; " ") | gsub("\\|"; "\\|") | .[0:220];
    ($r | map(.component)) as $have
    | ($r + [$t[] | select(. as $c | $have | any(.[]; . == $c) | not)
        | {component: ., policy: "", status: "harness-error", detail: "no result: the cluster or catalog step failed, see the job log"}]) as $all
    | ($all | group_by(.status) | map("\(.[0].status): \(length)") | join(", ")) as $counts
    | "### Operator survey",
      "",
      "\($all | length) components. \($counts).",
      "",
      "| Component | Policy | Result | CSV | Time | Detail |",
      "|---|---|---|---|---|---|",
      ($all | sort_by(
          (.status as $s | ["installed", "installed-policy-noncompliant", "operator-not-ready", "csv-failed",
            "not-resolved", "no-subscription", "deploy-failed", "harness-error", "skipped"] | index($s) // 99),
          .component)[]
        | "| `\(.component)` | \(.policy | cell) | \(.status) | \(.csv.name // "" | cell) | \(if .seconds then "\(.seconds / 60 | floor)m" else "" end) | \(.detail // "" | cell) |")'
}

survey_main() {
  local cmd="${1:-}"; shift || true
  case "$cmd" in
    targets) survey_targets "$@" ;;
    profile) [[ $# -eq 1 ]] || die "usage: survey.sh profile COMPONENT"; survey_profile "$1" ;;
    run)     [[ $# -eq 1 ]] || die "usage: survey.sh run COMPONENT"; survey_run "$1" ;;
    report)  [[ $# -ge 1 ]] || die "usage: survey.sh report DIR [TARGETS_JSON]"; survey_report "$@" ;;
    *) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; [[ -z "$cmd" ]] || exit 1 ;;
  esac
}

survey_main "$@"
