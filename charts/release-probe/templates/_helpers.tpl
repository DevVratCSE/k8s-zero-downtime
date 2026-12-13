{{/*
Chart name, truncated to the 63-char DNS label limit.
*/}}
{{- define "release-probe.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Fully qualified app name. If the release name already contains the chart
name it is used as-is, so `helm install release-probe .` gives "release-probe".
*/}}
{{- define "release-probe.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "release-probe.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Selector labels: must never change between releases, or the Deployment
selector becomes immutable-field-invalid.
*/}}
{{- define "release-probe.selectorLabels" -}}
app.kubernetes.io/name: {{ include "release-probe.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "release-probe.labels" -}}
helm.sh/chart: {{ include "release-probe.chart" . }}
{{ include "release-probe.selectorLabels" . }}
app.kubernetes.io/version: {{ include "release-probe.imageTag" . | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: k8s-zero-downtime
{{- end }}

{{- define "release-probe.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "release-probe.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{- define "release-probe.imageTag" -}}
{{- default .Chart.AppVersion .Values.image.tag }}
{{- end }}

{{- define "release-probe.image" -}}
{{- printf "%s:%s" .Values.image.repository (include "release-probe.imageTag" .) }}
{{- end }}

{{/*
Version string reported by the app; defaults to the image tag.
*/}}
{{- define "release-probe.appVersion" -}}
{{- default (include "release-probe.imageTag" .) .Values.app.version }}
{{- end }}
