{{/*
Effective config for one cluster, computed the same way the cluster-config-maps policy builds the
rendered-config ConfigMaps on the hub: cluster config > clusterset config > top-level config (sprig
merge, first wins). Clusterset config comes from hubClusterSets, then managedClusterSets.
Labels: cluster labels > clusterset labels.
Call with (dict "root" $ "cluster" $clusterValues). Returns YAML {config: ..., labels: ...}.
*/}}
{{- define "autoshift.clusterInstall.merged" -}}
{{- $root := .root }}
{{- $cluster := .cluster | default dict }}
{{- $clusterCfg := deepCopy ($cluster.config | default dict) }}
{{- $setName := $clusterCfg.clusterSet | default "" }}
{{- $allSets := merge (dict) (deepCopy ($root.Values.hubClusterSets | default dict)) (deepCopy ($root.Values.managedClusterSets | default dict)) }}
{{- $set := index $allSets $setName | default dict }}
{{- $config := merge (dict) $clusterCfg (deepCopy ($set.config | default dict)) (deepCopy ($root.Values.config | default dict)) }}
{{- $labels := merge (dict) (deepCopy ($cluster.labels | default dict)) (deepCopy ($set.labels | default dict)) }}
{{- toYaml (dict "config" $config "labels" $labels) }}
{{- end -}}

{{/*
Names of the clusters installed with clusterInstall.method: argocd (createCluster: 'true', merged
config). Returns a JSON list.
*/}}
{{- define "autoshift.clusterInstall.argocdClusters" -}}
{{- $names := list }}
{{- range $name, $cluster := ($.Values.clusters | default dict) }}
{{- $m := include "autoshift.clusterInstall.merged" (dict "root" $ "cluster" $cluster) | fromYaml }}
{{- $ci := $m.config.clusterInstall | default dict }}
{{- if and (eq (toString $ci.createCluster) "true") (eq (toString $ci.method) "argocd") }}
{{- $names = append $names $name }}
{{- end }}
{{- end }}
{{- toJson $names }}
{{- end -}}
