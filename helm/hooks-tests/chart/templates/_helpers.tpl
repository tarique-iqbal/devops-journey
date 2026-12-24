{{/* The name for every object: the release name if it contains the chart name, else <release>-<chart>. */}}
{{- define "lab-notes.fullname" -}}
{{- if contains .Chart.Name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}

{{/* Labels that never change for a release: used in selectors, which are immutable. */}}
{{- define "lab-notes.selectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Labels for hook objects, test pods and the warmup Job: the release, but without
app.kubernetes.io/name, so the Service and the Deployment never select their pods.
Call: include "lab-notes.hookLabels" (dict "root" . "component" "hook-seed")
*/}}
{{- define "lab-notes.hookLabels" -}}
helm.sh/chart: {{ printf "%s-%s" .root.Chart.Name .root.Chart.Version }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/* All labels of the release's own objects. */}}
{{- define "lab-notes.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{ include "lab-notes.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
The Job spec shared by the hook Jobs: one busybox container running files/hook.sh <action>
from the hook ConfigMap, with the PVC at /data when "data" is true. backoffLimit 0 makes a
failing hook fail at once instead of retrying for minutes.
Call: include "lab-notes.hookJobSpec" (dict "root" . "action" "seed" "data" true)
*/}}
{{- define "lab-notes.hookJobSpec" -}}
{{- $root := .root -}}
backoffLimit: 0
template:
  metadata:
    labels:
      {{- include "lab-notes.hookLabels" (dict "root" $root "component" (printf "hook-%s" .action)) | nindent 6 }}
  spec:
    restartPolicy: Never
    containers:
      - name: {{ .action }}
        image: {{ $root.Values.toolsImage }}
        command: ["sh", "/scripts/hook.sh", {{ .action | quote }}]
        env:
          - name: RELEASE
            value: {{ $root.Release.Name | quote }}
          - name: REVISION
            value: {{ $root.Release.Revision | quote }}
          - name: CHART
            value: {{ printf "%s-%s" $root.Chart.Name $root.Chart.Version | quote }}
          - name: TITLE
            value: {{ $root.Values.title | quote }}
          - name: TARGET
            value: {{ $root.Values.schemaVersion | quote }}
        volumeMounts:
          - name: scripts
            mountPath: /scripts
          {{- if .data }}
          - name: data
            mountPath: /data
          {{- end }}
    volumes:
      - name: scripts
        configMap:
          name: {{ include "lab-notes.fullname" $root }}-scripts
      {{- if .data }}
      - name: data
        persistentVolumeClaim:
          claimName: {{ include "lab-notes.fullname" $root }}-data
      {{- end }}
{{- end }}
