{{/*
Helpers shared by every chart that depends on lab-common. Called from those charts, so
.Chart and .Values are the calling chart's, not lab-common's.
*/}}

{{/* <release>-<chart>, or the release name if it already ends with the chart name. */}}
{{- define "lab-common.fullname" -}}
{{- if hasSuffix .Chart.Name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}

{{/* Labels that may go in selectors. */}}
{{- define "lab-common.selectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/* All standard labels, plus part-of from the global shop name. */}}
{{- define "lab-common.labels" -}}
{{ include "lab-common.selectorLabels" . }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- with .Values.global }}
{{- with .shopName }}
app.kubernetes.io/part-of: {{ . | lower | replace " " "-" }}
{{- end }}
{{- end }}
{{- end }}
