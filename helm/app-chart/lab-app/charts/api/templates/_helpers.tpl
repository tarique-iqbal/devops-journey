{{/* <release>-api: unique per release, so two releases of lab-app share a namespace without clashing. */}}
{{- define "api.fullname" -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/* Labels that never change for a release: used in selectors, which are immutable. */}}
{{- define "api.selectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/* All labels; part-of groups the three tiers of one release. */}}
{{- define "api.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{ include "api.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/component: {{ .Values.component }}
app.kubernetes.io/part-of: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/* Valkey's host and Secret: the values if set, else the valkey subchart of this release. */}}
{{- define "api.valkeyHost" -}}
{{- .Values.valkey.host | default (printf "%s-valkey" .Release.Name) }}
{{- end }}
{{- define "api.valkeySecret" -}}
{{- .Values.valkey.secretName | default (printf "%s-valkey-auth" .Release.Name) }}
{{- end }}
