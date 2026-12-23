# Certified Policies

Policies in this directory deploy partner software that Red Hat has certified for OpenShift: operators
from the **Red Hat Certified Operator Catalog** (`certified-operators`), and Helm charts from the
**Red Hat certified Helm chart repository** (`https://charts.openshift.io`).

This software is developed and maintained by Red Hat technology partners. It is tested and certified to work on OpenShift, but **support is provided by the partner**, not Red Hat.

## Adding a New Certified Operator

```bash
./scripts/generate-operator-policy.sh my-operator my-operator-sub \
  --channel stable \
  --namespace my-operator-system \
  --source certified-operators
```

The generator automatically places the policy in `policies/certified/` based on `--source`.

## Adding a Certified Helm Chart

Vendor the chart, so the policy renders without network access. [`vault`](vault/README.md#third-party-charts)
is the example to copy.

## Excluding Certified Policies

To exclude individual certified operator policies from a cluster, add to your values:

```yaml
excludePolicies:
  - my-certified-operator
```
