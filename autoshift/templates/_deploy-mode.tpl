{{/*
autoshift.ociMode returns "true" when policies come from an OCI registry, "" when they come from
git. Every template that renders a repoURL branches on this, so the two modes cannot disagree.

autoshiftOciRepo alone selects OCI: one value both chooses the mode and supplies the address, so
there is no way to set half of it.

autoshiftOciRegistry is the deprecated boolean that used to select the mode. While it is present it
still decides, including when it is false, so an existing deployment behaves exactly as before.
hasKey rather than truthiness, to tell "not set" from "set to false".
*/}}
{{- define "autoshift.ociMode" -}}
{{- $oci := "" -}}
{{- if hasKey .Values "autoshiftOciRegistry" -}}
  {{- if .Values.autoshiftOciRegistry -}}{{- $oci = "true" -}}{{- end -}}
{{- else if .Values.autoshiftOciRepo -}}
  {{- $oci = "true" -}}
{{- end -}}
{{/* Validated here rather than in one template, because Helm does not order template rendering:
     OCI mode with no registry renders repoURL "/cluster-labels", a broken Application, not an
     error. Any template asking for the mode gets the check. */}}
{{- if eq $oci "true" -}}
  {{- if not .Values.autoshiftOciRepo -}}
    {{- fail "\n\nOCI mode needs autoshiftOciRepo.\nSet it to the registry holding the policy charts, for example:\n\n  autoshiftOciRepo: oci://quay.io/autoshift/policies\n  autoshiftOciVersion: 0.0.5\n\n" -}}
  {{- end -}}
  {{- if not .Values.autoshiftOciVersion -}}
    {{- fail "\n\nOCI mode needs autoshiftOciVersion.\nPin the release; Argo CD does not reliably track a mutable tag, and no 'latest' tag is published.\nIn an ArgoCD Application, inject it from the Application's own source:\n\n  parameters:\n    - name: autoshiftOciVersion\n      value: $ARGOCD_APP_SOURCE_TARGET_REVISION\n\n" -}}
  {{- end -}}
{{- end -}}
{{- $oci -}}
{{- end -}}

{{/*
autoshift.deprecationNotices lists values that still work but should be replaced, one per line.
Each replaced vault-* label is named with where it is set, because each clusterset and cluster
moves separately.
*/}}
{{- define "autoshift.deprecationNotices" -}}
{{- $notices := list -}}
{{- if hasKey .Values "autoshiftOciRegistry" -}}
  {{- if and (not .Values.autoshiftOciRegistry) .Values.autoshiftOciRepo -}}
    {{- $notices = append $notices "autoshiftOciRegistry: false keeps Git mode only while it is set, because autoshiftOciRepo alone now selects OCI. To stay on Git, clear autoshiftOciRepo, then delete autoshiftOciRegistry" -}}
  {{- else -}}
    {{- $notices = append $notices "autoshiftOciRegistry still decides the deploy mode, but autoshiftOciRepo alone now selects OCI. Delete autoshiftOciRegistry" -}}
  {{- end -}}
{{- end -}}
{{- $vaultLabels := dict
      "vault-tls-issuer" "tlsIssuer"
      "vault-storage-size" "storageSize"
      "vault-external-hostname" "externalHostname"
      "vault-transit-address" "transit.address"
      "vault-transit-key" "transit.key"
      "vault-transit-mount" "transit.mount"
      "vault-seal-kms-region" "kms.region"
      "vault-seal-kms-key-id" "kms.keyId"
      "vault-seal-kms-project" "kms.project"
      "vault-seal-kms-key-ring" "kms.keyRing"
      "vault-seal-kms-tenant-id" "kms.tenantId"
      "vault-seal-kms-vault-name" "kms.vaultName" -}}
{{- $scopes := dict -}}
{{- range $bucket := list "hubClusterSets" "managedClusterSets" "clusters" -}}
  {{- range $name, $entry := (index $.Values $bucket | default dict) -}}
    {{- $_ := set $scopes (printf "%s.%s" $bucket $name) (($entry | default dict).labels | default dict) -}}
  {{- end -}}
{{- end -}}
{{- range $scope := (keys $scopes | sortAlpha) -}}
  {{- $labels := index $scopes $scope -}}
  {{- range $old := (keys $vaultLabels | sortAlpha) -}}
    {{- if hasKey $labels $old -}}
      {{- $notices = append $notices (printf "%s: label %s is replaced by config.vault.%s" $scope $old (index $vaultLabels $old)) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- join "\n" $notices -}}
{{- end -}}

{{/*
autoshift.deprecations renders a comment naming values that still work but should be replaced.
Helm has no warning mechanism, and Argo CD renders with `helm template`, so NOTES.txt is never
seen. A comment shows in `helm template` output and in the Argo CD manifest diff; the caller also
stamps an annotation, which shows in `oc get`.
*/}}
{{- define "autoshift.deprecations" -}}
{{- range (include "autoshift.deprecationNotices" . | splitList "\n" | compact) }}
# DEPRECATED: {{ . }}
{{- end }}
{{ end -}}

{{/*
autoshift.deprecationAnnotation is the same notice in a form `oc get` will show. Empty when there
is nothing to say, so the annotation is absent rather than blank.
*/}}
{{- define "autoshift.deprecationAnnotation" -}}
{{- $notices := (include "autoshift.deprecationNotices" . | splitList "\n" | compact) -}}
{{- if $notices -}}
autoshift.io/deprecated-values: {{ join "; " $notices | quote }}
{{- end -}}
{{- end -}}
