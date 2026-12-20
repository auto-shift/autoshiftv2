# ptp AutoShift Policy

## Overview

Installs the PTP Operator (`ptp-operator`, own-namespace install in `openshift-ptp`) and applies
the PTP configuration from `config.ptp`: the `PtpOperatorConfig` and any number of `PtpConfig`
profiles. linuxptp (`ptp4l`, `phc2sys`, `ts2phc`) then runs on the nodes those profiles select.

Enable it with `ptp: 'true'` on the clusterset or cluster.

| Policy | What it does |
|---|---|
| `policy-ptp-operator-install` | Namespace `openshift-ptp` and the operator (`OperatorPolicy`) |
| `policy-ptp-config` | `PtpOperatorConfig/default` and one `PtpConfig` per `config.ptp.ptpConfigs` entry. Waits on the operator install |

## Enable on clusters

```yaml
labels:
  ptp: 'true'
  ptp-subscription-name: ptp-operator
  ptp-channel: stable
  ptp-source: redhat-operators
  ptp-source-namespace: openshift-marketplace
  # ptp-version: 'ptp-operator.v4.22.0-...'   # optional: pin a CSV
```

## Configure

Everything lives under `config.ptp`, and every key is optional. With no config, only the operator
is installed.

```yaml
config:
  ptp:
    # PtpOperatorConfig/default spec. Applied musthave: the operator creates the object and fills in
    # defaults, so only the keys set here are enforced.
    operatorConfig:
      daemonNodeSelector:
        node-role.kubernetes.io/worker: ''
      # ptpEventConfig:
      #   enableEventPublisher: true
    # One PtpConfig per entry, named after the key, spec passed through verbatim (profile,
    # recommend). Applied mustonlyhave, so the PtpConfig matches the values exactly.
    ptpConfigs:
      ordinary-clock:
        profile:
          - name: ordinary-clock
            interface: ens2f0
            ptp4lOpts: '-2 -s'
            phc2sysOpts: '-a -r -n 24'
            ptpSchedulingPolicy: SCHED_FIFO
            ptpSchedulingPriority: 10
            ptp4lConf: |
              [global]
              domainNumber 24
              network_transport L2
              delay_mechanism E2E
              time_stamping hardware
        recommend:
          - profile: ordinary-clock
            priority: 4
            match:
              - nodeLabel: node-role.kubernetes.io/worker
```

- A `ptpConfigs` entry without `profile` and `recommend` lists, or with a `recommend` entry that has
  no `priority` or `profile`, fails the policy with a message naming the entry.
- Profiles follow the OpenShift PTP documentation: ordinary clock, boundary clock (one interface
  section per port, `masterOnly 0/1`), grandmaster (`ts2phc` with a GNSS receiver), and so on.
  Use `delay_mechanism P2P` where the network uses peer delay, as IEC/IEEE 61850-9-3 power profile
  networks usually do.
- A NIC used for PTP should not also be a bridge port, bond member or VM attachment. Frames meant
  for `ptp4l` can be delivered to the guest instead.

### chronyd and phc2sys

When a profile runs `phc2sys` to discipline the system clock (`-a -r`, or `-s <iface> -w`),
chronyd must not also run on those nodes, or the two fight over the clock. Disable chronyd with a
MachineConfig for the same nodes (OpenShift's "Disabling the chrony time service" procedure). This
policy does not do it for you, because the right node selection depends on your profiles.

## Verify

```bash
oc get ptpoperatorconfig,ptpconfig -n openshift-ptp
oc get pods -n openshift-ptp -o wide                # linuxptp-daemon on the selected nodes
oc get nodeptpdevice -n openshift-ptp -o yaml       # PTP-capable NICs per node
oc logs -n openshift-ptp ds/linuxptp-daemon -c linuxptp-daemon-container | grep -E 'offset|CLOCK'
```

## Resources

- [OpenShift: Precision Time Protocol hardware](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/html/networking/using-precision-time-protocol-hardware)

## Removing the operator
Set `autoshift.io/ptp` to `uninstall-operands` to delete the operator's top-level custom
resource instances and keep the operator, or to `uninstall` to delete them and then remove the
operator. Children that the operator's own kinds own are removed by their parent and waited for.
Instances that another operator owns or manages are left alone. `false` removes nothing. Deleting an
operand deletes what it runs, including its data.

| Policy | Runs on | Does |
|---|---|---|
| `policy-ptp-remove-operands` | `uninstall`, `uninstall-operands` | Deletes every top-level operand |
| `policy-ptp-operands-gone` | `uninstall`, `uninstall-operands` | Inform. NonCompliant until the top-level operands and their children are gone |
| `policy-ptp-remove-operator` | `uninstall` | Removes the operator once `operands-gone` is Compliant |

Set the label to `false` once the teardown finishes. The custom resource definitions stay. See
[removing an operator](../../../docs/policy-behavior.md#removing-an-operator).

`tools/testdata/ptp-uninstall.yaml` gives the validation suite an operand to
discover. Replace its placeholder kind with one this operator's cluster service version owns.
