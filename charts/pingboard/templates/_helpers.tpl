{{/*
Helpers: named snippets the templates reuse with `include`. Files starting
with "_" produce no Kubernetes objects. Template comments (like this one)
don't appear in the output; normal "#" comments in the templates do.
*/}}

{{/*
Labels on every object. The app.kubernetes.io/* names are Kubernetes'
recommended labels; tools (and you, with -l) can filter on them.
Call with: include "pingboard.labels" (dict "name" "api" "root" $)
*/}}
{{- define "pingboard.labels" -}}
{{ include "pingboard.selectorLabels" . }}
app.kubernetes.io/part-of: pingboard
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
helm.sh/chart: {{ .root.Chart.Name }}-{{ .root.Chart.Version }}
{{- end }}

{{/*
The subset used in selectors. Selectors can't change after creation, so they
hold only labels that never change (not the chart version).
*/}}
{{- define "pingboard.selectorLabels" -}}
app.kubernetes.io/name: {{ .name }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
{{- end }}

{{/*
Full image name for our own images: [registry/]pingboard-<component>:<tag>.
Call with: include "pingboard.image" (dict "component" "api" "root" $)
*/}}
{{- define "pingboard.image" -}}
{{- $v := .root.Values.image -}}
{{- with $v.registry }}{{ . }}/{{ end }}pingboard-{{ .component }}:{{ required "image.tag is required (the git SHA of the build)" $v.tag }}
{{- end }}

{{/*
Container hardening used by our containers: no privilege escalation, no
Linux capabilities, read-only filesystem.
*/}}
{{- define "pingboard.containerSecurity" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: ["ALL"]
{{- end }}

{{/*
DATABASE_URL built by Kubernetes from the Secret's values ($(VAR) expansion,
from variables defined earlier for the same container).
*/}}
{{- define "pingboard.databaseUrl" -}}
- name: DATABASE_URL
  value: postgresql://$(POSTGRES_USER):$(POSTGRES_PASSWORD)@{{ .Values.database.host }}:5432/$(POSTGRES_DB)
{{- end }}
