# OpenShift Pipelines

Installs the Red Hat OpenShift Pipelines operator and, optionally, has Tekton Results serve TaskRun
logs from LokiStack.

## Policies

| Policy | What it does |
|---|---|
| `policy-pipelines-operator-install` | Installs the operator through the shared operator-install chart |
| `policy-pipelines-results` | Opt-in (`pipelines-results-logs: 'true'`): points Tekton Results at the `loki` policy's LokiStack (TektonConfig `spec.result`: `logs_api`, `logs_type: LOKI`, `loki_stack_name`, `loki_stack_namespace`) |

## Labels

| Label | Default | Description |
|---|---|---|
| `pipelines` | | `'true'` installs the operator |
| `pipelines-subscription-name`, `pipelines-channel`, `pipelines-version`, `pipelines-source`, `pipelines-source-namespace` | | Standard operator labels |
| `pipelines-results-logs` | `'false'` | `'true'` makes Tekton Results serve TaskRun logs from LokiStack |

## Why LokiStack

Step logs exist only as container logs. When a pod is deleted or its node restarts, they are gone,
and the OpenShift console shows "unable to retrieve container logs" for older runs. Tekton Results
keeps the PipelineRun and TaskRun records, and with logs enabled it also serves their logs.

OpenShift Pipelines 1.16 deprecated, and 1.18 removed, Tekton Results storing logs itself (on a
PersistentVolumeClaim, S3 or GCS). The supported path is the OpenShift Logging collector forwarding
TaskRun pod logs to a LokiStack, which Tekton Results then queries. This policy reuses the `loki`
policy: its ClusterLogForwarder already sends application logs, which include TaskRun pods, to its
LokiStack (`loki-lokistack-name`, default `logging-lokistack`, in `openshift-logging`). Enable
`loki` and `logging` with this label. The operator adds the RBAC and the service CA that the Results
API needs to read from LokiStack.

Changes to `spec.result` take effect when the Results API pod restarts.
