# mtv AutoShift Policy

Installs the Migration Toolkit for Virtualization Operator and creates the `ForkliftController`. Enable it with
`mtv: 'true'`.

## Who can create a migration plan

The Operator runs migrations with cluster-wide rights, so a user who can create a `Plan` or `Conversion` in one
namespace can reach Secrets in others
([RHSB-2026-022](https://access.redhat.com/security/vulnerabilities/RHSB-2026-022),
[KCS 7151064](https://access.redhat.com/kb/7151064)). Set `mtv-restrict-plans: 'true'` to apply Red Hat's
mitigation, `policy-mtv-admission`:

- The caller must be able to read Secrets in every namespace that the `Plan` or `Conversion` names.
- A `Plan` cannot set `spec.virtV2vImage`.

This is opt-in because it also applies to changes to existing plans. A plan that sets `virtV2vImage` cannot be
changed until the field is removed.

Setting the label back to `'false'` leaves the rule on the cluster. To remove it, then run:

```bash
oc delete validatingadmissionpolicybinding,validatingadmissionpolicy autoshift-mtv-plans
```
