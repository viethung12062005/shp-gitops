{{- define "shp-secrets.labels" -}}
app.kubernetes.io/name: shp-secrets
app.kubernetes.io/part-of: {{ .Values.labelPartOf }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "shp-secrets.ociConfigured" -}}
{{- $oci := .Values.oci -}}
{{- $set := 0 -}}
{{- if $oci.vaultOcid }}{{- $set = add $set 1 }}{{- end -}}
{{- if $oci.compartmentOcid }}{{- $set = add $set 1 }}{{- end -}}
{{- if $oci.region }}{{- $set = add $set 1 }}{{- end -}}
{{- if and (gt $set 0) (lt $set 3) -}}
{{- fail "partial oci config: set all three of oci.vaultOcid, oci.compartmentOcid and oci.region in envs/oci/secrets.yaml, or leave all three empty" -}}
{{- end -}}
{{- if eq $set 3 }}true{{- end -}}
{{- end }}
