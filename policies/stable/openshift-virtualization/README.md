# openshift-virtualization AutoShift Policy

Installs the Red Hat OpenShift Virtualization Operator and creates the `HyperConverged` resource. Enable it with
`virt: 'true'`.

## Who can create an SSP

`policy-virt-admission` applies part of Red Hat's mitigation for
[RHSB-2026-022](https://access.redhat.com/security/vulnerabilities/RHSB-2026-022),
described in [KCS 7151056](https://access.redhat.com/kb/7151056). An `SSP` in a tenant namespace can give that
namespace cluster-wide rights. The policy lets only the HyperConverged Cluster Operator create an `SSP`, and only
in `openshift-cnv`. Cluster administrators are refused too.

The Operator ships its own admission policy, `hyperconverged-namespace-policy`, for `HyperConverged`.
