{{/* True (non-empty) if the HTTPRoute should be rendered: enabled and the API is served. */}}
{{- define "lab-app.routeEnabled" -}}
{{- if and .Values.route.enabled (.Capabilities.APIVersions.Has "gateway.networking.k8s.io/v1/HTTPRoute") }}true{{ end }}
{{- end }}
