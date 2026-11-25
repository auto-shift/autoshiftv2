# logging

Installs the Red Hat OpenShift Logging operator and creates the `ClusterLogForwarder` objects named
in `config.logging.forwarders`.

| Policy | What it does |
|---|---|
| `policy-logging-operator-install` | namespace and `OperatorPolicy` |
| `policy-logging-forwarders` | one `ClusterLogForwarder` per `config.logging.forwarders` entry |

Nothing is created until the list is set. Each entry's `spec` is `ClusterLogForwarder` schema passed
through verbatim, so inputs, filters, tuning, and any output type a later release adds work with no
change here, and several forwarders with different destinations and retention can run side by side.
AutoShift adds the scaffolding a forwarder cannot run without, and fills only what an entry leaves
out:

| Left out | Filled with |
|---|---|
| `spec.serviceAccount.name` | A `ServiceAccount` named `<name>-collector` |
| `spec.pipelines` | One pipeline, `<name>-pipeline`, from the entry's `inputRefs` to every output. `inputRefs` defaults to `application`, `infrastructure` and `audit`. An entry with no pipelines and no outputs fails |
| `collectorRoles` | A `ClusterRoleBinding` to `collect-<type>-logs` for each input type the pipelines read, or `collect-audit-logs` when they read none of the three |
| `tls` on a `lokiStack` output | The service CA from the `openshift-service-ca.crt` ConfigMap |

A forwarder with a `lokiStack` output also gets a binding to `logging-collector-logs-writer`, which
writing to a LokiStack requires.

```yaml
config:
  logging:
    forwarders:
      - name: 'app-infra'
        inputRefs:
          - 'application'
          - 'infrastructure'
        spec:
          outputs:
            - name: 'lokistack'
              type: 'lokiStack'
              lokiStack:
                target:
                  name: 'logging-lokistack'
                  namespace: 'openshift-logging'
                authentication:
                  token:
                    from: 'serviceAccount'
```

Set the `logging-install-plan-approval` label to `Manual` to hold operator upgrades for approval.

These are separate from the `logging` `ClusterLogForwarder` that the `loki` policy owns, which is
bound to a LokiStack and carries application and infrastructure logs. These need only this operator,
so a cluster forwarding to an external collector does not have to run Loki.

Together with the operator install, this satisfies the Security Technical Implementation Guide rules
`cluster-logging-operator-exist`, `audit-log-forwarding-enabled` and `audit-log-forwarding-uses-tls`.
See [docs/compliance.md](../../../docs/compliance.md).
