{{/* Labels of one workload: dict "name" <app name> "root" $ */}}
{{- define "shp-data.labels" -}}
app.kubernetes.io/name: {{ .name }}
app.kubernetes.io/part-of: {{ .root.Values.labelPartOf }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
{{- end }}
{{- define "shp-data.selector" -}}
app.kubernetes.io/name: {{ . }}
{{- end }}
{{/* Pod security context shared by every container: Pod Security Admission "restricted" (NFR-SEC7). */}}
{{- define "shp-data.podSecurityContext" -}}
runAsNonRoot: true
runAsUser: 999
runAsGroup: 999
fsGroup: 999
seccompProfile: { type: RuntimeDefault }
{{- end }}
{{- define "shp-data.containerSecurityContext" -}}
allowPrivilegeEscalation: false
capabilities: { drop: [ALL] }
{{- end }}
{{/* Ingress rule for a list of clients: dict "clients" <list> "port" <int> */}}
{{- define "shp-data.clientsFrom" -}}
- from:
    {{- range .clients }}
    - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: {{ .namespace }} } }
      {{- with .podSelector }}
      podSelector:
        matchLabels: {{- toYaml . | nindent 10 }}
      {{- end }}
    {{- end }}
  ports: [ { port: {{ .port }}, protocol: TCP } ]
{{- end }}
