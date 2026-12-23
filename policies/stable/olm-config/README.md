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

**This is opt-in, and recommended** for new clusters and for any cluster where untrusted users hold `admin`
or `edit` in a namespace. Set `olm-disable-role-aggregation: 'true'`. The profiles show it commented out.

With aggregation turned off, OLM removes the aggregated rules when each operator next reconciles.
Users who relied on them lose access to those operator APIs in their namespaces. Before you set the
label, review the `RoleBinding` and `ClusterRoleBinding` objects that reference `admin`, `edit` or `view`.
Include ServiceAccounts: OpenShift Pipelines binds `edit` to the `pipeline` ServiceAccount in each
namespace, so a pipeline that creates operator resources needs its own grant.

### Granting access that users still need

OLM keeps the cluster roles it generates, named `<plural>.<group>-<version>-admin`, `-edit` and
`-view`. Bind one in the namespace that needs it:

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: team-a-alerting-rules
  namespace: team-a
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: alertingrules.loki.grafana.com-v1-edit
subjects:
  - apiGroup: rbac.authorization.k8s.io
    kind: Group
    name: team-a
```

To keep an API aggregated for every namespace `admin` and `edit` user instead, list it in
`config.olmConfig.roleAggregation.enableAPIs`. Each entry needs `group` and `kind`:

```yaml
config:
  olmConfig:
    roleAggregation:
      enableAPIs:
        - group: loki.grafana.com
          kind: AlertingRule
```

List only APIs that are safe for tenants. An API that the bulletin names, such as the Red Hat
Advanced Cluster Security for Kubernetes `Central`, reopens the escalation path. The policy owns the
whole list: removing an entry revokes the access, and an entry added by hand is removed.

### Limits

The field exists only on OpenShift releases that carry the fix, 4.22.26 and 5.0.4 or later; see
[KCS 7151111](https://access.redhat.com/kb/7151111) for earlier minor versions. On an earlier
release `policy-olm-role-aggregation` stays `NonCompliant` with `unknown field
"spec.features.roleAggregation"` and changes nothing until you upgrade the cluster.

The setting covers only the roles that OLM generates for owned APIs. Some operators create their
own aggregated roles, such as `cert-manager-edit` and `external-secrets-edit`, and namespace `edit`
users keep that access. The bulletin tracks those operators under separate CVEs, fixed by operator
updates.
Turning off aggregation does not revoke access granted some other way, nor undo earlier misuse.
