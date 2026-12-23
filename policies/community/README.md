# Community Operator Policies

Policies in this directory deploy community content: operators from the **Community Operator Catalog** (`community-operators`), and other components that Red Hat does not support.

This content is maintained by the open source community. It is **not certified or supported by Red Hat or any vendor**. Use at your own risk in production environments.

## Adding a Community Operator

```bash
./scripts/generate-operator-policy.sh my-operator my-operator-sub \
  --channel stable \
  --namespace my-operator-system \
  --source community-operators \
  --add-to-autoshift
```

The generator automatically places the policy in `policies/community/` based on `--source`.

## Excluding Community Policies

To skip one cluster, set the label of the policy to `'false'` under that cluster in `clusters:`, because an unset label inherits the value of the clusterset. To exclude the policy everywhere:

```yaml
excludePolicies:
  - my-community-operator
```

## Disconnected Environments

Community operators are served from `registry.redhat.io/redhat/community-operator-index`. This catalog must be mirrored separately if community operators are needed in disconnected environments.
