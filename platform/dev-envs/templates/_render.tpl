{{- /*
Renders an ApplicationSet from this folder as it is: it has its own
templates, which Argo CD fills in and Helm must leave alone. One word is
replaced from values.yaml, as Argo CD can't read it: SCALE_TO_ZERO_DEFAULT
becomes enabled or disabled, for an environment whose app.yaml doesn't say.
*/ -}}
{{- define "dev-envs.render" -}}
{{- $on := .root.Values.scaleToZero.enabledByDefault -}}
{{- if not (kindIs "bool" $on) -}}
{{- fail "scaleToZero.enabledByDefault in platform/dev-envs/values.yaml must be true or false" -}}
{{- end -}}
{{- .root.Files.Get .file | replace "SCALE_TO_ZERO_DEFAULT" (ternary "enabled" "disabled" $on) -}}
{{- end -}}
