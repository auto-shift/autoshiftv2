# Declarative ClusterSet assignment

Assign a cluster to a `ManagedClusterSet` (and therefore to the AutoShift deployment or release that
owns it) declaratively from the cluster's values, instead of `oc label`. This is the GitOps mechanism
for the versioned blue/green **rollover**: move a cluster from one release to the next with a commit.

## The fields (per-cluster `config`)

In `autoshift/values/clusters/<name>.yaml`:

```yaml
clusters:
  spoke1:
    config:
      clusterSet: 'managed'          # base clusterset name (omit to manage the clusterset manually)
      versionTag: '0.0.2'            # OPTIONAL release that should own this cluster
```

`versionTag` is the same kind of value the deployment derives its own suffix from: an OCI version in
OCI mode, a branch or tag in git mode (`feature/x` → `-feature-x`). It is sanitized identically:
dots and slashes become dashes, lowercased.

The `cluster-set-assignment` policy composes the target clusterset and stamps
`cluster.open-cluster-management.io/clusterset` on the `ManagedCluster`:

- **`versionTag` set** → target = `<clusterSet>-<sanitized versionTag>` (e.g. `managed-0-0-2`). The
  suffix comes from this value, **not** from the deployment's own release.
- **`versionTag` omitted** → target = `<clusterSet><this deployment's ${CLUSTER_SET_SUFFIX}>`.
- **`clusterSet` omitted** → the policy does nothing; manage the clusterset however you prefer.

`cluster-install` composes the clusterset for a cluster it provisions with the **same rule**, so a cluster
being installed and then assigned never lands in two different clustersets.

## Ownership: hands off, never steals

The policy only stamps a cluster it is **allowed to own**: the `ManagedCluster` is unowned (no
`autoshift.io/owning-namespace`) **or** already owned by this deployment. So one release can hand a
cluster off, but a release can never yank a cluster another release owns. (`cluster-labels` then
re-stamps `owning-namespace` to whichever deployment owns the new clusterset.)

## The rollover (versioned blue/green)

With v1 (`0.0.1`, owns `managed-0-0-1`) and v2 (`0.0.2`, owns `managed-0-0-2`) both deployed and both
defining the cluster:

1. Bump `versionTag: 0.0.1 → 0.0.2` for the cluster, commit.
2. v1 (still the owner at reconcile) composes `managed-0-0-2` **from the git value** and stamps it →
   ownership flips to v2 → v2's `cluster-labels`/policies take over → v1 backs off.
3. **Roll out in waves** by bumping `versionTag` on the canary cluster first, verifying, then the
   rest, each wave a commit. **`git revert` = rollback.**

> **Important: one shared value.** `versionTag` must be a value **both** release Applications
> read the *same* (a shared `valueFiles` entry). If v1 still says `0.0.1` while v2 says
> `0.0.2`, v1 keeps the cluster and the rollover never happens. If each names the version of the other,
> the cluster flaps. Put the per-cluster
> `clusterSet`/`versionTag` in a values file both releases include.

## See also
- [gradual-rollout.md](gradual-rollout.md): versionedClusterSets blue/green
- [hub-of-hubs.md](hub-of-hubs.md): ownership across layers
