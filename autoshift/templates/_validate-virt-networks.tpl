{{/*
Validate config.networking.cudn, the input to policy-virtualization-networks.

Shape only: each layer that sets cudn (the global config, each clusterset, each cluster) is checked
for what it sets. A cluster inherits clusterset and global config the chart cannot see, since which
clusterset a cluster lands in is not always in git, so whether the merged config has VLANs and a
physicalNetworkName for every entry is checked by the policy at runtime, on the rendered config.
name, selectorKey, physicalNetworkName, env, subnet, bridge and mappingName must be strings when
set. env, subnet, bridge and mappingName are optional. id and mtu are decimal integers without
leading zeros. The policy reads both as base 10 with atoi, so the check keeps the written value and
the rendered one the same.

The limits follow the ClusterUserDefinedNetwork API: physicalNetworkName 1-253 characters without
',' or ':', mtu 576-65536, VLAN id 1-4094.
*/}}
{{- define "autoshift.validate-virt-networks" -}}
{{- $errors := list }}
{{- $targets := list (dict "where" "config" "config" (.Values.config | default dict)) }}
{{- range $bucket := list "hubClusterSets" "managedClusterSets" "clusters" }}
  {{- range $name, $entry := (index $.Values $bucket | default dict) }}
    {{- $targets = append $targets (dict "where" (printf "%s.%s" $bucket $name) "config" ($entry.config | default dict)) }}
  {{- end }}
{{- end }}

{{- $dns1123Label := "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" }}
{{- $dnsSubdomain := "^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$" }}
{{- $labelName := "^[A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?$" }}
{{- $cudnKeys := list "physicalNetworkName" "mtu" "vlans" "bridge" }}
{{- $vlanKeys := list "id" "name" "selectorKey" "physicalNetworkName" "mtu" "env" "subnet" "bridge" "mappingName" }}

{{- range $t := $targets }}
  {{- $cudn := dig "networking" "cudn" nil $t.config }}
  {{- if kindIs "invalid" $cudn }}
    {{- continue }}
  {{- end }}
  {{- if not (kindIs "map" $cudn) }}
    {{- $errors = append $errors (printf "%s: config.networking.cudn must be a map" $t.where) }}
    {{- continue }}
  {{- end }}
  {{- range $key, $_ := $cudn }}
    {{- if not (has $key $cudnKeys) }}
      {{- $errors = append $errors (printf "%s: config.networking.cudn.%s is not a recognized field (valid: %s)" $t.where $key (join ", " $cudnKeys)) }}
    {{- end }}
  {{- end }}
  {{- /* null clears an inherited value, so it counts as unset. */}}
  {{- if not (kindIs "invalid" (index $cudn "physicalNetworkName")) }}
    {{- $p := toString (index $cudn "physicalNetworkName") }}
    {{- if not (kindIs "string" (index $cudn "physicalNetworkName")) }}
      {{- $errors = append $errors (printf "%s: config.networking.cudn.physicalNetworkName must be a string; quote it" $t.where) }}
    {{- else if or (eq (len $p) 0) (gt (len $p) 253) (contains "," $p) (contains ":" $p) }}
      {{- $errors = append $errors (printf "%s: config.networking.cudn.physicalNetworkName must be 1-253 characters without ',' or ':'" $t.where) }}
    {{- end }}
  {{- end }}
  {{- if hasKey $cudn "mtu" }}
    {{- $m := toString (index $cudn "mtu") }}
    {{- if or (not (regexMatch "^[1-9][0-9]*$" $m)) (lt (atoi $m) 576) (gt (atoi $m) 65536) }}
      {{- $errors = append $errors (printf "%s: config.networking.cudn.mtu must be a decimal integer from 576 to 65536, no leading zeros" $t.where) }}
    {{- end }}
  {{- end }}
  {{- $vlans := index $cudn "vlans" }}
  {{- if kindIs "invalid" $vlans }}
    {{- continue }}
  {{- end }}
  {{- if not (kindIs "slice" $vlans) }}
    {{- $errors = append $errors (printf "%s: config.networking.cudn.vlans must be a list" $t.where) }}
    {{- continue }}
  {{- end }}

  {{- $names := dict }}
  {{- range $i, $v := $vlans }}
    {{- $at := printf "%s: config.networking.cudn.vlans[%d]" $t.where $i }}
    {{- if not (kindIs "map" $v) }}
      {{- $errors = append $errors (printf "%s must be a map" $at) }}
      {{- continue }}
    {{- end }}
    {{- range $key, $_ := $v }}
      {{- if not (has $key $vlanKeys) }}
        {{- $errors = append $errors (printf "%s.%s is not a recognized field (valid: %s)" $at $key (join ", " $vlanKeys)) }}
      {{- end }}
    {{- end }}
    {{- range $key := list "name" "selectorKey" "physicalNetworkName" "env" "subnet" "bridge" "mappingName" }}
      {{- if and (hasKey $v $key) (not (kindIs "string" (index $v $key))) }}
        {{- $errors = append $errors (printf "%s.%s must be a string; quote it" $at $key) }}
      {{- end }}
    {{- end }}
    {{- $id := 0 }}
    {{- if hasKey $v "id" }}
      {{- $idStr := toString (index $v "id") }}
      {{- if or (not (regexMatch "^[1-9][0-9]*$" $idStr)) (lt (atoi $idStr) 1) (gt (atoi $idStr) 4094) }}
        {{- $errors = append $errors (printf "%s.id must be a decimal VLAN ID from 1 to 4094, no leading zeros" $at) }}
      {{- else }}
        {{- $id = atoi $idStr }}
      {{- end }}
    {{- end }}
    {{- $name := toString (index $v "name" | default "") }}
    {{- if and (not $name) (gt $id 0) }}
      {{- $name = printf "vlan-%d" $id }}
    {{- end }}
    {{- if not $name }}
      {{- if not (hasKey $v "id") }}
        {{- $errors = append $errors (printf "%s needs a name when it has no id" $at) }}
      {{- end }}
    {{- else }}
      {{- if or (gt (len $name) 63) (not (regexMatch $dns1123Label $name)) }}
        {{- $errors = append $errors (printf "%s.name '%s' must be a DNS-1123 label" $at $name) }}
      {{- else if hasKey $names $name }}
        {{- $errors = append $errors (printf "%s.name '%s' is used by another entry" $at $name) }}
      {{- end }}
      {{- $_ := set $names $name true }}
    {{- end }}
    {{- if hasKey $v "selectorKey" }}
      {{- $key := toString (index $v "selectorKey") }}
      {{- $parts := splitList "/" $key }}
      {{- $prefix := ternary (first $parts) "" (eq (len $parts) 2) }}
      {{- $lname := last $parts }}
      {{- if or (gt (len $parts) 2) (and (eq (len $parts) 2) (or (gt (len $prefix) 253) (not (regexMatch $dnsSubdomain $prefix)))) (gt (len $lname) 63) (not (regexMatch $labelName $lname)) }}
        {{- $errors = append $errors (printf "%s.selectorKey '%s' is not a valid label key" $at $key) }}
      {{- end }}
    {{- end }}
    {{- if hasKey $v "physicalNetworkName" }}
      {{- $p := toString (index $v "physicalNetworkName") }}
      {{- if or (eq (len $p) 0) (gt (len $p) 253) (contains "," $p) (contains ":" $p) }}
        {{- $errors = append $errors (printf "%s.physicalNetworkName must be 1-253 characters without ',' or ':'" $at) }}
      {{- end }}
    {{- end }}
    {{- if hasKey $v "mtu" }}
      {{- $m := toString (index $v "mtu") }}
      {{- if or (not (regexMatch "^[1-9][0-9]*$" $m)) (lt (atoi $m) 576) (gt (atoi $m) 65536) }}
        {{- $errors = append $errors (printf "%s.mtu must be a decimal integer from 576 to 65536, no leading zeros" $at) }}
      {{- end }}
    {{- end }}
  {{- end }}
{{- end }}

{{- if gt (len $errors) 0 }}
  {{- fail (printf "\n\nVirtual machine network validation failed (%d errors):\n  - %s\n\nSee policies/stable/openshift-virtualization/README.md for the configuration reference.\n" (len $errors) (join "\n  - " (uniq $errors))) }}
{{- end }}
{{- end -}}
