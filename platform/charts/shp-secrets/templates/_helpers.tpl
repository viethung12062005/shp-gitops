{{- define "shp-secrets.labels" -}}
app.kubernetes.io/name: shp-secrets
app.kubernetes.io/part-of: {{ .Values.labelPartOf }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}
