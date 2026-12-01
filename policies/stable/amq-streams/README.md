# Streams for Apache Kafka

This policy installs the Streams for Apache Kafka Operator and, optionally, creates Kafka clusters,
users and topics from `config.amq-streams`.

| Policy | What it does |
|---|---|
| `policy-amq-streams-operator-install` | Installs the Operator in `amq-streams-operator`, watching all namespaces |
| `policy-amq-streams-kafka` | Creates each cluster's namespace, an optional listener `Certificate`, a dual-role `KafkaNodePool` and the `Kafka` resource |
| `policy-amq-streams-kafka-test` | Inform only. Reports each `Kafka` as `Ready` |
| `policy-amq-streams-access` | Creates the `KafkaUser` and `KafkaTopic` resources after the clusters are ready |
| `policy-amq-streams-user-secrets` | Copies each user's credentials into the namespaces in its `copyTo` |

## Labels

| Label | Description | Default |
|---|---|---|
| `amq-streams` | Install the Operator | `'false'` |
| `amq-streams-subscription-name` | Subscription name | `amq-streams` |
| `amq-streams-channel` | Operator channel | `stable` |
| `amq-streams-version` | Pin a CSV, for example `amqstreams.v3.2.2-10` | latest in the channel |
| `amq-streams-source` | Catalog source | `redhat-operators` |
| `amq-streams-source-namespace` | Catalog namespace | `openshift-marketplace` |
| `amq-streams-kafka` | Create the clusters in `config.amq-streams.clusters` | `'false'` |

Set the labels in the values files, never directly on a cluster.

## Placement

`policy-amq-streams-operator-install` goes to every cluster with `amq-streams: 'true'`
(`placement.yaml`). The cluster, access and user Secret policies go to clusters that also have
`amq-streams-kafka: 'true'` (`placement-kafka.yaml`), so the Operator can be installed without a
Kafka cluster. With `amq-streams-kafka` on and no cluster configured, the policies fail rather than
report Compliant.

## Configuration

Each entry in `config.amq-streams.clusters` is one KRaft cluster:

```yaml
config:
  amq-streams:
    clusters:
      - name: events
        namespace: kafka                # default: the cluster name
        replicas: 3                     # default: 3
        storage:
          size: 100Gi                   # default: 100Gi
          class: gp3-csi                # default: the cluster's default StorageClass
        listenerCertificate:
          issuerRef:
            name: autoshift-ca
            kind: ClusterIssuer         # default: ClusterIssuer
        kafka: {}                       # merged over the generated spec.kafka
        users:
          - name: app
            spec: {}                    # merged over authentication scram-sha-512
            copyTo:
              - app
        topics:
          - name: app.events
            partitions: 3               # default: 1
            replicas: 3                 # default: the cluster's replicas
            config: {}
```

Every cluster gets:

- One internal TLS listener on port 9093, with SCRAM-SHA-512 authentication and `simple`
  authorization. Clients reach it at `<name>-kafka-bootstrap.<namespace>.svc:9093`.
- Replication settings derived from `replicas`: the default and internal topic replication factors
  equal `replicas`, and the minimum in-sync replicas is the smaller of `replicas` and 2.
- The Topic and User Operators, so the `KafkaTopic` and `KafkaUser` resources work.

`kafka` is merged over the generated `spec.kafka` key by key, and lists replace the generated value
whole. Use it for broker `config`, `resources` or extra listeners.

### Listener certificate

With `listenerCertificate.issuerRef` set, cert-manager issues the listener certificate as
`<name>-listener-tls`, valid for the bootstrap and broker service names, so clients trust the issuer's
CA. Without it, the listener uses the cluster CA that the Operator generates in `<name>-cluster-ca-cert`. This needs the
`cert-manager` policy and the named issuer.

### Users

A user authenticates with SCRAM-SHA-512 unless its `spec` says otherwise. Access control lists go in
`spec.authorization`. The User Operator writes the user's credentials to a Secret named after the user
in the cluster's namespace.

For a client in another namespace, list that namespace in `copyTo`. The copy keeps the user's name and
holds `password`, `sasl.jaas.config` and `ca.crt`, the CA that signs the listener. The policy does not
create the target namespace: it belongs to the application, and the policy reports NonCompliant until
the namespace exists. It is a separate
policy because it fails until the User Operator has written the Secret, and in the same policy as the
`KafkaUser` that failure would stop the user from being created.

## Version control

Pin the Operator with `amq-streams-version`, or with `config.amq-streams.versions` and `startingCSV`
for an allow-list. List the CSVs a channel offers:

```console
oc get packagemanifest amq-streams -n openshift-marketplace -o jsonpath='{.status.channels[*].currentCSV}'
```

## Validation

```console
make test
```

The example values declare a cluster with a listener certificate, a user with `copyTo` and a topic, so
every branch renders. `tools/testdata/amq-streams-secrets.yaml` stubs the Secrets the user Secret copy
reads.
