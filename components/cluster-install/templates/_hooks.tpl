{{/*
Hook annotations for resources that must exist before the main sync (or helm install) runs.
Call with (dict "root" $ "weight" "-10").
ArgoCD (deployMethod: argocd): PreSync hook, ordered by sync-wave, replaced on each sync.
Helm: pre-install hook, ordered by hook-weight.
*/}}
{{- define "cluster.hookAnnotations" -}}
{{- if eq (.root.Values.deployMethod | default "helm" | toString) "argocd" -}}
"argocd.argoproj.io/hook": PreSync
"argocd.argoproj.io/hook-delete-policy": BeforeHookCreation
"argocd.argoproj.io/sync-wave": {{ .weight | quote }}
{{- else -}}
"helm.sh/hook": pre-install
"helm.sh/hook-weight": {{ .weight | quote }}
"helm.sh/hook-delete-policy": before-hook-creation
{{- end -}}
{{- end -}}

{{/*
Names of every Secret the chart consumes but does not create (createSecrets: "false"):
the pull secret plus one BMC credential Secret per node with a bmcAddress. Returns a JSON list.
*/}}
{{- define "cluster.consumedSecretNames" -}}
{{- $names := list (.Values.pullSecretName | default "pull-secret") }}
{{- range .Values.nodes }}
{{- if .bmcAddress }}
{{- $names = append $names (.bmcSecretName | default (printf "%s-bmc" .name)) }}
{{- end }}
{{- end }}
{{- $names | uniq | toJson }}
{{- end -}}
