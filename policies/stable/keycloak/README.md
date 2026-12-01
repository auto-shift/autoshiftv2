# Red Hat build of Keycloak

This policy installs the Red Hat build of Keycloak Operator, a PostgreSQL database, one Keycloak
instance and the realms in `config.keycloak.realms`, all in the Keycloak namespace:
`config.keycloak.namespace`, `keycloak-system` by default. Set the namespace before the first install.
Changing it later installs a second Keycloak in the new namespace rather than moving the first.

| Policy | What it does |
|---|---|
| `policy-keycloak-operator-install` | Installs the Operator in the Keycloak namespace, through the shared `components/operator-install` chart |
| `policy-keycloak-database` | Creates the database for the mode in `config.keycloak.db.mode` |
| `policy-keycloak-instance` | Creates the `keycloak-tls` `Certificate` and the `Keycloak` resource |
| `policy-keycloak-instance-test` | Inform only. Reports the `Keycloak` as `Ready` |
| `policy-keycloak-client-secrets` | Generates a secret for every confidential client in a realm |
| `policy-keycloak-realm-import` | Creates one `KeycloakRealmImport` per realm |
| `policy-keycloak-client-copies` | Copies client Secrets into the namespaces in each client's `copyTo` |

## Labels

| Label | Description | Default |
|---|---|---|
| `keycloak` | Install Keycloak | `'false'` |
| `keycloak-subscription-name` | Subscription name | `rhbk-operator` |
| `keycloak-channel` | Operator channel | `stable-v26` |
| `keycloak-version` | Pin a CSV | latest in the channel |
| `keycloak-source` | Catalog source | `redhat-operators` |
| `keycloak-source-namespace` | Catalog namespace | `openshift-marketplace` |

Set the labels in the values files, never directly on a cluster.

## Instance

Keycloak serves `config.keycloak.hostname`, `keycloak.<apps domain>` by default, through the
Operator's passthrough route, with a certificate that cert-manager issues from the ClusterIssuer in
`config.keycloak.tlsIssuer`. The default is AutoShift's own CA, `autoshift-ca`, so it works on any
cluster, and OIDC clients must trust that CA. Set a public issuer for public trust. A second Keycloak
on the same cluster needs its own hostname. `config.keycloak.instances` sets the number of Keycloak
pods.

## Database

`config.keycloak.db.mode` selects where the database runs:

| Mode | Database | Needs |
|---|---|---|
| `cnpg` (default) | A CloudNativePG `Cluster` with a PgBouncer `Pooler` | The `cloudnative-pg` label |
| `simple` | One PostgreSQL Deployment with a generated password | Nothing |
| `external` | An existing server at `db.external.host` | A Secret named in `db.external.secret` with `username` and `password` |

The database policy does not depend on the CloudNativePG Operator policy, so `simple` and `external`
work without it.

## Realms

Each entry in `config.keycloak.realms` becomes one `KeycloakRealmImport`:

```yaml
config:
  keycloak:
    realms:
      - name: apps
        fromConfigMap:                  # optional: a full realm export (JSON)
          name: apps-realm
          namespace: keycloak-system    # default: the Keycloak namespace
          key: realm.json               # default: realm.json
        realm:                          # optional: merged over the export
          enabled: true
        clients:                        # confidential clients
          - clientId: web-app
            spec:                       # merged over the client
              serviceAccountsEnabled: true
            copyTo:
              - web-app
```

The policy builds the realm in this order, later sources winning:

1. The realm export in `fromConfigMap`, for realms too large for values, such as one another policy
   ships.
2. `realm`, merged key by key. Lists replace the earlier value whole.
3. Each listed client's `spec`, merged over the realm's client with that `clientId`. A listed client
   the realm does not have is added as a confidential client.

The import is one-shot. Keycloak creates the realm and keeps it, and later changes to the import do
not update an existing realm. Change an existing realm in Keycloak itself.

### Client secrets

For each client in `clients`, `policy-keycloak-client-secrets` generates a random secret on the cluster
and stores it in the Secret `<realm>-<clientId>-client` in the Keycloak namespace, with the keys `client-id`
and `client-secret`. It writes the value once and reads it back on every evaluation, so the secret
never changes. Nothing is supplied by an administrator, and nothing is stored in git.

The realm carries only a placeholder, `${KC_CLIENT_<CLIENTID>}`, that the import fills from that
Secret, so no secret value is stored in the `KeycloakRealmImport`. Because the import runs once, the
policy does not write it until every listed client's Secret exists, and reports the missing Secrets
until then.

For an application in another namespace, list that namespace in `copyTo`. The copy keeps the Secret's
name and keys. The policy does not create the target namespace: it belongs to the application, and the
policy reports NonCompliant until the namespace exists.

## Version control

Pin the Operator with `keycloak-version`, or with `config.keycloak.versions` and `startingCSV` for an
allow-list, which overrides the label. List the CSVs a channel offers:

```console
oc get packagemanifest rhbk-operator -n openshift-marketplace -o jsonpath='{.status.channels[*].currentCSV}'
```

## Validation

```console
make test
```

The example values declare a realm with every source and a client with `copyTo`, so every branch
renders. `tools/testdata/keycloak-realms.yaml` stubs the realm ConfigMap and the client Secret.
