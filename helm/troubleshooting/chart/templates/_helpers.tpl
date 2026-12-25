{{/* Labels for every object, and the subset the Deployment selects its pods by. */}}
{{- define "lab-app.labels" -}}
{{ include "lab-app.selector" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}
{{- define "lab-app.selector" -}}
app.kubernetes.io/name: lab-app
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}
