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
AutoShift adds only the scaffolding a forwarder cannot run without: the collector `ServiceAccount`,
named `<name>-collector` unless the spec says otherwise, and the bindings to `collectorRoles`.

These are separate from the `logging` `ClusterLogForwarder` that the `loki` policy owns, which is
bound to a LokiStack and carries application and infrastructure logs. These need only this operator,
so a cluster forwarding to an external collector does not have to run Loki.

Together with the operator install, this satisfies the Security Technical Implementation Guide rules
`cluster-logging-operator-exist`, `audit-log-forwarding-enabled` and `audit-log-forwarding-uses-tls`.
See [docs/compliance.md](../../../docs/compliance.md).

## Removing the operator
Set `autoshift.io/logging` to `uninstall-operands` to delete the operator's top-level custom
resource instances and keep the operator, or to `uninstall` to delete them and then remove the
operator. Children that the operator's own kinds own are removed by their parent and waited for.
Instances that another operator owns or manages are left alone. `false` removes nothing. Deleting an
operand deletes what it runs, including its data.

| Policy | Runs on | Does |
|---|---|---|
| `policy-logging-remove-operands` | `uninstall`, `uninstall-operands` | Deletes every top-level operand |
| `policy-logging-operands-gone` | `uninstall`, `uninstall-operands` | Inform. NonCompliant until the top-level operands and their children are gone |
| `policy-logging-remove-operator` | `uninstall` | Removes the operator once `operands-gone` is Compliant |

Set the label to `false` once the teardown finishes. The custom resource definitions stay. See
[removing an operator](../../../docs/policy-behavior.md#removing-an-operator).

`tools/testdata/logging-uninstall.yaml` gives the validation suite an operand to
discover. Replace its placeholder kind with one this operator's cluster service version owns.
