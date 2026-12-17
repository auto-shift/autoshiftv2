{{/*
Validate labels.virt-br-data against networking.brEx.

present keeps the legacy bond0 br-data bridge. absent removes that bridge and keeps the
NodeNetworkConfigurationPolicy. remove deletes that object after absent has applied. false, or an
unset label, does not place the policy. present with networking.brEx is refused: that layout
already owns the bond under br-phy, and a second bridge on bond0 takes the node network.

A cluster label wins over its clusterset. A cluster whose config.clusterSet names no clusterset in
this render is checked on its own values only, because the clusterset it joins is known at runtime.
The policy template repeats the present-and-brEx refusal against the rendered config, which is the
check that still runs in that case.
*/}}
{{- define "autoshift.virt-br-data.has-br-ex" -}}
{{- $brEx := dig "networking" "brEx" dict . -}}
{{- if and (kindIs "map" $brEx) (gt (len $brEx) 0) }}true{{ end -}}
{{- end -}}

{{- define "autoshift.validate-virt-br-data" -}}
{{- $allowed := list "present" "absent" "remove" "false" "" -}}
{{- $conflict := "virt-br-data present conflicts with networking.brEx. The bond0 br-data bridge takes ports that br-ex owns. Set virt-br-data to absent to remove br-data, and map virtual machine localnets to br-phy" -}}
{{- $errors := list -}}
{{- $sets := dict -}}
{{- range $bucket := list "hubClusterSets" "managedClusterSets" -}}
  {{- range $name, $cs := (index $.Values $bucket | default dict) -}}
    {{- if not (kindIs "map" $cs) }}{{- continue }}{{- end -}}
    {{- $_ := set $sets $name $cs -}}
    {{- $label := toString (dig "labels" "virt-br-data" "" $cs) -}}
    {{- if not (has $label $allowed) -}}
      {{- $errors = append $errors (printf "%s.%s: labels.virt-br-data must be present, absent, remove, or false (got %q)" $bucket $name $label) -}}
    {{- end -}}
    {{- if and (eq $label "present") (eq (include "autoshift.virt-br-data.has-br-ex" (dig "config" dict $cs)) "true") -}}
      {{- $errors = append $errors (printf "%s.%s: %s" $bucket $name $conflict) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- range $name, $cluster := (.Values.clusters | default dict) -}}
  {{- if not (kindIs "map" $cluster) }}{{- continue }}{{- end -}}
  {{- $csName := toString (dig "config" "clusterSet" "" $cluster) -}}
  {{- $cs := index $sets $csName | default dict -}}
  {{- $own := toString (dig "labels" "virt-br-data" "" $cluster) -}}
  {{- if and (ne $own "") (not (has $own $allowed)) -}}
    {{- $errors = append $errors (printf "clusters.%s: labels.virt-br-data must be present, absent, remove, or false (got %q)" $name $own) -}}
  {{- end -}}
  {{- $label := $own -}}
  {{- if and (eq $own "") (hasKey $sets $csName) -}}
    {{- $label = toString (dig "labels" "virt-br-data" "" $cs) -}}
  {{- end -}}
  {{- $hasBrEx := eq (include "autoshift.virt-br-data.has-br-ex" (dig "config" dict $cluster)) "true" -}}
  {{- if and (not $hasBrEx) (hasKey $sets $csName) -}}
    {{- $hasBrEx = eq (include "autoshift.virt-br-data.has-br-ex" (dig "config" dict $cs)) "true" -}}
  {{- end -}}
  {{- if and (eq $label "present") $hasBrEx -}}
    {{- $errors = append $errors (printf "clusters.%s: %s" $name $conflict) -}}
  {{- end -}}
{{- end -}}
{{- if $errors -}}
{{- fail (printf "\n\nvirt-br-data validation failed (%d errors):\n  - %s\n" (len $errors) (join "\n  - " $errors)) -}}
{{- end -}}
{{- end -}}
