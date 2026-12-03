{{- define "operatorUninstall.quoteList" -}}
{{- $out := list -}}
{{- range . -}}
{{- $out = append $out (quote .) -}}
{{- end -}}
{{- join " " $out -}}
{{- end -}}
