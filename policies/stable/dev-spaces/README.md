# dev-spaces

Installs the Red Hat OpenShift Dev Spaces operator and creates the `CheCluster` that runs the Dev
Spaces server, dashboard and gateway, so users can open workspaces.

| Policy | What it does |
|---|---|
| `policy-devspaces-operator-install` | namespace and `OperatorPolicy` |
| `policy-devspaces-instance` | the `openshift-devspaces` namespace and `CheCluster` `devspaces`, with `config.dev-spaces.checluster` merged over a small base spec |
| `policy-devspaces-ready-test` | inform only: the `CheCluster` reports `chePhase: Active` |

Enable it with `dev-spaces: 'true'` on the clusterset or cluster. Any `CheCluster` spec field can go
under `config.dev-spaces.checluster`; maps merge key by key and lists replace. The instance uses
`musthave` so the operator's own defaults are left alone, which means a key removed from config stays
on the cluster until it is removed by hand. OLM installs the DevWorkspace Operator as a dependency of
the Dev Spaces operator.

To develop AutoShift itself in Dev Spaces, open the repository from the dashboard: see
[OpenShift Dev Spaces](../../../docs/developer-guide.md#openshift-dev-spaces) in the developer guide.

## Removing the operator
Set `autoshift.io/dev-spaces` to `uninstall-operands` to delete the operator's top-level custom
resource instances and keep the operator, or to `uninstall` to delete them and then remove the
operator. Children that the operator's own kinds own are removed by their parent and waited for.
Instances that another operator owns or manages are left alone. `false` removes nothing. Deleting an
operand deletes what it runs, including its data.

| Policy | Runs on | Does |
|---|---|---|
| `policy-devspaces-remove-operands` | `uninstall`, `uninstall-operands` | Deletes every top-level operand |
| `policy-devspaces-operands-gone` | `uninstall`, `uninstall-operands` | Inform. NonCompliant until the top-level operands and their children are gone |
| `policy-devspaces-remove-operator` | `uninstall` | Removes the operator once `operands-gone` is Compliant |

Set the label to `false` once the teardown finishes. The custom resource definitions stay. See
[removing an operator](../../../docs/policy-behavior.md#removing-an-operator).

`tools/testdata/dev-spaces-uninstall.yaml` gives the validation suite an operand to
discover. Replace its placeholder kind with one this operator's cluster service version owns.
