{{/* Standard labels for every object of the release. */}}
{{- define "lab-templates.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}

{{/* A two-line block, used to compare include with template in 04-include.yaml. */}}
{{- define "lab-templates.owner" -}}
owner: {{ .Values.app.owner | default "platform-team" }}
tier: {{ .Values.app.tier | lower }}
{{- end }}
