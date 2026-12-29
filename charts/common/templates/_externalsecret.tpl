{{- /*
  common.externalsecret: renders ExternalSecrets from `externalSecrets` (a list),
  plus the ServiceAccount they authenticate with.

  The External Secrets Operator copies a value from the store into a normal
  Secret and keeps it up to date. The copy stays when the store or the operator is
  down, so a pod can always start.

  Per entry:
    enabled
    name                 the Secret to create (default: common.fullname)
    namespace            default: the release namespace
    path                 required, the entry in the store, e.g. logins/web/admin
    keys: {}             (optional) key in the Secret -> property in the store.
                         Without it every property is copied under its own name.
    refreshInterval      default 1m
    store: {}            (optional) kind and name, default ClusterSecretStore openbao
    type                 default Opaque
    template:            (optional) for the Secret, not for the ExternalSecret
      labels: {}
      annotations: {}
      data: {}           values built from the properties: "{{ .username }}:{{ .password }}"
    reload               default true: the pods that read it restart after a change
    reloadControllers    (optional) component names, to restart only those

  externalSecretsAccount:
    name: openbao-reader   the account the ClusterSecretStore names. It needs no
                           rights in Kubernetes: the store accepts it by its namespace.
    create: true           false when another chart in the namespace makes it

  The Secret belongs to its ExternalSecret: remove the entry or the app, and the
  copy goes too, as with a SealedSecret. Deleting the CRDs deletes every copy.
*/ -}}
{{- define "common.externalsecret" -}}
{{- $root := .Root }}
{{- $config := .Config | default $root.Values }}
{{- $account := $config.externalSecretsAccount | default $root.Values.externalSecretsAccount | default dict }}
{{- $namespaces := dict }}
{{- range $config.externalSecrets }}
{{- if .enabled }}
{{- $name := .name | default (include "common.fullname" $root) }}
{{- $namespace := .namespace | default $root.Values.namespace | default $root.Release.Namespace }}
{{- $_ := set $namespaces $namespace true }}
{{- $path := required (printf "externalSecrets: %s needs a path" $name) .path }}
{{- $store := .store | default dict }}
{{- $tmpl := .template | default dict }}
{{- $ownLabels := fromYaml (include "common.labels" $root) }}
{{- $extraLabels := dict }}
{{- range $k, $v := ($tmpl.labels | default dict) }}{{- if not (hasKey $ownLabels $k) }}{{- $_ := set $extraLabels $k $v }}{{- end }}{{- end }}
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: {{ $name }}
  namespace: {{ $namespace }}
  labels:
    {{- include "common.labels" $root | nindent 4 }}
  annotations:
    # On a new cluster an app can be there before the operator and its CRDs.
    argocd.argoproj.io/sync-options: SkipDryRunOnMissingResource=true
spec:
  refreshInterval: {{ .refreshInterval | default "1m" }}
  secretStoreRef:
    kind: {{ $store.kind | default "ClusterSecretStore" }}
    name: {{ $store.name | default "openbao" }}
  target:
    name: {{ $name }}
    creationPolicy: Owner
    # An entry that is gone from the store leaves the copy, so the app keeps working.
    deletionPolicy: Retain
    template:
      type: {{ .type | default "Opaque" }}
      metadata:
        labels:
          {{- include "common.labels" $root | nindent 10 }}
          {{- with $extraLabels }}
          {{- toYaml . | nindent 10 }}
          {{- end }}
        {{- with $tmpl.annotations }}
        annotations:
          {{- toYaml . | nindent 10 }}
        {{- end }}
      {{- with $tmpl.data }}
      data:
        {{- toYaml . | nindent 8 }}
      {{- end }}
  {{- if .keys }}
  data:
    {{- range $key, $property := .keys }}
    - secretKey: {{ $key }}
      remoteRef:
        key: {{ $path }}
        property: {{ $property }}
    {{- end }}
  {{- else }}
  dataFrom:
    - extract:
        key: {{ $path }}
  {{- end }}
{{- end }}
{{- end }}
{{- if or (not (hasKey $account "create")) $account.create }}
{{- range $namespace, $_ := $namespaces }}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: {{ $account.name | default "openbao-reader" }}
  namespace: {{ $namespace }}
  labels:
    {{- include "common.labels" $root | nindent 4 }}
automountServiceAccountToken: false
{{- end }}
{{- end }}
{{- end }}
