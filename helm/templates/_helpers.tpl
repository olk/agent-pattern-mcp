{{/* Chart name. */}}
{{- define "agent-pattern-mcp.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/* Release-scoped base name; values.fullnameOverride pins it to agent-pattern-mcp. */}}
{{- define "agent-pattern-mcp.fullname" -}}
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

{{/* Immutable selector labels. */}}
{{- define "agent-pattern-mcp.selectorLabels" -}}
app.kubernetes.io/name: {{ include "agent-pattern-mcp.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/* Common labels. */}}
{{- define "agent-pattern-mcp.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "agent-pattern-mcp.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/* ConfigMap name. */}}
{{- define "agent-pattern-mcp.configMapName" -}}
{{- printf "%s-config" (include "agent-pattern-mcp.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/* Name of the pre-existing Secret holding the OpenCode Go API key. */}}
{{- define "agent-pattern-mcp.apiKeySecretName" -}}
{{- required "opencodeApiKey.name is required (name of an existing Secret in namespace ai; see README)" .Values.opencodeApiKey.name -}}
{{- end }}

{{/* Render-time guards. */}}
{{- define "agent-pattern-mcp.validate" -}}
{{- if ne .Release.Namespace .Values.namespace -}}
{{- fail (printf "the chart must be installed into namespace %q (got %q): use `helm ... --namespace %s`" .Values.namespace .Release.Namespace .Values.namespace) -}}
{{- end -}}
{{- if ne .Values.service.type "ClusterIP" -}}
{{- fail (printf "service.type must be \"ClusterIP\" (got %q): exposure is restricted to other pods in the cluster" .Values.service.type) -}}
{{- end -}}
{{- if not (has .Values.service.sessionAffinity (list "ClientIP" "None")) -}}
{{- fail (printf "service.sessionAffinity must be \"ClientIP\" or \"None\" (got %q)" .Values.service.sessionAffinity) -}}
{{- end -}}
{{- if lt (int .Values.replicaCount) 1 -}}
{{- fail (printf "replicaCount must be >= 1 (got %v)" .Values.replicaCount) -}}
{{- end -}}
{{- if not .Values.opencodeApiKey.name -}}
{{- fail "opencodeApiKey.name is required (name of a pre-existing Secret in namespace ai; see README)" -}}
{{- end -}}
{{- if not .Values.llm.baseUrl -}}
{{- fail "llm.baseUrl is required (GENERATOR_BASE_URL must be set)" -}}
{{- end -}}
{{- if not .Values.llm.model -}}
{{- fail "llm.model is required (GENERATOR_MODEL must be set)" -}}
{{- end -}}
{{- if not (hasPrefix "/" (printf "%v" .Values.app.embeddingCache)) -}}
{{- fail (printf "app.embeddingCache must be an absolute path (got %q)" .Values.app.embeddingCache) -}}
{{- end -}}
{{- end }}
