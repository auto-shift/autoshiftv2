# OpenShift Pipelines

Installs the Red Hat OpenShift Pipelines operator and, optionally, turns on log storage in Tekton
Results.

## Policies

| Policy | What it does |
|---|---|
| `policy-pipelines-operator-install` | Installs the operator through the shared operator-install chart |
| `policy-pipelines-results` | Opt-in (`pipelines-results-logs: 'true'`): creates the `tekton-results-logs` volume and sets TektonConfig `spec.result` so Tekton Results archives every step's log |
| `policy-pipelines-results-ready-test` | Inform: the log volume is Bound |

## Labels

| Label | Default | Description |
|---|---|---|
| `pipelines` | | `'true'` installs the operator |
| `pipelines-subscription-name`, `pipelines-channel`, `pipelines-version`, `pipelines-source`, `pipelines-source-namespace` | | Standard operator labels |
| `pipelines-results-logs` | `'false'` | `'true'` turns on Tekton Results log storage |

## Config

```yaml
config:
  pipelines:
    results:
      logs:
        pvcSize: 20Gi          # File storage for archived step logs
        storageClassName: ''   # empty = cluster default
```

## Why log storage

Step logs exist only as container logs. When a pod is deleted or its node restarts, the logs are
gone, and the OpenShift console shows "unable to retrieve container logs" for older runs. With
`logs_api` on, Tekton Results archives the logs, and the console reads the archive when the pod log
is unavailable. Both `spec.result.logs_api` and `spec.result.watcher.logs_api` are set: the first
turns on the logs API, the second makes the watcher upload the logs.
