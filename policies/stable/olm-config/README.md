# OLM configuration

Sets cluster-wide Operator Lifecycle Manager Classic options on the `OLMConfig cluster` singleton.
Each option has its own policy and its own label.

| Policy | Label | What it does |
|---|---|---|
| `policy-olm-config` | `olm-disable-copied-csvs: 'true'` | Sets `disableCopiedCSVs: true` |
| `policy-olm-config-ready-test` | `olm-disable-copied-csvs: 'true'` | Inform: OLM reports the `DisabledCopiedCSVs` condition as True |
| `policy-olm-role-aggregation` | `olm-disable-role-aggregation: 'true'` | Sets `roleAggregation.disable: true` |

AutoShift does not prune, so a field stays as it was last set after its policy is removed. To turn an
option back on, remove its label first. Wait until the policy no longer applies to the cluster, then
set the field back by hand. Setting the field earlier lets enforcement set it back.

## Copied CSVs

An operator installed for all namespaces otherwise has a copy of its CSV in every namespace, which
adds hundreds of large objects to etcd on a hub with many namespaces.

Users without cluster-wide rights stop seeing cluster-wide operators listed in their own namespaces
in the web console. Operators keep working.

## Role aggregation

Mitigates Red Hat security bulletin [RHSB-2026-022](https://access.redhat.com/security/vulnerabilities/RHSB-2026-022)
(CVE-2026-133354). For every CRD that a `ClusterServiceVersion` owns, Operator Lifecycle Manager
Classic creates a `ClusterRole` that aggregates into the default `admin` and `edit` cluster roles. Any
user with namespace-scoped `admin` or `edit` can then create that operator's custom resources, and
some operator controllers act on those resources with cluster-wide privileges.

With aggregation turned off, OLM removes the aggregated rules when each operator next reconciles.
Users who relied on them lose access to those operator APIs in their namespaces. Before you set the
label, review the `RoleBinding` and `ClusterRoleBinding` objects that reference `admin`, `edit` or `view`, and
grant any access users still need with explicit Roles.

The field exists only on OpenShift releases that carry the fix, 4.22.26 and 5.0.4 or later; see
[KCS 7151111](https://access.redhat.com/kb/7151111) for earlier minor versions. On an earlier
release `policy-olm-role-aggregation` stays `NonCompliant` with `unknown field
"spec.features.roleAggregation"` and changes nothing until you upgrade the cluster.

The setting covers only the roles that OLM generates for owned APIs. Some operators create their
own aggregated roles, such as `cert-manager-edit` and `external-secrets-edit`, and namespace `edit`
users keep that access. The bulletin tracks those operators under separate CVEs, fixed by operator
updates.
Turning off aggregation does not revoke access granted some other way, nor undo earlier misuse.
