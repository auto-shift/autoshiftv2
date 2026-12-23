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

## Output and filter examples

Use these inside the `spec` of a forwarder.

Azure Monitor, through the Logs Ingestion API. Do not use the `azureMonitor` output: it is deprecated
and a future release removes it.

```yaml
outputs:
  - name: 'azure'
    type: 'azureLogsIngestion'
    azureLogsIngestion:
      url: 'https://example.eastus-1.ingest.monitor.azure.com'
      dcrImmutableId: 'dcr-00000000000000000000000000000000'
      streamName: 'Custom-OpenShiftLogs'
      authentication:
        type: 'clientSecret'                # or workloadIdentity
        clientSecret:
          tenantId: '00000000-0000-0000-0000-000000000000'
          clientId: '00000000-0000-0000-0000-000000000000'
          secret:
            secretName: 'azure-logs'
            key: 'client-secret'
```

Several Elasticsearch endpoints, with load balancing and automatic failover:

```yaml
outputs:
  - name: 'elastic'
    type: 'elasticsearch'
    elasticsearch:
      version: 8
      index: 'openshift'
      endpoints:
        - 'https://elastic-0.example.com:9200'
        - 'https://elastic-1.example.com:9200'
```

Drop records older than a date, for example so that a new destination does not receive old logs:

```yaml
filters:
  - name: 'skip-old'
    type: 'drop'
    drop:
      - test:
          - olderThan: '2026-01-01'
pipelines:
  - name: 'application'
    inputRefs:
      - 'application'
    filterRefs:
      - 'skip-old'                          # add it to every pipeline that should drop old records
    outputRefs:
      - 'elastic'
```

- **Google Cloud Workload Identity Federation:** store the `external_account` file in a Secret in the
  forwarder's namespace. Name it in `googleCloudLogging.authentication.credentials` with `secretName` and `key`,
  and set `authentication.token.from: serviceAccount`.
- **Splunk source type:** set `splunk.sourceType` together with `splunk.payloadKey`.
- **Hardened clusters:** set `collector.networkPolicy.ruleSet: RestrictIngressEgress` to allow only the
  traffic that the collector needs.

## Compliance

Together with the operator install, this satisfies the Security Technical Implementation Guide rules
`cluster-logging-operator-exist`, `audit-log-forwarding-enabled` and `audit-log-forwarding-uses-tls`.
See [docs/compliance.md](../../../docs/compliance.md).
