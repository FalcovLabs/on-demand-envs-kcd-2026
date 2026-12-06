{{- /*
The host of an entry point: the environment's host with -<name> after its
first label, so demo.example.com gives demo-api.example.com. The Gateway's
wildcard certificate and DNS record already cover it. The app's chart
derives the same host for its route (route.extraHosts in qna-board), and
make lint checks that both charts agree.
Usage: include "scale-to-zero.entryPointHost" (list $.Values.host .name)
*/ -}}
{{- define "scale-to-zero.entryPointHost" -}}
{{- regexReplaceAll "^([^.]+)" (index . 0) (printf "${1}-%s" (index . 1)) -}}
{{- end -}}

{{- /*
What every InterceptorRoute of the environment scales on.
Usage: include "scale-to-zero.scalingMetric" $
*/ -}}
{{- define "scale-to-zero.scalingMetric" -}}
# Requests in progress per pod. Every Deployment runs one pod at most, so
# any request starts it, and the value only matters above one pod.
concurrency:
  targetValue: 100
# Requests counted over requestRateWindow. The waiting page answers in
# about a millisecond, too fast to show in the requests in progress,
# which the scaler only samples twice a second. This count still sees it.
requestRate:
  targetValue: 100
  window: {{ .Values.requestRateWindow }}
  # The API server's default, written out because Argo CD would otherwise
  # show the route as out of sync.
  granularity: 1s
{{- end -}}
