{{- /*
  ArgoCD Application for a hapihub WORKER release: a second (or third) Helm
  release of charts/hapihub that runs the SAME image/config as the hapihub API
  release but serves no traffic and exists to consume pg-boss jobs. Which jobs
  it runs is its RUN_WORKERS. Used by hapihub-worker.yaml (general background
  jobs) and hapihub-export-worker.yaml (exports only).

  Call with a dict:
    root    — the chart root context ($)
    key     — the deployment-values key holding the release's overrides
              (e.g. "hapihubWorker")
    release — the Helm release name; the Application is
              <namespace>-<release> and every child resource is named after it
              (e.g. "hapihub-worker")

  Gated on BOTH hapihub.enabled and <key>.enabled — a worker is a derivative of
  the hapihub release and meaningless without it. `(default dict)` keeps
  nil-safe on deployments that omit either block.

  Values = deep-merge of the hapihub block with the small <key> override block,
  so image bumps and config changes to hapihub flow to every worker
  automatically (lists REPLACE, they do not append). Overlays disable all
  traffic-facing extras (gateway/HTTPRoute, prune cronjobs, HPA) — a worker gets
  a Service and probes only.

  The guards below are shared by every worker release on purpose: a worker that
  skipped them would arm a second migrate/provision run against the same DB.
*/ -}}
{{- define "argocd-applications.hapihubWorkerApplication" -}}
{{- $root := .root }}
{{- $key := .key }}
{{- $release := .release }}
{{- $worker := index $root.Values $key | default dict }}
{{- if and (($root.Values.hapihub | default dict).enabled) ($worker.enabled) }}
{{- $manualDeployment := ($root.Values.hapihub | default dict).manualDeployment | default false }}
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: {{ $root.Values.global.namespace }}-{{ $release }}
  namespace: argocd
  annotations:
    argocd.argoproj.io/sync-wave: "3"
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: default

  source:
    path: charts/hapihub
    repoURL: {{ $root.Values.argocd.repoURL }}
    targetRevision: {{ $root.Values.argocd.targetRevision | default "main" }}
    helm:
      releaseName: {{ $release }}
      valuesObject:
        {{- $base := omit $root.Values.hapihub "minio" "valkey" "mailpit" "manualDeployment" }}
        {{- /* The shared gate belongs to hapihub, never to worker overrides. */}}
        {{- $overrides := omit $worker "enabled" "manualDeployment" }}
        {{- $merged := mergeOverwrite (deepCopy $base) $overrides }}
        {{- if $manualDeployment }}
        {{- $_ := set $merged "manualDeployment" true }}
        {{- end }}
        {{- /* roleSplit's PreSync Jobs (provision-db-roles, migrate) must run ONCE,
             from the API release only. A worker is a SECOND release against the
             SAME database in a SEPARATE, independently-syncing Application, so if an
             overlay sets hapihub.roleSplit.enabled the worker would arm its own
             copies — two concurrent `hapihub migrate` runs racing the drizzle ledger
             (out-of-order rows silently skip migrations, unrecoverable) plus two
             adoption passes contending on ALTER TABLE OWNER locks. Force them off
             structurally so no overlay can arm them (mono#4147 stage-2). Explicit
             false, not key-drop — the templates gate on `ne … false` because sprig
             `default true` re-enables an absent value. Injected only when roleSplit
             is on, so prod (no roleSplit) renders byte-identical. */ -}}
        {{- if (($merged.roleSplit) | default dict).enabled }}
        {{- $merged = mergeOverwrite $merged (dict "roleSplit" (dict "provision" (dict "enabled" false) "migrateJob" (dict "enabled" false))) }}
        {{- end }}
        {{- /* Same one-owner rule for the dpop_jti_seen prune (PR #451): the
             superuser provision-dpop-pruner PreSync Job must run ONCE, from the
             API release. If an overlay enables hapihub.pruneExpiredDpopJti, a
             worker inherits it via the deep-merge and would arm its OWN superuser
             provisioner (role create + grants racing the API's). Force the worker's
             provisioner off structurally so no overlay can arm it. The worker's
             pruneExpiredDpopJti.enabled itself is set false in the prod overlay so
             the CronJob renders once; this guard covers the provision Job the same
             way. Injected only when the prune is on, so envs without it render
             byte-identical. */ -}}
        {{- if (($merged.pruneExpiredDpopJti) | default dict).enabled }}
        {{- $merged = mergeOverwrite $merged (dict "pruneExpiredDpopJti" (dict "provision" (dict "enabled" false))) }}
        {{- end }}
        {{- toYaml $merged | nindent 8 }}
        global: {{ $root.Values.global | toYaml | nindent 10 }}
        {{- /* chartRepo/chartVersion pin the standalone Application's OCI source, not
               hapihub's client config — strip them so setting them can't leak into
               the worker's minio/valkey valuesObject. */}}
        minio: {{ mergeOverwrite (omit (deepCopy $root.Values.minio) "chartRepo" "chartVersion") ($root.Values.hapihub.minio | default dict) | toYaml | nindent 10 }}
        valkey: {{ mergeOverwrite (omit (deepCopy $root.Values.valkey) "chartRepo" "chartVersion") ($root.Values.hapihub.valkey | default dict) | toYaml | nindent 10 }}
        mailpit: {{ mergeOverwrite (deepCopy $root.Values.mailpit) ($root.Values.hapihub.mailpit | default dict) | toYaml | nindent 10 }}

  destination:
    server: https://kubernetes.default.svc
    namespace: {{ $root.Values.global.namespace }}

  syncPolicy:
    {{- if not $manualDeployment }}
    automated:
      prune: true
      selfHeal: true
    {{- end }}
    syncOptions:
      - CreateNamespace=false
    retry:
      {{- if $manualDeployment }}
      limit: 0
      {{- else }}
      limit: 5
      {{- end }}
      backoff:
        duration: 10s
        maxDuration: 5m
{{- end }}
{{- end }}
