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
Database settings for a container, as "envFrom" and "env" list items.
  urlFromSecret (EKS): only the DATABASE_URL key of the Secret, ready-made.
  otherwise (kind):    all POSTGRES_* keys of the Secret (envFrom), and
                       DATABASE_URL built from them by Kubernetes ($(VAR)
                       expansion, from variables defined earlier).
*/}}
{{- define "pingboard.databaseEnvFrom" -}}
{{- if not .Values.database.urlFromSecret }}
- secretRef:
    name: {{ .Values.database.secretName }}
{{- end }}
{{- end }}

{{- define "pingboard.databaseUrl" -}}
- name: DATABASE_URL
{{- if .Values.database.urlFromSecret }}
  valueFrom:
    secretKeyRef:
      name: {{ .Values.database.secretName }}
      key: DATABASE_URL
{{- else }}
  value: postgresql://$(POSTGRES_USER):$(POSTGRES_PASSWORD)@{{ .Values.database.host }}:5432/$(POSTGRES_DB)
{{- end }}
{{- end }}

{{/*
Pod-level settings shared by our app pods: the service account (= AWS role on
EKS), and no Kubernetes API token mounted: our apps never call the Kubernetes
API, so a stolen token would only be a risk. (Pod Identity mounts its own,
separate token for AWS.)
Call with: include "pingboard.podIdentity" (dict "name" "worker" "root" $)
*/}}
{{- define "pingboard.podIdentity" -}}
serviceAccountName: {{ if .root.Values.serviceAccounts.create }}{{ .name }}{{ else }}default{{ end }}
automountServiceAccountToken: false
{{- end }}
