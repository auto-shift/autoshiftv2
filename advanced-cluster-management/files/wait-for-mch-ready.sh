#!/bin/sh
# Blocks the MultiClusterHub post-install hook until the hub can actually be created.
#
# Two things must be true, in order:
#   1. The multiclusterhubs CRD exists.
#   2. The multiclusterhub-operator-webhook Service has a ready endpoint.
#
# The CSV registers the CRD well before the webhook pod is serving. Creating the MultiClusterHub
# in that gap fails with: no endpoints available for service "multiclusterhub-operator-webhook".
# Helm records the failed release, a later `helm upgrade --install` does not re-run post-install
# hooks, and the hub is then never created (auto-shift/autoshiftv2#281). Waiting on the webhook
# closes the gap.
#
# Readiness is read from the webhook Service's EndpointSlices and from its core Endpoints object
# (see webhook_has_ready_endpoint). The hook gives up after WAIT_TIMEOUT_SECONDS with a message
# naming what it was waiting for, instead of looping until Helm's own timeout kills it without one.
# A permission error stops it at once, since waiting cannot fix it.
#
# Settings come from the environment, so the script can be run outside the cluster against a
# stubbed `oc`.
NAMESPACE="${NAMESPACE:-open-cluster-management}"
CRD="${CRD:-multiclusterhubs.operator.open-cluster-management.io}"
WEBHOOK_SERVICE="${WEBHOOK_SERVICE:-multiclusterhub-operator-webhook}"
WAIT_TIMEOUT_SECONDS="${WAIT_TIMEOUT_SECONDS:-900}"
POLL_SECONDS="${POLL_SECONDS:-5}"

start=$(date +%s)

# wait_for DESCRIPTION COMMAND...: runs COMMAND until it succeeds or the shared deadline passes.
wait_for() {
  what="$1"
  shift
  echo "Waiting for ${what}"
  until "$@"; do
    if [ $(( $(date +%s) - start )) -ge "$WAIT_TIMEOUT_SECONDS" ]; then
      echo "Timed out after ${WAIT_TIMEOUT_SECONDS}s waiting for ${what}." >&2
      return 1
    fi
    sleep "$POLL_SECONDS"
  done
  echo "Ready: ${what}"
}

crd_exists() {
  oc get crd "$CRD" >/dev/null 2>&1
}

# The API server routes admission webhooks through the core Endpoints object, which the endpoints
# controller fills after the EndpointSlice. Require a ready address in both, so the hub is not
# created in the window where the EndpointSlice is ready and Endpoints is not yet.
webhook_has_ready_endpoint() {
  slices=$(oc get endpointslices -n "$NAMESPACE" -l "kubernetes.io/service-name=${WEBHOOK_SERVICE}" \
    -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}{"\n"}{end}' 2>&1) \
    || { stop_if_forbidden "$slices"; return 1; }
  printf '%s\n' "$slices" | grep -qx true || return 1
  addresses=$(oc get endpoints "$WEBHOOK_SERVICE" -n "$NAMESPACE" \
    -o jsonpath='{.subsets[*].addresses[*].ip}' 2>&1) \
    || { stop_if_forbidden "$addresses"; return 1; }
  [ -n "$addresses" ]
}

# stop_if_forbidden OUTPUT: exits when an oc error is an RBAC denial, which no amount of waiting
# fixes; any other error (the Service or Endpoints not created yet) just means "not ready".
stop_if_forbidden() {
  case "$1" in
    *[Ff]orbidden*)
      echo "Cannot read the webhook endpoints: $1" >&2
      echo "Check the acm-webhook-endpoint-reader Role in ${NAMESPACE}." >&2
      exit 1
      ;;
  esac
}

wait_for "CRD ${CRD}" crd_exists || exit 1
wait_for "a ready endpoint on Service ${NAMESPACE}/${WEBHOOK_SERVICE}" webhook_has_ready_endpoint || {
  echo "The ACM operator is installed but its validating webhook is not serving. Check the" >&2
  echo "multiclusterhub-operator pods in ${NAMESPACE}." >&2
  echo "The MultiClusterHub is a post-install hook, so a later helm upgrade will not create it." >&2
  echo "Once the webhook serves, create it without touching an existing hub:" >&2
  echo "  helm template advanced-cluster-management <chart> --show-only templates/acm-mch.yaml | oc apply -f -" >&2
  exit 1
}

# Let the API server's view of the endpoint catch up before Helm creates the hub.
sleep "$POLL_SECONDS"
