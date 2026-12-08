# apiserver-client-ca

Makes one policy the owner of `APIServer.spec.clientCA`, the CA bundle the Kubernetes API server
trusts for client certificates. Several features need the API server to trust a CA of their own:
the `hub-bootstrap` store of the External Secrets Operator authenticates to a parent hub with a
client certificate, and a multi-cluster service mesh reads each peer cluster's API with one. `spec.clientCA`
names a single ConfigMap, so without one owner each feature overwrites the others.

| Policy | What it does |
|---|---|
| `policy-apiserver-client-ca` | Merges every source ConfigMap into `openshift-config/autoshift-client-ca` and points `APIServer.spec.clientCA` at it |

## How sources are merged

A source is any ConfigMap in `openshift-config` labeled `autoshift.io/client-ca-source: 'true'`
with its certificates under `ca-bundle.crt`. The policy reads the sources on the managed cluster in
name order and concatenates them, so the merged bundle does not change between evaluations unless a
source does. Adding a CA is adding a labeled ConfigMap; nothing here changes.

The policy fails, and names the ConfigMap, when a source holds no PEM certificate. It also fails
when the cluster has no source at all, rather than point the API server at an empty bundle.

The External Secrets Operator policy labels its `hub-bootstrap-client-ca` as a source. On a cluster
with `autoshift.io/apiserver-client-ca: 'true'` it no longer sets `spec.clientCA` itself; without the
label it keeps doing so, as before.

## Enabling

```yaml
hubClusterSets:
  hub:
    labels:
      apiserver-client-ca: 'true'
```

Set labels in values files only. The `cluster-labels` policy stamps them onto each cluster.

Enabling replaces whatever `spec.clientCA` named before. A bundle set by hand is dropped unless its
ConfigMap carries the source label.

Turning the label off stops management and removes nothing: `spec.clientCA` keeps pointing at
`autoshift-client-ca`. To return the field to the External Secrets Operator policy, turn the label
off; that policy sets `spec.clientCA` back to its own bundle on its next evaluation.

## Security and operations

**A source CA can make anyone cluster-admin.** The API server accepts every certificate a trusted
CA signs, under whatever user and groups the certificate names. A certificate with the organization
`system:masters` is cluster-admin. The private key of every CA in the merged bundle can therefore
take over the cluster, so:

- Label a ConfigMap as a source only for a CA whose key gets the same protection as a
  cluster-admin credential.
- Prefer an issuer that can restrict what it signs. Vault PKI roles can pin the allowed names and
  the organization, and keep the CA key inside Vault. A cert-manager CA issuer signs whatever a
  `Certificate` asks for, so read access to its key Secret must be as tight as cluster-admin.
- Keep one CA per purpose. A CA that also signs workload or serving certificates lets those
  certificates authenticate to the API server.
- Watch the API server audit logs for requests in the `system:masters` group from any user other
  than the expected administrators. Authentication cannot be restricted per CA, so detection is
  the remaining control.

This is general Kubernetes behavior, not specific to this policy. The kubeconfig that the installation program
writes is a `system:masters` client certificate valid for ten years, and OpenShift can invalidate it
only by removing its signing CA, as described in
[Red Hat Knowledgebase 7144361](https://access.redhat.com/kb/7144361). Every source added here
carries the same weight.

**Revocation is by expiry only.** The kube-apiserver does not check revocation lists or OCSP for
client certificates. Keep client certificate lifetimes short, so removing a client's RBAC and
letting its certificate expire is enough.

**Rotating a CA needs an overlap.** Clients present certificates signed by the CA that issued them.
Add the new CA as a source before clients switch to it, and remove the old one only after every
client certificate it signed has been reissued or has expired.

**How often the bundle changes.** Adding a cluster that a source CA serves does not change the
bundle: the cluster gets a new certificate from an existing CA. The bundle changes only when a CA
is added, removed or rotated. On a 4.22 cluster neither a content change nor wiring
`spec.clientCA` produced a new kube-apiserver revision; the operator synced the bundle in place.

**Change it rarely.** If a control-plane node stops while the bundle is being written to it, the
on-node copy can be left empty and the kube-apiserver on that node fails with
`missing content for CA bundle "client-ca-bundle"`, which needs recovery on the node. See
[Red Hat Knowledgebase 7077948](https://access.redhat.com/kb/7077948). This policy refuses
to wire an empty bundle, which guards the ConfigMap but not that on-node copy.

## Placement

Every cluster, hub or managed, with the label `autoshift.io/apiserver-client-ca: 'true'`.

## Test locally

```bash
scripts/pg-render.sh policies/stable/apiserver-client-ca
make test
```

`tools/testdata/apiserver-client-ca-sources.yaml` holds two fake sources for the validation suite.
