# cluster-monitoring

Manages the platform monitoring stack's settings in `openshift-monitoring/cluster-monitoring-config`
from values. The usual reason is persistent storage: the platform Prometheus and Alertmanager run on
`emptyDir` by default, so every pod restart loses their history.

| Policy | What it does |
|---|---|
| `policy-cluster-monitoring-config` | Merges `config.clusterMonitoring` into the `config.yaml` of `cluster-monitoring-config` (enforce) |
| `policy-cluster-monitoring-config-test` | Reports whether the `monitoring` cluster operator is Available and not Degraded (inform) |

## Configuration

| Key | Meaning |
|---|---|
| `autoshift.io/cluster-monitoring` | `'true'` places the policies |
| `config.clusterMonitoring` | Required. A fragment of `config.yaml` in `cluster-monitoring-config`, written in the same shape |

Example: 15 days of Prometheus history on Red Hat OpenShift Data Foundation block storage.

```yaml
clusters:
  my-cluster:
    labels:
      cluster-monitoring: 'true'
    config:
      clusterMonitoring:
        prometheusK8s:
          retention: 15d
          retentionSize: 85GB
          volumeClaimTemplate:
            spec:
              storageClassName: ocs-storagecluster-ceph-rbd
              resources:
                requests:
                  storage: 100Gi
        alertmanagerMain:
          volumeClaimTemplate:
            spec:
              storageClassName: ocs-storagecluster-ceph-rbd
              resources:
                requests:
                  storage: 10Gi
```

Size the volume from the ingestion rate: samples per second
(`rate(prometheus_tsdb_head_samples_appended_total[1h])`) times bytes per sample (about 1.5 in
compacted blocks) times the retention in seconds, plus the write-ahead log. Set `retentionSize`
below the volume size so that compaction always has room.

## Behavior

- The fragment is merged over the cluster's existing `config.yaml`: maps merge key by key, the
  fragment wins, and lists such as `tolerations` are replaced whole. Keys that other writers own,
  such as `enableUserWorkload` from the `user-workload-monitoring` policy, are kept.
- The ConfigMap is written only when the merge would change it. In the steady state the policy
  emits nothing, so it does not fight other controllers that rewrite the same ConfigMap.
- The merge cannot set a key to `false`, `0` or an empty string over an existing value. Remove such
  a key from the ConfigMap by hand.
- A placed policy without `config.clusterMonitoring` fails to resolve with a message naming the key.
- Changing a `volumeClaimTemplate` recreates the Prometheus and Alertmanager pods. History held on
  `emptyDir` is lost at that point. A volume cannot shrink later.

This coexists with the `infra-nodes` policy, which merges each component's infra `nodeSelector`
and `tolerations` into the same `config.yaml` the same way. Leave those keys out of this fragment
when `infra-nodes` is set: if both set the same key, the two policies overwrite each other.

## Placement

Every cluster, hub or managed, with the label `autoshift.io/cluster-monitoring: 'true'`.
Set the label in the values files, never directly on a cluster.

## Layout

```
cluster-monitoring/
  kustomization.yaml            # entry point: generators: [policy-generator-config.yaml]
  policy-generator-config.yaml  # the PolicyGenerator: policy graph, remediation, evaluation interval
  placement.yaml                # Placement predicate and tolerations
  manifests/
    cluster-monitoring-config.yaml  # object-templates-raw: read, merge, assert when different
  test/
    cluster-monitoring-healthy.yaml # inform: the monitoring cluster operator is healthy
```

## Test locally

```bash
# Render this directory as the repo-server CMP does (needs: make install-policy-generator)
scripts/pg-render.sh policies/stable/cluster-monitoring

# Full validation: render, hub and spoke template resolution, label contract
make test
```
