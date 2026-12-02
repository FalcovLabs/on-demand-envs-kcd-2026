{{- /*
Renders an ApplicationSet from this folder as it is: it has its own
templates, which Argo CD fills in and Helm must leave alone. Two words are
replaced from values.yaml, as Argo CD can't read it, for an environment whose
app.yaml doesn't say: SCALE_TO_ZERO_DEFAULT becomes enabled or disabled, and
SCALING_METHOD_DEFAULT becomes onDemand or cron.
*/ -}}
{{- define "dev-envs.render" -}}
{{- $on := .root.Values.scaleToZero.enabledByDefault -}}
{{- if not (kindIs "bool" $on) -}}
{{- fail "scaleToZero.enabledByDefault in platform/dev-envs/values.yaml must be true or false" -}}
{{- end -}}
{{- $method := .root.Values.scaleToZero.defaultMethod -}}
{{- if not (has $method (list "onDemand" "cron")) -}}
{{- fail "scaleToZero.defaultMethod in platform/dev-envs/values.yaml must be onDemand or cron" -}}
{{- end -}}
{{- .root.Files.Get .file | replace "SCALE_TO_ZERO_DEFAULT" (ternary "enabled" "disabled" $on) | replace "SCALING_METHOD_DEFAULT" $method -}}
{{- end -}}
