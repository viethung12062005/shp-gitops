{{- define "shp-backups.labels" -}}
app.kubernetes.io/name: shp-backups
app.kubernetes.io/part-of: {{ .Values.labelPartOf }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/* "true" when the bucket is configured; empty when nothing is set; fails on a partial configuration. */}}
{{- define "shp-backups.configured" -}}
{{- $b := .Values.backup -}}
{{- $set := 0 -}}
{{- if $b.s3Endpoint }}{{- $set = add $set 1 }}{{- end -}}
{{- if $b.bucket }}{{- $set = add $set 1 }}{{- end -}}
{{- if $b.region }}{{- $set = add $set 1 }}{{- end -}}
{{- if and (gt $set 0) (lt $set 3) -}}
{{- fail "partial backup config: set all three of backup.s3Endpoint, backup.bucket and backup.region in envs/oci/backups.yaml, or leave all three empty" -}}
{{- end -}}
{{- if eq $set 3 }}true{{- end -}}
{{- end }}

{{- define "shp-backups.podSecurityContext" -}}
runAsNonRoot: true
runAsUser: 10001
runAsGroup: 10001
fsGroup: 10001
seccompProfile: { type: RuntimeDefault }
{{- end }}
