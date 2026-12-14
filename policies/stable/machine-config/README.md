# machine-config AutoShift Policy

## Overview

Delivers MachineConfigs and Node Tuning Operator `Tuned` profiles from values, for node settings that
no other policy owns. Typical uses:

- turning chronyd off on nodes where PTP's `phc2sys` disciplines the system clock
- kernel module options (`/etc/modprobe.d/...`), for example KVM tuning on real-time hosts
- sysctls or tuned plugins layered on top of a PerformanceProfile's tuned profile

Enable it with `machine-config: 'true'`. It installs no operator.

| Policy | What it does |
|---|---|
| `policy-machine-config` | One MachineConfig per `config.machine-config.machineConfigs` entry and one Tuned per `config.machine-config.tuned` entry |

## Configure

```yaml
config:
  machine-config:
    machineConfigs:
      99-master-chronyd-disable:        # MachineConfig name
        role: master                    # MachineConfigPool (machineconfiguration.openshift.io/role)
        spec:                           # MachineConfig spec, verbatim
          config:
            ignition:
              version: 3.2.0
            systemd:
              units:
                - name: chronyd.service
                  enabled: false
                  mask: true
    tuned:
      rt-host-extra:                    # Tuned name, in openshift-cluster-node-tuning-operator
        spec:                           # Tuned spec, verbatim (profile, recommend)
          profile:
            - name: rt-host-extra
              data: |
                [main]
                summary=Extra RT host sysctls
                include=openshift-node-performance-workload-partitioning
                [sysctl]
                kernel.timer_migration=0
          recommend:
            - machineConfigLabels:
                machineconfiguration.openshift.io/role: master
              priority: 19
              profile: rt-host-extra
```

- Both object kinds are `mustonlyhave`: each object matches its values exactly.
- **A MachineConfig change rolls the pool.** MCO drains and reboots its nodes one at a time. Name
  MachineConfigs with a `99-<pool>-` prefix so they sort after the generated ones.
- `pruneObjectBehavior` is `None`. Removing an entry, or disabling the policy, never deletes the
  object (that would also roll the pool). Delete it by hand when you mean to.
- An entry missing `role` or `spec` fails the policy with a message naming it. `default` and
  `rendered` are refused as Tuned names: the Node Tuning Operator owns them.
- To layer on a PerformanceProfile, `include=openshift-node-performance-<profile name>` and give
  the Tuned a `priority` below the profile's (lower number wins), as in the example.

## Verify

```bash
oc get machineconfig | grep 99-
oc get mcp
oc get tuned -n openshift-cluster-node-tuning-operator
oc get profiles.tuned.openshift.io -n openshift-cluster-node-tuning-operator
```
