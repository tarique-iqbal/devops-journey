{{/*
Named templates ("partials") used by the other templates. Files starting with _ render no
object of their own. Each define is called with include "<name>" <context>.
*/}}

{{/* The chart name, cut to 63 characters (the limit for a label value). */}}
{{- define "lab-site.name" -}}
{{- .Chart.Name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
The name for every object: the release name if it already contains the chart name
(lab-site), otherwise <release>-<chart> (team-a-lab-site), so two releases never collide.
*/}}
{{- define "lab-site.fullname" -}}
{{- if contains .Chart.Name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}

{{/* chart name and version, as in lab-site-0.1.0, for the helm.sh/chart label. */}}
{{- define "lab-site.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/* Labels that never change for a release: used in selectors, which are immutable. */}}
{{- define "lab-site.selectorLabels" -}}
app.kubernetes.io/name: {{ include "lab-site.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/* All labels: the selector labels plus ones that may change on upgrade. */}}
{{- define "lab-site.labels" -}}
helm.sh/chart: {{ include "lab-site.chart" . }}
{{ include "lab-site.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}
