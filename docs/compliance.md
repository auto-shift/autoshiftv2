# Compliance and STIG

What to set to scan a cluster, apply the remediations you choose, and see what is left for a person.
The examples use the DISA STIG because it needs the most manual work, but any profile the Compliance
Operator ships works the same way, and several can run side by side.

## What each setting controls

| Setting | Where | Effect |
|---|---|---|
| `compliance` | label | installs the Compliance Operator and creates the scan objects |
| `compliance-storage-class` | label | storage class for raw scan results, when the cluster default cannot bind on a control plane node |
| `compliance-auto-remediate` | label | set to `false` to keep a cluster scanned but never changed; overrides `autoApply` |
| `config.compliance.scans` | config | which profiles to scan, and which remediations to apply |
| `manual-remediations` | label | set gate for the policies covering findings the operator ships no fix for |
| `manual-remediations-<name>` | label | opts into one member; both labels are required to place it |
| `config.manualRemediations` | config | settings per finding; some members apply defaults when their key is unset |
| `logging` | label | installs the logging operator, needed for audit log forwarding |
| `config.logging.forwarders` | config | `ClusterLogForwarder` objects, including the audit one |

## Scanning

```yaml
hubClusterSets:
  hub:
    labels:
      compliance: 'true'
      compliance-storage-class: 'gp3-csi'
    config:
      compliance:
        scans:
          - name: stig-v2r3
            profiles:
              - ocp4-stig-v2r3
              - ocp4-stig-node-v2r3
              - rhcos4-stig-v2r3
            scanSetting: default
            autoApply: false
            exclude: []
```

| Key | Meaning |
|---|---|
| `name` | names the `ScanSettingBinding` and the `ComplianceSuite`, and labels every remediation the scan produces. Put the profile version in it |
| `profiles` | pin the version. `ocp4-stig` follows whatever DISA publishes next; `ocp4-stig-v2r3` changes only when you edit this file |
| `scanSetting` | the `ScanSetting` to use. `default` is created for you and stores raw results on a 1Gi volume per scan, keeping three runs |
| `autoApply` | `false` scans and reports. `true` applies every remediation the scan produced |
| `exclude` | remediation names to hold at `apply: false`, even when `autoApply` is true |

Add a scan for a new release rather than editing the version in place, so adopting it is a change
you review.

### Running more than one benchmark

Each entry is independent, including `autoApply`, so a second benchmark can report while the first
remediates:

```yaml
        scans:
          - name: stig-v2r3
            profiles:
              - ocp4-stig-v2r3
              - ocp4-stig-node-v2r3
              - rhcos4-stig-v2r3
            autoApply: true
          - name: nist-moderate-rev4
            profiles:
              - ocp4-moderate-rev-4
              - ocp4-moderate-node-rev-4
              - rhcos4-moderate-rev-4
            autoApply: false
```

Each becomes its own `ScanSettingBinding` and `ComplianceSuite`, and remediations carry the suite
name, so `autoApply` and `exclude` only ever affect their own scan. List what the operator offers:

```console
oc get profile.compliance -n openshift-compliance
```

Alongside the STIG, that includes the NIST 800-53 moderate and high baselines
(`ocp4-moderate-rev-4`, `ocp4-high-rev-4`), CIS, PCI-DSS, BSI, Essential Eight and NERC-CIP. The
`-rev-4` and `-1-9` style suffixes are the pinned revisions; the names without a suffix follow
whatever ships next.

## Applying remediations

Every shipped profile scans with `autoApply: false`, so a cluster reports its posture without being
changed. Hardening is a separate, deliberate step.

Layer `hub-hardened.yaml` on top of `hub.yaml` to apply it, by adding it to the AutoShift
Application's `valueFiles`. It goes last, so its values win:

```yaml
spec:
  source:
    path: autoshift
    helm:
      valueFiles:
        - values/global.yaml
        - values/clustersets/hub.yaml
        - values/clustersets/hub-hardened.yaml
```

Argo CD syncs the change; hardening starts when it does.

That profile turns on `autoApply` for both benchmarks, enables the manual remediation members except
`image-registries`, `oauth-customization`, `sshd-access`, `cluster-proxy` and `reject-unsigned-images`, adds
file integrity monitoring, and pre-populates `manualReview` with the findings that cannot be fixed on
a running cluster. Lists replace rather than merge, so its `scans` block is the whole list.

Setting `autoApply: true` applies every remediation the scan produced except those in `exclude`.

Several remediations are `MachineConfig` objects, so **enabling this reboots every node**. Expect
more than one round: applying remediations rolls the nodes, the next scan finds more, and those roll
the nodes again. Some checks stay `FAIL` in between until the reboot that fixes them has happened.
Watch both, and treat the run as finished only when the pools are `Updated` and the suite is `DONE`:

```console
oc get mcp
oc get compliancesuite -n openshift-compliance
```

A remediation is not scored until the next scan:

```console
for s in $(oc get compliancescan -n openshift-compliance -o name); do
  oc annotate -n openshift-compliance "$s" compliance.openshift.io/rescan= --overwrite
done
```

Naming a remediation in `exclude` sets `apply: false` rather than leaving it unset, so adding a name
later reverts that remediation.

The example configuration excludes four `project-config-and-template` remediations. They rewrite the
default project template so every new project gets a deny-by-default `NetworkPolicy` and a
`ResourceQuota`, and they write only that restrictive half. The result breaks admission webhooks and
any pod that declares no resources. Use `manualRemediations.projectTemplate` instead. Write the
reason beside any exclusion you add.

## Findings with no automatic remediation

Two labels place each policy: the set gate, and one per member. A policy nobody asked for is not
deployed at all, rather than deployed and inert. Configuration carries content only, never an
on and off switch.

```yaml
      labels:
        manual-remediations: 'true'
        manual-remediations-motd: 'true'
        manual-remediations-classification-banner: 'true'
      config:
        manualRemediations:
          motd: |
            You are accessing a U.S. Government (USG) Information System (IS) ...
```

The member label is `manual-remediations-<policy name without the policy- prefix>`, so
`policy-motd` is enabled by `manual-remediations-motd`.

| Config key | Satisfies |
|---|---|
| `imageRegistries` | `ocp-allowed-registries`, `ocp-allowed-registries-for-import` |
| `classificationBanner` | `classification-banner` |
| `motd` | `openshift-motd-exists` |
| `oauth` | `oauth-login-template-set`, `oauth-provider-selection-set`, `oauth-logout-url-set`, `oauth-or-oauthclient-token-maxage` |
| `routeRateLimits` | `routes-rate-limit` |
| `projectTemplate` | `project-config-and-template-resource-quota`, and `-network-policy` when `networkPolicies` is on |
| `kubeletEviction` | `kubelet-eviction-thresholds-set-hard-imagefs-available`, `-nodefs-available` |
| `auditdConfig` | `auditd-data-disk-error-action`, `-disk-full-action`, `-retention-flush`, `-retention-space-left-action` |
| `auditRuleOrder` | `audit-rules-unsuccessful-file-modification-open-rule-order`, `-openat-rule-order`, `-open-by-handle-at-rule-order` |
| `sshdAccess` | `sshd-limit-user-access` |
| `clusterProxy` | `cluster-wide-proxy-set`, only where egress goes through a proxy |
| `rejectUnsignedImages` | `reject-unsigned-images-by-default` |

`policy-remove-samples-operator` and `policy-quota-guard` take no configuration. The member label is
the whole interface: the first stops the Samples Operator pulling from a registry `imageRegistries`
blocks, and the second reports quotas that reject pods.

Every key and its default is in `autoshift/values/clustersets/_example.yaml` under
`manualRemediations`.

### imageRegistries

```yaml
          imageRegistries:
            allowed:
              - quay.io
              - registry.redhat.io
              - image-registry.openshift-image-registry.svc:5000
            allowedForImport:
              - domainName: quay.io
                insecure: false
```

`allowed` is enforced on every node, and anything not listed cannot be pulled. List every registry
your enabled policies use, not only the ones above. Running pods keep running, so a missing entry
fails at the next pull rather than at sync. Enumerate what the cluster uses:

```console
oc get pods -A -o jsonpath='{..image}' | tr ' ' '\n' | cut -d/ -f1 | sort -u
```

### `classificationBanner` and `motd`

```yaml
          classificationBanner:
            text: 'UNCLASSIFIED'
            location: 'BannerTopBottom'
            color: '#ffffff'
            backgroundColor: '#008000'
          motd: |
            You are accessing a U.S. Government (USG) Information System (IS) ...
```

The `color` and `backgroundColor` values in the example are the ones in `_example.yaml`. Left
unset, the policy uses `#ffffff` text on a `#0000ff` background. Each
classification level carries a standard color, so pick the row for your site
rather than choosing one by hand. The level colors come from the Standard
Form labels (SF 706 through SF 712), with the Controlled Unclassified
Information (CUI) color from SF 902. The
Information Security Oversight Office marking handbook fixes the banner
text and placement but does not assign a color, so the hex values that follow
are a digital rendering of those standard colors, not a government-specified
value.

| Classification | `backgroundColor` | `color` |
|---|---|---|
| Unclassified | `#007a33` | `#ffffff` |
| CUI | `#502b85` | `#ffffff` |
| Confidential | `#0033a0` | `#ffffff` |
| Secret | `#c8102e` | `#ffffff` |
| Top Secret | `#ff8c00` | `#000000` |
| Top Secret//SCI | `#fce83a` | `#000000` |

### oauth

The templates are HTML held in Secrets that you create first. The key names are fixed, and
OpenShift Container Platform looks for `login.html`, `providers.html` and `errors.html`. A Secret
whose key does not match falls back to the default page without reporting an error, so the file
names below matter:

```console
oc adm create-login-template > login.html
oc adm create-provider-selection-template > providers.html
oc adm create-error-template > errors.html

oc -n openshift-config create secret generic login-template --from-file=login.html
oc -n openshift-config create secret generic providerselect-template --from-file=providers.html
oc -n openshift-config create secret generic error-template --from-file=errors.html
```

Edit the generated HTML to carry your consent banner before applying it, and check you can still
sign in after each change.

```yaml
          oauth:
            loginTemplateSecret: 'login-template'
            providerSelectionTemplateSecret: 'providerselect-template'
            errorTemplateSecret: 'error-template'
            logoutRedirect: 'https://example.com/logged-out'
            tokenMaxAgeSeconds: 86400
```

`logoutRedirect` is written to the `Console` resource rather than `OAuth`, despite the wording of
the rule. `tokenMaxAgeSeconds` caps the lifetime of an access token and satisfies the NIST
`oauth-or-oauthclient-token-maxage` rule. Leave it unset to keep the cluster default.

### routeRateLimits

The rule scores every route outside `kube-*` and `openshift-*`, so `allNamespaces` is what passes
it. The rule checks only that `rate-limit-connections` is `true`, so the limits themselves are a
choice. `annotations` defaults to 100 concurrent connections, 100 new connections every 3 seconds,
and 1000 HTTP requests every 10 seconds, each counted per source IP address and per router pod.
That stops a flood from a single address and leaves room for a browser page load, a parallel image
pull, and a few clients behind one NAT address.

The router drops a connection over the limit without an HTTP error, so the client sees a closed
connection rather than a status code. Behind a load balancer that does not pass client addresses
through to the router, with `PROXY` protocol, every client arrives from the address of the load
balancer. Raise the limits there, or the whole route shares one client's allowance.

```yaml
          routeRateLimits:
            allNamespaces: true
```

### projectTemplate

Owns the default project template, so new projects are created with the objects the rule looks for.
Existing namespaces are unaffected, as are namespaces an operator creates directly.

```yaml
          projectTemplate:
            name: 'project-request'
            networkPolicies: false
            quota:
              requests.cpu: '4'
              requests.memory: '8Gi'
              limits.cpu: '8'
              limits.memory: '16Gi'
            limitRange:
              default:
                cpu: '500m'
                memory: '512Mi'
              defaultRequest:
                cpu: '100m'
                memory: '256Mi'
```

Set `quota` and a `LimitRange` is written alongside it. Keep the `LimitRange`: without it the quota
refuses any pod that declares no resources, with `failed quota: must specify limits.cpu`. Its
`default` is also the ceiling for those pods, so size it for the workloads you expect.

Leave `networkPolicies` off. It writes a deny-by-default policy into every new project, which stops
the API server reaching an admission webhook there and breaks anything serving one.

Changes to the project template apply only once `openshift-apiserver` reloads. Until then
`oc new-project` produces a bare namespace while the configuration already names the template:

```console
oc get pods -n openshift-apiserver
oc rollout restart deployment/apiserver -n openshift-apiserver
```

### Node and operating system settings

`kubeletEviction`, `auditdConfig` and `sshdAccess` each write node configuration and **roll every
node in the pools listed**. Each is placed by its own `manual-remediations-<name>` label rather than
by a key here, so none of them apply until that label is set. The shipped defaults for `kubeletEviction`
and `auditdConfig` are the values the profiles check for. `sshdAccess` has no default and renders
nothing until a list is set.

```yaml
          kubeletEviction:
            evictionHard:
              imagefs.available: '15%'
              imagefs.inodesFree: '5%'
              memory.available: '100Mi'
              nodefs.available: '10%'
              nodefs.inodesFree: '5%'
          auditdConfig:
            settings:
              space_left_action: 'email'
          sshdAccess:
            AllowUsers:
              - 'core'
```

Setting `evictionHard` replaces the whole default map, so list every threshold. To change only one,
leave `evictionHard` unset and use `overrides`.

All three take `pools`. `kubeletEviction` also takes `overrides`, keyed by pool name and merged over
`evictionHard` per key, for a pool whose disks or workload differ. It defaults to every
`MachineConfigPool` found on the cluster, because naming only master and worker leaves a custom pool
unhardened. `auditdConfig` and `sshdAccess` default to master and worker.

`policy-master-node-config` writes `evictionHard` for the master pool when
`config.masterNodes.evictionHard.memoryAvailable` is set, with these disk defaults and that memory
value. While `master-nodes` is enabled, `policy-kubelet-eviction` stops asserting master. It does not
delete a leftover `autoshift-eviction-master`; remove that object after the hand-off as described in
[values-reference.md](values-reference.md#ownership-transfer-for-master-evictionhard). Leave
`memoryAvailable` unset to keep master on this policy, including any `overrides.master` entry.

`policy-worker-node-config` does the same for the worker pool when
`config.workerNodes.evictionHard.memoryAvailable` is set and `worker-node-config` is enabled. The
leftover object is `autoshift-eviction-worker`. The hand-off uses the same steps, with the worker
names in [values-reference.md](values-reference.md#worker-node-kubelet). Leave `memoryAvailable`
unset to keep worker on this policy, including any `overrides.worker` entry.

Read these before turning them on:

- `auditdConfig` sets `disk_error_action` and `disk_full_action` to `single`, which drops a node to
  single-user mode rather than let auditing stop. That is the control's intent and it is disruptive.
  `space_left_action` of `email` needs a working local mailer, or the warning goes nowhere.
- `sshdAccess` naming a group nobody belongs to locks everyone out of SSH on those nodes. On Red Hat
  CoreOS the usual account is `core`.

### rejectUnsignedImages

```yaml
          rejectUnsignedImages:
            pools:
              - 'master'
              - 'worker'
```

Writes a `MachineConfig` setting `/etc/containers/policy.json` to reject by default. This reboots
every node in the listed pools and stops unsigned image pulls. Leave the
`manual-remediations-reject-unsigned-images` label off until image signing is in place.

## Audit log forwarding

Two rules need audit logs sent off the cluster. These use the logging operator, not
`manualRemediations`:

```yaml
      labels:
        logging: 'true'
      config:
        logging:
          forwarders:
            - name: 'audit'
              collectorRoles:
                - 'collect-audit-logs'
              spec:
                outputs:
                  - name: 'audit-remote'
                    type: 'syslog'
                    syslog:
                      url: 'tls://syslog.example.com:6514'
                      rfc: 'RFC5424'
                pipelines:
                  - name: 'audit-to-remote'
                    inputRefs:
                      - 'audit'
                    outputRefs:
                      - 'audit-remote'
```

`spec` is `ClusterLogForwarder` schema and is passed through as written, so filters, tuning and any
output type work without a change here. List several entries for several destinations. The collector
`ServiceAccount` is created for you, named `<name>-collector` unless the spec says otherwise, and
bound to `collectorRoles`.

`logging: 'true'` also covers `cluster-logging-operator-exist`.

## Partitioning, at install only

The `partition-for-var-log*` rules want the audit log directories on their own filesystems, so a
full disk cannot silently stop auditing. Partitioning Red Hat CoreOS is an install time operation,
so there is no day two remediation.

Every one of these rules reports MANUAL, on a partitioned cluster and an unpartitioned one alike.
The check does not inspect the filesystem, it asks a person to confirm, so partitioning satisfies
the control an auditor checks without turning the result into a `PASS`. Accept each rule in
`manualReview` either way, and treat the partitions as the evidence behind that decision.

There are five of them, and each checks its own path: `/var/log`, `/var/log/audit`,
`/var/log/kube-apiserver`, `/var/log/oauth-apiserver` and `/var/log/openshift-apiserver`. A separate
`/var/log` does not satisfy the four nested inside it.

The [installation documentation][sep-var] describes adding a single partition, at `/var` or a
subdirectory of it. Ignition itself allows arbitrary partitioning, as [Create machine configs with Butane][cust]
describes.

Covering all five paths needs five partitions, so set `allowMultiple: true` to create more than
one. A `mountPath` outside `/var` is rejected.

Take `/var/log/audit`. It is the filesystem whose exhaustion stops auditing, and it is the only
partition rule the STIG has, so a single partition addresses that profile completely:

| Profile | Partition rules | Addressed by one `/var/log/audit` partition |
|---|---|---|
| DISA STIG V2R3 | 1 | all of them |
| NIST 800-53 moderate | 5 | one |

The remaining four NIST paths stay unpartitioned in that case. All five still need accepting in
`manualReview`, because the result is MANUAL whether the partition exists or not.

For clusters AutoShift provisions, set it in `config.clusterInstall`:

```yaml
        clusterInstall:
          diskPartitions:
            device: '/dev/sda'
            roles:
              - 'master'
              - 'worker'
            partitions:
              - label: 'varlogaudit'
                mountPath: '/var/log/audit'
                startMiB: 102400
                sizeMiB: 10000
                format: 'xfs'
```

That becomes a `MachineConfig` in the cluster's extra manifests, applied before a node first boots.
It works on bare metal through SiteConfig `extraManifestsRefs`, and on Amazon Web Services and
vSphere through Hive `provisioning.manifestsConfigMapRef`.

There is no day two equivalent. Ignition's disk and filesystem stages run once, in the initramfs on
first boot, and the marker that gates them is removed afterwards, so no amount of rebooting replays
them. Applying the same MachineConfig to a running node writes and enables the mount unit, which the
Machine Config Operator does handle, while the partition and filesystem never appear: the unit then
fails against a device that does not exist.
`device` must be the install disk. `startMiB` on the first partition sets the size of the root
filesystem, because root grows only as far as the next partition, so a small value is not a safe
default: it is the root filesystem. Container images live in `/var/lib/containers`, which stays on
root unless `/var` is a partition of its own, and a root that cannot hold the images fills up and
kubelet reports `DiskPressure` before the cluster operators finish starting. Give `/var` its own
partition with a `sizeMiB` of 0, which takes the rest of the disk and only makes sense on the last
entry. The full layout is in `autoshift/values/clusters/_example-cluster-install-baremetal.yaml`.

systemd orders nested mounts by path, so `/var/log` mounts before `/var/log/audit` without anything
extra. Mount unit names are escaped the way `systemd-escape --path` does it, because a hyphen inside
a path component is written `\x2d`: `/var/log/kube-apiserver` becomes
`var-log-kube\x2dapiserver.mount`.

On an existing cluster, accept these in `manualReview` and revisit at the next rebuild.

## The Container Security Operator

`container-security-operator-exists` asks for an operator that was deprecated in Red Hat Quay 3.16,
on OpenShift Container Platform 4.20, and is slated for removal. Red Hat Advanced Cluster Security
replaces it and shows vulnerability information in the web console, so AutoShift does not install it.

Enable `acs` and accept the rule naming the replacement:

```yaml
        compliance:
          manualReview:
            accepted:
              - name: 'ocp4-stig-v2r3-container-security-operator-exists'
                reason: 'Container Security Operator is deprecated. Red Hat Advanced Cluster Security provides the equivalent scanning and console integration.'
```

## What is left for a person

`policy-stig-manual-review` is inform only. It reports every `MANUAL` result, every `FAIL` with no
remediation, and any `INCONSISTENT` result that failed on at least one node, computed from the scan
on the cluster so it stays accurate as coverage changes. It stays NonCompliant while anything is
outstanding, which is the report rather than a fault.

Accepting a finding in `manualReview.accepted` also holds its `ComplianceRemediation` at
`apply: false`, so a scan running with `autoApply: true` does not change the cluster underneath a
decision to leave it as it is. A remediation name is the check name plus an optional `-1` or `-2`
suffix, and both are matched. Accepting a finding that was already remediated reverts it, in the
same way that adding it to a scan's `exclude` list does.

`INCONSISTENT` means a check returned different results across nodes. Most are simply
`NOT-APPLICABLE` on one node role and are not worth anyone's time, so only those with a `FAIL` among
their sources are reported. The detail is on the result itself:

```console
oc get compliancecheckresult -n openshift-compliance <name> \
  -o jsonpath='{.metadata.annotations.compliance\.openshift\.io/inconsistent-source}'
```

```console
oc get configurationpolicy -n <cluster> policy-stig-manual-review \
  -o jsonpath='{.status.compliancyDetails[*].conditions[*].message}'
```

Two groups always appear. Review items, such as least privilege in role bindings, the security
context constraint reviews and `/var/log/audit` partitioning, need a person to look and record a
decision. And `fips-mode-enabled-on-all-nodes`, which is an install time flag in
`install-config.yaml` and cannot be turned on afterwards.

`policy-quota-guard` is also inform only. It reports any quota that will reject pods, meaning a
compute quota with no `LimitRange` in its namespace, wherever that quota came from.

## Checking

```console
oc get compliancesuite -n openshift-compliance
oc get compliancecheckresult -n openshift-compliance \
  -o jsonpath='{range .items[*]}{.status}{"\n"}{end}' | sort | uniq -c
oc get complianceremediation -n openshift-compliance \
  -o jsonpath='{range .items[*]}{.spec.apply}{"\n"}{end}' | sort | uniq -c
```

| Symptom | Cause |
|---|---|
| No `ScanSettingBinding` is created | `config.compliance.scans` is not set |
| Scan never leaves `LAUNCHING` | the storage class cannot bind on a control plane node; set `compliance-storage-class` |
| Remediations stay `apply: false` | `autoApply` is false, or `compliance-auto-remediate` is `false` on the cluster |
| A rule stays `FAIL` after remediating | the scan has not rerun, or the node reboot it needs has not happened |
| `oc new-project` ignores the template | `openshift-apiserver` has not reloaded |
| Pods rejected with `must specify limits.cpu` | a quota with no `LimitRange`; `policy-quota-guard` reports these |

## Reference

AutoShift:

- `policies/stable/openshift-compliance-operator/` scanning, remediation and the review policies
- `policies/stable/manual-remediations/` one policy per finding with no automatic remediation
- [Values reference](values-reference.md)

Red Hat OpenShift Container Platform, [Compliance Operator][co]. The pages most used here:

- [Compliance Operator custom resource definition workflow](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/secure-compliance_crd_workflow)
- [Compliance Operator profiles](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/secure-compliance_profiles), for which STIG version ships in which operator release
- [Compliance Operator scan management](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/secure-co_overview_scan_management), including rescanning and scheduling
- [Use tailored profiles](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/secure-compliance_tailored_profiles), for `TailoredProfile` and the exempt regex variables
- [Apply a remediation](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/secure-compliance_applying)
- [Install the oc-compliance plugin](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/secure-oc_compliance_installing)

[co]: https://docs.redhat.com/en/documentation/openshift_container_platform/latest/secure-co_overview_concepts
[sep-var]: https://docs.redhat.com/en/documentation/openshift_container_platform/latest/install-creating_a_separate_var_partition
[cust]: https://docs.redhat.com/en/documentation/openshift_container_platform/latest/configure-installation_special_config_butane_2
