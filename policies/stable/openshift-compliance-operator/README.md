# openshift-compliance-operator

Installs the Compliance Operator, runs the scans named in `config.compliance.scans`, applies the
remediations you select, and reports the findings that need a person.

| Policy | What it does |
|---|---|
| `policy-compliance-operator-install` | namespace and `OperatorPolicy` |
| `policy-stig-scan` | one `ScanSettingBinding` per configured scan, plus the scan Role |
| `policy-stig-scan-test` | inform: each configured `ComplianceSuite` reached `DONE` |
| `policy-stig-manual-review` | inform: every `MANUAL` result and every `FAIL` with no remediation |
| `policy-auto-remediate` | sets `spec.apply` on each remediation from `autoApply` and `exclude` |

Profiles are pinned to a version and the scan name carries it, so adopting a new Security Technical
Implementation Guide release means adding an entry rather than inheriting one. `autoApply` defaults
to false: adding a scan gives you findings and no cluster changes.

`exclude` is a reject list. Naming a remediation sets `apply: false` rather than declining to set
it true, so adding a name after the fact reverts that remediation.

`policy-auto-remediate` reads the scan configuration on the hub but looks up
`ComplianceRemediation` objects spoke side, because each cluster has its own set produced by its
own scan.

Full walkthrough: [docs/compliance.md](../../../docs/compliance.md).

## Removing the operator
Set `autoshift.io/compliance` to `uninstall-operands` to delete the operator's top-level custom
resource instances and keep the operator, or to `uninstall` to delete them and then remove the
operator. Children that the operator's own kinds own are removed by their parent and waited for.
Instances that another operator owns or manages are left alone. `false` removes nothing. Deleting an
operand deletes what it runs, including its data.

| Policy | Runs on | Does |
|---|---|---|
| `policy-compliance-remove-operands` | `uninstall`, `uninstall-operands` | Deletes every top-level operand |
| `policy-compliance-operands-gone` | `uninstall`, `uninstall-operands` | Inform. NonCompliant until the top-level operands and their children are gone |
| `policy-compliance-remove-operator` | `uninstall` | Removes the operator once `operands-gone` is Compliant |

Set the label to `false` once the teardown finishes. The custom resource definitions stay. See
[removing an operator](../../../docs/policy-behavior.md#removing-an-operator).

`tools/testdata/openshift-compliance-operator-uninstall.yaml` gives the validation suite an operand to
discover. Replace its placeholder kind with one this operator's cluster service version owns.
