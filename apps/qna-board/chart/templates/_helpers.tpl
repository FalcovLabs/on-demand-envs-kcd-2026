{{- /* Labels on every object. Usage: include "qna-board.labels" (list . "frontend") */ -}}
{{- define "qna-board.labels" -}}
{{- $root := index . 0 -}}
{{ include "qna-board.selectorLabels" . }}
app.kubernetes.io/version: {{ $root.Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ $root.Release.Service }}
helm.sh/chart: {{ $root.Chart.Name }}-{{ $root.Chart.Version }}
{{- end -}}

{{- /* Labels a Service or a Deployment selects its pods by. */ -}}
{{- define "qna-board.selectorLabels" -}}
app.kubernetes.io/name: qna-board
app.kubernetes.io/component: {{ index . 1 }}
{{- end -}}

{{- /*
The route's names: host, then host with -<name> after its first label for
each of route.extraHosts. platform/dev-envs/scale-to-zero derives an entry
point's host the same way, and make lint checks that both agree.
*/ -}}
{{- define "qna-board.hostnames" -}}
{{- $host := required "host is set by the ApplicationSet in platform/dev-envs" .Values.host -}}
- {{ $host | quote }}
{{- range .Values.route.extraHosts }}
- {{ regexReplaceAll "^([^.]+)" $host (printf "${1}-%s" .) | quote }}
{{- end }}
{{- end -}}

{{- /* The tag of both images: imageTag, or else the chart's appVersion. */ -}}
{{- define "qna-board.imageTag" -}}
{{ .Values.imageTag | default .Chart.AppVersion }}
{{- end -}}
