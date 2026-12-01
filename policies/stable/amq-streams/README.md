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
        rack:
          enabled: true                 # default: true
          topologyKey: topology.kubernetes.io/zone
        spread: true                    # default: true
        nodePools:                      # default: one dual-role pool
          - name: controllers
            roles: [controller]
            replicas: 3
            storage:
              size: 20Gi
          - name: brokers
            roles: [broker]
            replicas: 3                 # default: 3
            storage:
              type: jbod
              volumes:
                - id: 0
                  type: persistent-claim
                  size: 1Ti
                  class: local-kafka
            nodeSelector:
              node-role.kubernetes.io/kafka: ''
            tolerations:
              - key: node-role.kubernetes.io/kafka
                operator: Exists
                effect: NoSchedule
            resources: {}
            template: {}                # merged over the generated placement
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
            replicas: 3                 # default: the cluster's replication factor
            config: {}
```

Every cluster gets:

- One internal TLS listener on port 9093, with SCRAM-SHA-512 authentication and `simple`
  authorization. Clients reach it at `<name>-kafka-bootstrap.<namespace>.svc:9093`.
- A replication factor of 3, or the broker count when there are fewer brokers, for the default and
  internal topics, and a minimum of 2 in-sync replicas, or 1 with a single broker.
- The Topic and User Operators, so the `KafkaTopic` and `KafkaUser` resources work.

`kafka` is merged over the generated `spec.kafka` key by key, and lists replace the generated value
whole. Use it for broker `config` or extra listeners.

### Node pools

Each entry in `nodePools` is one `KafkaNodePool`. Without `nodePools`, the cluster has one pool,
`dual-role`, whose 3 nodes are both controllers and brokers, which suits small clusters. For
production, give the controllers and brokers separate pools, so the KRaft quorum never competes with
broker disk and network load.

`roles` defaults to both roles and `replicas` to 3. `resources` and `jvmOptions` pass through to the
pool. The policy fails when no pool has the `broker` role.

### Placement

Unless `spread` is `false`, every pool gets:

- A required pod anti-affinity on `kubernetes.io/hostname`, so no two nodes of the same pool run on
  the same worker. A pool with more replicas than eligible workers leaves the extra pods Pending,
  which shows the shortfall rather than hiding it.
- A zone spread on `topology.kubernetes.io/zone` that prefers balance but does not block scheduling,
  so it also works on a single-zone cluster.

Rack awareness is on unless `rack.enabled` is `false`. Each broker learns its zone from the
`rack.topologyKey` label of its node, and Kafka places the replicas of each partition in different
zones, so losing a zone keeps every partition available.

For dedicated nodes, label and taint them, then give the pool a `nodeSelector`, which becomes a
required node affinity, and matching `tolerations`. A selector value of `''` matches any node with the
key. `template` is the `KafkaNodePool` template and is merged over everything the policy
generates, so it can override the affinity, add a priority class or set pod metadata.

A taint keeps other workloads off the Kafka nodes only if they do not tolerate it, and any tenant can
add a toleration. To reserve the nodes, also set a node selector on tenant projects, for example
the `openshift.io/node-selector` annotation, or use an admission policy.

### Storage

A pool's `storage` takes the Streams for Apache Kafka storage types. The default is `persistent-claim`, 100Gi, `deleteClaim: false`,
on the cluster's default StorageClass; set `class` for another. With `type: jbod`, list one volume per
disk under `volumes`.

Kafka is sensitive to disk latency and does its own replication, so brokers do best on local disks:

- The Local Storage Operator (`local-storage` policy) presents whole disks as local volumes, one per
  JBOD volume.
- LVM Storage (`lvm` policy) carves local disks into volumes.

A local volume ties its broker to that node. When the node fails, that broker stays down until the
node returns, and the replicas in other zones serve its partitions in the meantime. Avoid
Red Hat OpenShift Data Foundation for broker data: Ceph replicates every write three times on top of
Kafka's own replication.

Changing a running cluster from one pool layout to another is a migration that the Operator performs
through partition reassignment; plan it rather than editing `nodePools` in place. The policy creates
and updates pools but never deletes one: a pool removed from `nodePools` keeps running until you move
its partitions and delete its `KafkaNodePool`.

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

## Tenancy

The Operator runs once, in `amq-streams-operator`, and watches every namespace. OLM adds the Streams
resource types to the built-in `admin` and `edit` roles, so a team with `edit` on its project can
create its own `Kafka`, `KafkaNodePool`, `KafkaTopic` and `KafkaUser` there, and the Operator builds it.
That gives two ways to offer Kafka:

| Model | How a team gets Kafka | Isolation |
|---|---|---|
| A cluster per team | The team creates the resources in its own namespace | Its own brokers, disks and credentials |
| A shared cluster | The platform declares it in `config.amq-streams`; the team gets a `KafkaUser` with ACLs and a copy of its credentials | ACLs on one cluster |

The Topic and User Operators of a cluster watch only that cluster's namespace, so the `KafkaTopic` and
`KafkaUser` resources for a shared cluster live in its namespace, not in the team's. Limit what teams
can request with ResourceQuotas on storage and PersistentVolumeClaims in their projects.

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
