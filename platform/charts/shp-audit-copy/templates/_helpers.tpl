{{- define "shp-audit-copy.labels" -}}
app.kubernetes.io/name: audit-immutable-copy
app.kubernetes.io/part-of: {{ .Values.labelPartOf }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}
{{- define "shp-audit-copy.configured" -}}
{{- $s3Set := 0 -}}
{{- range list .Values.s3.endpoint .Values.s3.bucket .Values.s3.region -}}
{{- if . }}{{- $s3Set = add $s3Set 1 }}{{- end -}}
{{- end -}}
{{- if and (gt $s3Set 0) (lt $s3Set 3) -}}
{{- fail "partial audit-copy config: set all three of s3.endpoint, s3.bucket and s3.region in envs/oci/audit-copy.yaml, or leave all three empty" -}}
{{- end -}}
{{- if and (eq $s3Set 0) .Values.image.digest -}}
{{- fail "partial audit-copy config: image.digest is set while s3.* fields are empty" -}}
{{- end -}}
{{- if eq $s3Set 3 -}}
{{- if not .Values.image.repository }}{{ fail "image.repository is required when s3.* is configured" }}{{ end -}}
{{- if not .Values.image.digest }}{{ fail "image.digest is required when s3.* is configured" }}{{ end -}}
{{- if not (regexMatch "^sha256:[a-f0-9]{64}$" .Values.image.digest) }}{{ fail "image.digest must be a sha256 digest" }}{{ end -}}
{{- $verifyDeadline := 3600 -}}
{{- if not (kindIs "invalid" .Values.verifyActiveDeadlineSeconds) -}}
{{- $verifyDeadline = int .Values.verifyActiveDeadlineSeconds -}}
{{- end -}}
{{- if or (le $verifyDeadline 0) (ge $verifyDeadline 7200) -}}
{{- fail (printf "verifyActiveDeadlineSeconds must be between 1 and 7199 (got %d)" $verifyDeadline) -}}
{{- end -}}
true{{- end -}}
{{- end }}
