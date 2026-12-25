{{/* Labels for every object, and the selector subset. */}}
{{- define "lab-secure.labels" -}}
app.kubernetes.io/name: lab-secure
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}
{{- define "lab-secure.selector" -}}
app.kubernetes.io/name: lab-secure
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/* The Secret holding the password: an existing one, or <release>-auth rendered by the chart. */}}
{{- define "lab-secure.secretName" -}}
{{- .Values.auth.existingSecret | default (printf "%s-auth" .Release.Name) }}
{{- end }}
