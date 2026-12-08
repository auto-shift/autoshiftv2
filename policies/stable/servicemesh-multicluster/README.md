# servicemesh-multicluster

Joins clusters into one ambient, multi-primary, multi-network Red Hat OpenShift Service Mesh. Every
member keeps its own istiod and issues its own workload certificates from an intermediate that
chains to one root per mesh, and every istiod watches its peers' API servers with a short-lived
client certificate. No credential is a service account token, and every key renews itself.

The design, its threat model and what is verified live are in
[the multi-cluster mesh design](../../../docs/multicluster-mesh.md).

| Policy | Where | What it does |
|---|---|---|
| `policy-servicemesh-mc-pki` | The self-managed hub, when it is a member of the mesh | Issues the workload root, the API client CA, and one intermediate, one reader certificate and one public roster entry per member, in the `mesh-pki` namespace. Grants each member read access to its own Secrets there. |
| `policy-servicemesh-mc-member` | Every member, the hub included | Merges the multi-cluster settings into the `Istio` and `ZTunnel` resources, creates the east-west gateway, brings the cluster's certificates from the hub, and connects to every peer. |
| `policy-servicemesh-mc-member-ready` | Every member | Inform only. Reports whether the certificates have arrived and the gateway has an address. |

## Enabling

The label value names the mesh. Clusters with the same value form one mesh; an empty value joins
nothing.

```yaml
hubClusterSets:
  hub:
    labels:
      servicemesh-multicluster: 'fleet-a'
      servicemesh3-ambient: 'true'
      apiserver-client-ca: 'true'
    config:
      servicemesh-multicluster:
        trustDomain: 'fleet-a.mesh'
managedClusterSets:
  prod:
    labels:
      servicemesh-multicluster: 'fleet-a'
      servicemesh3-ambient: 'true'
      apiserver-client-ca: 'true'
    config:
      servicemesh-multicluster:
        trustDomain: 'fleet-a.mesh'
        eastWest:
          sourceRanges:
            - '10.0.0.0/8'
```

Set labels in values files only. The `cluster-labels` policy stamps them onto each cluster.

Every member needs:

- `servicemesh3-ambient`, which creates the `Istio` and `ZTunnel` resources this policy merges into.
  The policy fails rather than create them.
- The `hub-bootstrap` store that the External Secrets Operator policy creates. The mesh store
  reuses its client certificate and hub address.
- `apiserver-client-ca`, so the API server trusts the API client CA that peers authenticate with.

The hub that issues the certificates is the self-managed hub (`self-managed: 'true'`). It must
carry the same label value as its members, because it issues only for its own mesh, and it is
also a member. A managed hub that joins the mesh is an ordinary member and issues nothing.

| Setting under `config.servicemesh-multicluster` | Default | Meaning |
|---|---|---|
| `trustDomain` | none, required | One value for the whole mesh. The hub fails and names the cluster when members disagree. |
| `clusterName` | The `ManagedCluster` name | Name of the cluster inside the mesh. |
| `network` | `clusterName` | Network of the cluster. Clusters on one network reach each other's pods directly. |
| `pki.mode` | `hubIssued` | How certificates are issued. Only `hubIssued` is implemented. |
| `eastWest.sourceRanges` | none | CIDRs allowed to reach the east-west gateway. |

## How it works

On the hub, `mesh-pki` holds everything. Each member's Role there is scoped by `resourceNames` to
its own intermediate, its own reader certificate, the roster and each member's public entry, so no
member can read another member's keys. The External Secrets Operator `additionalReadStores` option
is not used for this, because it grants every member read access to the whole namespace.

On each member, the `hub-bootstrap-mesh` store reads `mesh-pki` with the member's hub-bootstrap
client certificate, and three kinds of ExternalSecret use it:

- `cacerts`: the intermediate istiod signs workload certificates with. istiod runs with
  `AUTO_RELOAD_PLUGIN_CERTS`, so a renewed intermediate takes effect without a restart.
- `mesh-roster`: the list of members and the API client CA.
- `istio-remote-secret-<peer>`: a kubeconfig built from the member's own reader certificate and the
  peer's address and CA, rebuilt whenever the certificate renews.

Peers authenticate to this cluster as `istio-reader.<peer>.autoshift.io`, bound to
`autoshift-mesh-reader`. That role leaves out cluster-wide ConfigMaps and every create permission
the stock Istio reader role grants. It still grants Secrets: in Red Hat OpenShift Service Mesh
3.5.1, istiod does not finish syncing a remote cluster it cannot read Secrets on, and in ambient mode
it then publishes none of that cluster's workloads. Remove Secrets once a Service Mesh release
carries the upstream fix.

| Certificate | Lifetime | Renews |
|---|---|---|
| Workload root, API client CA | 10 years | 30 days before expiry |
| Cluster intermediate | 7 days | 3 days before expiry |
| Reader certificate | 3 days | 1 day before expiry |

## Behavior to know

- **A member joins when it is ready.** The hub admits a member once its `ManagedCluster` reports an
  API URL and the External Secrets Operator has minted its hub-bootstrap client certificate. Until
  then the member's own policy fails with a message saying so.
- **Peers are never removed.** A shorter roster leaves existing bindings and remote secrets in place,
  so a partial read cannot cut a cluster off. Remove a departed peer's objects by hand.
- **Rotating a root is disruptive.** A new workload root breaks calls between clusters until every
  member has an intermediate from it. The root lasts ten years for that reason.
- **After a node restart, ambient pods can run outside the mesh** on Service Mesh 3.5.1. See the
  design document.

## Test locally

```bash
scripts/pg-render.sh policies/stable/servicemesh-multicluster
make test
```

`tools/testdata/servicemesh-multicluster.yaml` holds the objects the policies look up.
