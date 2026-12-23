# loki

Installs the Loki Operator and creates the `LokiStack` that stores cluster logs, the forwarder that
sends them there, and the logging view in the OpenShift web console.

| Policy | What it does |
|---|---|
| `policy-loki-operator-install` | namespace and `OperatorPolicy` |
| `policy-loki-stack-install` | object storage bucket, its Secret, and the `LokiStack` |
| `policy-loki-logging-forwarder` | `ClusterLogForwarder` for application and infrastructure logs. Needs `logging: 'true'` |
| `policy-loki-cluster-observ-logging-ui` | logging view in the web console. Needs `coo: 'true'` |

The bucket comes from Red Hat OpenShift Data Foundation, so set `odf: 'true'` as well.

## Retention

Without a retention period, Loki never deletes logs and the bucket keeps growing. Set one:

```yaml
config:
  loki:
    retention:
      days: 30
      streams:
        - selector: '{log_type="infrastructure"}'
          days: 7
          priority: 1
```

- **Existing logs are included.** Logs that are already older than the period are deleted.
- **Deletion is not immediate.** Loki deletes expired logs in the background, which can take several hours.
- **`streams` in your values are the full list.** A stream you remove or change is replaced on the cluster.
- **Removing `retention` does not turn it off.** The period on the `LokiStack` stays until you remove it
  there by hand.

## Size

Set the size with the `loki-size` label. `1x.extra-small`, the default, runs 13 pods. Its three ingesters
each request 1 CPU and 5376Mi of memory, and its two queriers each request 1500m CPU and 3Gi, so a small
cluster might not have room for it.

## Limits and network policies

`config.loki.limits` is the `limits` section of the `LokiStack`, passed through, so every limit the
operator supports works:

```yaml
config:
  loki:
    networkPolicies: 'RestrictIngressEgress'
    limits:
      global:
        ingestion:
          perStreamRateLimit: 5
        queries:
          maxChunksPerQuery: 2000000
```

`networkPolicies: 'RestrictIngressEgress'` allows only the traffic that Loki needs, for hardened clusters.

## Storage schema

AutoShift creates the `LokiStack` with schema `v13`. Schemas `v11` and `v12` are deprecated. When you
adopt a `LokiStack` that uses one of them, add a `v13` entry with a future `effectiveDate` before you
upgrade the operator.
