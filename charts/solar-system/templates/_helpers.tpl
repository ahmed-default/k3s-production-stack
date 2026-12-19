{{/*
Names. Kept short and deterministic so the objects are predictable:
  release "solar-system" + chart "solar-system" -> "solar-system"
  mongo objects are always "<fullname>-mongo"
*/}}
{{- define "solar-system.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "solar-system.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := include "solar-system.name" . -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "solar-system.mongo.fullname" -}}
{{- printf "%s-mongo" (include "solar-system.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Labels that go on every object. These are metadata: they say where an object
came from. They are deliberately NOT used as selectors, because a selector
cannot be changed after the fact and these values change with every chart
version.
*/}}
{{- define "solar-system.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/name: {{ include "solar-system.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: {{ include "solar-system.name" . }}
{{- end -}}

{{/*
Selector labels. The component is part of the selector, so the app Deployment
and the mongo Deployment can never select each other's pods.
*/}}
{{- define "solar-system.app.selectorLabels" -}}
app.kubernetes.io/name: {{ include "solar-system.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: app
{{- end -}}

{{- define "solar-system.mongo.selectorLabels" -}}
app.kubernetes.io/name: {{ include "solar-system.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: mongo
{{- end -}}

{{/*
The name of the Secret that holds the MongoDB username and password.
Empty in values means "<fullname>-mongo-auth", which is the name the workflow
seals. The chart never creates this Secret: in a real setup it comes from a
committed SealedSecret, and in CI it comes from one generated during the run.
*/}}
{{- define "solar-system.mongo.authSecretName" -}}
{{- default (printf "%s-mongo-auth" (include "solar-system.fullname" .)) .Values.mongo.auth.existingSecret -}}
{{- end -}}
