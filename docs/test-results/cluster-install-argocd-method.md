# Test results: `clusterInstall.method: argocd`

Live tests of the `argocd` cluster-install method (the `components/cluster-install` chart driven by
AutoShift values), run in December 2026 on a lab hub with three bare-metal hosts. The two-node
topologies (arbiter and fencing) were tested as extra coverage of the same method. Usage is in
`docs/cluster-install.md`.

## Summary

| # | Cluster | Topology | Method | Registration | Install | Policies | Result |
|---|---|---|---|---|---|---|---|
| 1 | sno-a | SNO | argocd | push | ~43 min (3 in parallel) | All Compliant | **Pass** |
| 2 | sno-b | SNO | argocd | pull | ~43 min | All Compliant | **Pass** |
| 3 | sno-c | SNO | argocd | pull | ~43 min | All Compliant | **Pass** |
| 4 | compact | 3-node compact | argocd | pull + Argo CD agent | Pass | All Compliant | **Pass** |
| 5 | tna | Two-node arbiter (2 + 1) | argocd | pull + Argo CD agent | 30 min | All Compliant | **Pass** |
| 6 | tnf | Two-node fencing | argocd | pull + Argo CD agent | 66 min (first attempt hung in `finalizing`, F1) | All Compliant | **Pass with caveats** (F1); fencing and peer recovery verified |
| 7 | tna-sc | Two-node arbiter (2 + 1) | siteconfig | n/a | Rendered and provisioned; hosts never booted the install disk | n/a | **Fail (hardware boot handling, not topology)** |
| 8 | tnf-sc | Two-node fencing | siteconfig | n/a | Not run live (same boot issue as #7); rendering covered offline | n/a | **Not tested live** |

Every argocd-method cluster was torn down by removing it from values (cascade delete). Each teardown
took about 5–6 minutes and left nothing behind on the hub (BMHs, namespaces, ManagedClusters,
Secrets).

## Environment

| Component | Version / detail |
|---|---|
| Hub | SNO, OpenShift 4.22.18 |
| RHACM / MCE | 2.17.5 / 2.17.5 |
| OpenShift GitOps | 1.21.10 (argocd-agent 0.9.1) |
| cert-manager | 1.21.0 |
| Spoke release | OpenShift 4.22.25, channel `stable` |
| Hosts | 3 small-form-factor servers, 24 vCPU, OpenBMC Redfish (`redfish-virtualmedia+https`) |
| Host network | `bond0` 802.3ad (2 × 1 GbE, `xmit_hash_policy: layer2+3`, MTU 1500), static IPs |
| Install options | `cpuPartitioning: AllNodes`, `baselineCapabilitySet: None` plus baremetal, Console, Storage, Ingress, NodeTuning, OperatorLifecycleManager, marketplace, CSISnapshot |
| Hub Argo CD | infra application controller memory limit raised to 6Gi (2Gi was OOMKilled with ~66 apps plus the install apps) |

Test values referenced ESO or pre-created Secrets only; no credentials were in values files.

## Policies applied to every spoke

All clusters joined the same managed clusterset, got ~123–130 `autoshift.io/*` labels and the
standard add-ons (application-manager, cert-policy-controller, cluster-proxy,
config-policy-controller, governance-policy-framework, governance-standalone-hub-templating,
managed-serviceaccount, work-manager), all `Available=True`.

Policies on the multi-node clusters (compact, tna, tnf), all **Compliant**:

| Area | Policies |
|---|---|
| ACS | acs-operator-install, acs-secured-cluster, acs-sync-bundle, acs-console-link |
| GitOps | gitops-operator-install |
| LVM | lvm-operator-install, lvmcluster |
| MetalLB | metallb-operator-install, deploy-metallb, metallb-ippool-config, metallb-l2-config, metallb-bgp-config, metallb-peer-config |
| NMState | nmstate-operator-install, nmstate, nmstate-nncp |
| Virtualization | virt-operator-install, virtualization-hyperconverged |
| Other | opentelemetry-operator-install, dns-tolerations |

The SNO clusters got the same set plus `workload-partitioning`. Policy counts differ by
per-cluster extras.

Hub-side policies exercised: `cluster-install-prereqs`, `cluster-install-secrets`,
`cluster-install-siteconfig` and `acm-provisioning`, all Compliant.

## Per-test detail

### 1–3. Three SNOs in parallel (one push, two pull)

- The chart ran in wave order: ExternalSecrets / wait-for-secrets → preflight → reset-bmcs → BMHs
  (paused) → configure-bmcs (certs, unpause) → patch-bmh → configure-bmc-boot → auto-approve,
  update-agents, update-manifests.
- All three installed and imported in about 43 minutes.
- Re-sync guard: forcing a re-sync after install skipped reset-bmcs ("AgentClusterInstall …
  already exists"), so a running cluster is never power-cycled.
- Cascade teardown took about 6 minutes and left nothing behind.

### 4. compact (3 control-plane nodes, pull, Argo CD agent)

- Topology `HighlyAvailable`, 3 schedulable masters.
- Argo CD agent: a hub Application targeting the cluster synced on the spoke, and status flowed
  back to the hub (see the note on the agent design below).
- Observation: a `ClusterVersion` manifest asking for `eus-4.22` was overridden; the cluster
  reports `stable-4.22` (O1).

### 5. tna: two-node arbiter

| Item | Result |
|---|---|
| AgentClusterInstall | `provisionRequirements: {controlPlaneAgents: 2, arbiterAgents: 1, workerAgents: 0}` |
| Agents | host0 and host1 `master`; host2 `arbiter` (role from the BMH annotation, set by update-agents) |
| Install | Validated → Completed in 30 min |
| Topology | `controlPlaneTopology: HighlyAvailableArbiter`, `infrastructureTopology: HighlyAvailable` |
| Nodes | host0/1 `control-plane,master,worker`; host2 `arbiter`, tainted `node-role.kubernetes.io/arbiter` |
| etcd | 3 members |
| Policies | All Compliant |
| Argo CD agent | Agent running; a hub Application reported Synced on the spoke |
| Teardown | 5.4 min, nothing left behind |

### 6. tnf: two-node fencing

| Item | Result |
|---|---|
| Hub prerequisite | `TNF_CLUSTERS_SUPPORT: 'true'` in the assisted-service ConfigMap; assisted-service restarted with it. In this PR that is `config.acm.provisioning.assistedServiceConfig` |
| AgentClusterInstall | `controlPlaneAgents: 2`, no arbiter, no workers |
| Fencing credentials | Job `<cluster>-fencing-credentials` set `fencingCredentialsSecretRef` on both Agents (B4) |
| Install | Validated → nodes Done in 30 min; then stuck in `finalizing` (F1) until CloudCredential was enabled; Completed |
| Topology | `controlPlaneTopology: DualReplica` |
| Pacemaker | `pcs status`: 2 nodes online, quorum; `kubelet-clone` and `etcd-clone` (podman-etcd) started on both; a `fence_redfish` stonith device per node started (port 443, `systems_uri=/redfish/v1/Systems/system`, `ssl_insecure=1`) |
| CEO TNF jobs | tnf-setup, tnf-auth (×2), tnf-fencing, tnf-after-setup (×2), tnf-update-setup all Complete |
| Policies | All Compliant |
| Fencing test | `pcs stonith fence host1` from host0: Redfish reboot in ~16 s; API recovered on host0 in ~90 s; etcd kept running on host0 |
| Peer recovery | First run: host1 rebooted without network (F2). Rerun with the F2 fix: recovered (see below) |

#### tnf rerun (F2 and F3 fixes)

The cluster was reinstalled from the branch with both fixes, with `CloudCredential` in the
capabilities. The first rerun was on host0 and host1. host1 did not come back after its fence
because its firmware stopped before the OS on every reset, which is a known fault of that host
(it overheats). The cluster was torn down and reinstalled on host0 and host2:

| Item | Result |
|---|---|
| Install | Validated → Completed in 66 min, no `finalizing` hang |
| Policies | All Compliant |
| NNCPs (F2) | None rendered: with a single bond, every interface is in the uplink chain |
| Hub ConfigMaps (F3) | `import-configmap.yaml` and `argocd-agent-client-tls.yaml` removed after `Completed` by `<cluster>-scrub-install-credentials` |
| Spoke (F3) | `spoke-config` ConfigMap and ClusterRoleBinding deleted by the import Job |
| Pacemaker before the fence | Both nodes online; kubelet, etcd and both `fence_redfish` devices started |
| Fencing test | `pcs stonith fence host2` from host0: reboot reported successful; host2 booted 32 s later and was `Ready` about 2.5 min after the fence |
| Peer recovery | Bond with both ports up, `br-ex` with its IP; host2 back online in pacemaker with kubelet and etcd started; 2 started, non-learner etcd members |

While host2 was away, pacemaker logged one failed etcd start on host0 (ports still bound) and
then recovered.

### 7. tna-sc: two-node arbiter, SiteConfig method

| Item | Result |
|---|---|
| ClusterInstance | Accepted: `clusterType: HighlyAvailableArbiter`; host0/host1 `master`, host2 `arbiter`; Validated, RenderedTemplates and Applied all True |
| Provisioning | BMAC/Ironic booted the discovery ISO; Agents bound with the right roles; installation started |
| Failure | Two hosts wrote the disk, rebooted, and never came back from it: `installing-pending-user-action` ("Host timed out when pulling the configuration files. Verify … the host boots from the OpenShift installation disk") |
| Cause | Boot-device handling on this OpenBMC hardware after the first reboot. This is the reason the chart exists: its `configure-bmc-boot` Job sets the boot override and virtual-media state that SiteConfig/Ironic leave wrong on this hardware |
| Conclusion | SiteConfig renders and accepts the TNA topology correctly. A full install needs hardware that SiteConfig handles |

Teardown: removing the cluster from values deleted nothing. The SiteConfig method is
policy-driven and does not prune (existing behaviour). It was removed by hand: ClusterInstance
(the SiteConfig operator deletes what it rendered), then ManagedCluster, then namespace. The
argocd method's cascade delete needs none of these steps.

### 8. tnf-sc: two-node fencing, SiteConfig method

Not run live: it would hit the same boot failure as #7 on this hardware. Offline, the SiteConfig
template renders `controlPlaneAgents: 2` and adds
`bmac.agent-install.openshift.io/create-fencing-credentials-secret` to each BareMetalHost. Under
SiteConfig the BMHs carry the `infraenvs.agent-install.openshift.io` label, so BMAC manages them and
builds the fencing Secrets itself (unlike the argocd method, B4). F1 applies here too.

## Argo CD agent design used in testing

The agent checks in #4–#6 used an earlier design in which AutoShift ran its own agent principal
and the chart enrolled each cluster at install time. Upstream has since added the Argo CD agent
tiers (`docs/gitops-agent.md`), so this PR drops that design: in AutoShift mode the chart never
enrolls the agent, and the validator rejects `clusterInstall.argocd.argocdAgent`. A provisioned
cluster joins the agent tier like any other cluster, through its `gitops-infra` label. What the
tests still cover for this PR is that install manifests from more than one ConfigMap reach the
spoke and that pull mode holds the install until they are attached.

## Findings

### F1. MCE 2.17 forces `DevPreviewNoUpgrade` on TNF installs (external, blocking for production)

assisted-service on `release-ocm-2.17` sets `featureSet: DevPreviewNoUpgrade` unconditionally in
`handleFencing`. Upstream assisted-service has fixed this (TechPreviewNoUpgrade for 4.20–4.21,
nothing from 4.22, where TNF is GA). Effects seen:

- The cluster is permanently non-upgradeable (`Upgradeable=False`,
  `FeatureGates_RestrictedFeatureGates_DevPreviewNoUpgrade`).
- With `baselineCapabilitySet: None` and no `CloudCredential`, the DevPreview payload contains a
  CAPI `CredentialsRequest` whose CRD is absent, so the CVO fails with
  `UpdatePayloadResourceTypeMissing` and the install hangs in `finalizing`. Adding
  `CloudCredential` to `additionalEnabledCapabilities` unstuck it within minutes.
- The DevPreview payload also runs Cluster API controllers. With `baselineCapabilitySet: None` and
  no `MachineAPI` capability, `capi-controllers` crash-loops (no `ControlPlaneMachineSet` CRD), so
  ClusterVersion reports `Failing=True` after install. The cluster, pacemaker and fencing are
  unaffected.

**Recommendation:** use TNF on MCE 2.17.x for evaluation only. Until a fixed MCE ships, include
`CloudCredential` in the capabilities of TNF clusters (or use the default capability set). Both
methods are affected; it happens inside assisted-service.

### F2. Day-2 nmstate NNCPs conflict with the OVN `br-ex` uplink (pre-existing; fixed, verified live)

`config.networking` is read by both the install (NMStateConfig / ClusterInstance) and the day-2
`nmstate` policy, which renders NNCPs (`nmstate-ethernet-*`, `nmstate-host-<host>`,
`nmstate-network-config`). When the configured bond becomes OVN's `br-ex` uplink (the normal case
for a single bond):

- `nmstate-host-*` (static IP on `bond0`) and `nmstate-network-config` (default route via `bond0`)
  fail, because the IP and route live on `br-ex`, and nmstate rolls them back.
- After the fence-triggered reboot, host1 came up with `bond0` empty (no persistent bond-port
  profiles), one NIC taken by NetworkManager's default DHCP profile, and configure-ovs built
  `br-ex` on the empty bond. The node had its IP but no L2 path.

Anyone following the cluster-install docs, which put install networking under
`config.networking`, gets these NNCPs.

**Fix:** the nncp policy works out the uplink (the interface of the default route) and skips it,
its VLAN base and bond ports, routes through it, and DNS. Everything else (storage bonds, VLANs,
OVS bridges, OVN mappings) is still rendered, and `day2: true|false` overrides per item. Covered by
`TestNNCP_SkipsBrExUplink`, which fails on the old template. The baremetal example gains a day-2
storage bond and VLAN, so e2e still covers bond, VLAN, options and per-host NNCPs. NNCPs already
created for an uplink are not pruned; delete them by hand (`policies/stable/nmstate/README.md`).

Not changed here: `clustersets/_example.yaml` defines an OVS bridge named `br-ex` with port
`bond0`, which re-declares OVN's own bridge. Localnet examples should probably use another bridge
name.

### F3. Install credentials left in ConfigMaps (security; fixed, verified live)

assisted-service only accepts extra install manifests from ConfigMaps (`manifestsConfigMapRefs`).
Pull mode put the klusterlet bootstrap credentials in the import ConfigMap, and they stayed on the
hub after install. On the spoke, the pull-mode `spoke-config` ConfigMap and its cluster-admin
ClusterRoleBinding were also left behind.

**Fix:** a wave-6 Job (`<cluster>-scrub-install-credentials`) waits for the AgentClusterInstall to
report `Completed`, then removes `import-configmap.yaml` (and, for standalone chart use,
`argocd-agent-client-tls.yaml`) from every referenced manifests ConfigMap. The spoke import Job
deletes its ConfigMap and ClusterRoleBinding once the import manifests are applied.

### Bugs found and fixed during testing

| # | Symptom | Fix |
|---|---|---|
| B1 | Hub Argo CD controller OOMKilled at 2Gi | Raise the infra application controller limit (hub values; not part of this PR) |
| B2 | Pull mode released `holdInstallation` before the agent manifests ConfigMap was attached (standalone chart use with the agent) | update-manifests waits for the agent ConfigMap ref before releasing the hold |
| B3 | Immutable Job template on chart change | Install Applications ignore Job `/spec/template` and `/spec/selector` |
| B4 | TNF Agents never got fencing credentials: the argocd method bypasses BMAC, so the BMH annotation did nothing | Chart Job `fencing-credentials` builds `<agent>-fencing-credentials` from the BMH BMC address and BMC Secret |
| B5 | The hub-templating secret reader Role was shared by every install Application, so all but one showed OutOfSync | One Role per cluster |

## Observations

- **O1.** A `ClusterVersion` manifest setting `channel: eus-4.22` was overridden; the installed
  cluster reports `stable-4.22`. Set the channel after install (policy) instead.
- **O2.** One BMC returned a single HTTP 401 while Ironic was driving several hosts; the retry
  succeeded. Possibly flaky under concurrent Redfish sessions.
- **O3.** Spoke API hostnames had no DNS from the test workstation; checks used the API VIP with
  `--tls-server-name`.
