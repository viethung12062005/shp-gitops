{{- define "shp-audit-copy.labels" -}}
app.kubernetes.io/name: audit-immutable-copy
app.kubernetes.io/part-of: {{ .Values.labelPartOf }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}
{{- define "shp-audit-copy.configured" -}}
{{- $set := 0 -}}
{{- range list .Values.s3.endpoint .Values.s3.bucket .Values.s3.region .Values.image.repository .Values.image.digest -}}
{{- if . }}{{- $set = add $set 1 }}{{- end -}}
{{- end -}}
{{- if and (gt $set 0) (lt $set 5) }}{{ fail "partial audit-copy config: set all S3 and image fields or leave all empty" }}{{ end -}}
{{- if eq $set 5 }}{{- if not (regexMatch "^sha256:[a-f0-9]{64}$" .Values.image.digest) }}{{ fail "image.digest must be a sha256 digest" }}{{ end }}true{{ end -}}
{{- end }}
