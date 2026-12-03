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

{{- /* The tag of both images: imageTag, or else the chart's appVersion. */ -}}
{{- define "qna-board.imageTag" -}}
{{ .Values.imageTag | default .Chart.AppVersion }}
{{- end -}}
