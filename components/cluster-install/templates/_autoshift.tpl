{{/*
=====================================================================================================
AutoShift adapter
=====================================================================================================
When .Values.autoshift is set, the chart is driven by AutoShift's cluster config schema instead of the
flat values (nodes[], agentClusterInstall, ...). The AutoShift chart renders one ArgoCD Application per
cluster with clusterInstall.method: argocd and passes:

  autoshift:
    clusterName: sno-01              # required; also the namespace
    config: { ... }                # merged cluster > clusterset > default config (networking, hosts,
                                   # disconnected, clusterInstall, clusterSet, ...)
    clusterSetSuffix: ''           # versionedClusterSets suffix
    owningNamespace: policies-autoshift

"cluster.init" translates that into the flat values once per render and writes them into .Values, so
every template keeps reading .Values.* unchanged. Every template includes "cluster.init" first, which
makes the result independent of template render order.

The translation mirrors policies/stable/cluster-install/manifests/siteconfig.yaml (FQDNs, BMC address,
NMState topology, mirror registry) so a cluster renders the same whichever method installs it.
*/}}

{{- define "cluster.init" -}}
{{- if and .Values.autoshift (not .Values.__autoshiftApplied) -}}
{{- $out := include "cluster.autoshift.translate" . | fromYaml -}}
{{- if hasKey $out "Error" -}}
{{- fail (printf "cluster-install AutoShift adapter: %s" $out.Error) -}}
{{- end -}}
{{- range $k, $v := $out -}}
{{- $_ := set $.Values $k $v -}}
{{- end -}}
{{- $_ := set .Values "__autoshiftApplied" true -}}
{{- end -}}
{{- end -}}

{{/*
NMState document for one host: the cluster's interface topology + routes + DNS, with the host's
per-interface overrides (static addresses, ports) and per-host routes. Same output as siteconfig.yaml.
Call with (dict "networking" $networking "host" $host). Returns YAML.
*/}}
{{- define "cluster.autoshift.nmstate" -}}
{{- $networking := .networking | default dict }}
{{- $host := .host | default dict }}
{{- $hostNet := $host.networking | default dict }}
{{- $hostIfaces := $hostNet.interfaces | default dict }}
{{- $doc := dict }}
{{- $dnsServers := dig "dns" "servers" list $networking }}
{{- if $dnsServers }}
{{- $resolver := dict "server" $dnsServers }}
{{- $dnsSearch := dig "dns" "search" list $networking }}
{{- if $dnsSearch }}
{{- $_ := set $resolver "search" $dnsSearch }}
{{- end }}
{{- $_ := set $doc "dns-resolver" (dict "config" $resolver) }}
{{- end }}
{{- $ifaces := list }}
{{- range $id, $t := ($networking.interfaces | default dict) }}
{{- $type := $t.type | default "ethernet" }}
{{- /* linux-bridge interfaces are day-2 VM networks (the nmstate policy creates them with their
     bridge settings); install networking only needs host connectivity. Same as SiteConfig. */}}
{{- if ne $type "linux-bridge" }}
{{- $i := dict "name" $t.name "type" $type "state" ($t.state | default "up") }}
{{- if $t.mac }}
{{- $_ := set $i "identifier" "mac-address" }}
{{- $_ := set $i "mac-address" $t.mac }}
{{- end }}
{{- if $t.mtu }}
{{- $_ := set $i "mtu" ($t.mtu | int) }}
{{- end }}
{{- $override := index $hostIfaces $id | default dict }}
{{- $v4 := $t.ipv4 | default "disabled" | toString }}
{{- if eq $v4 "disabled" }}
{{- $_ := set $i "ipv4" (dict "enabled" false "dhcp" false) }}
{{- else if eq $v4 "dhcp" }}
{{- $_ := set $i "ipv4" (dict "enabled" true "dhcp" true) }}
{{- else if eq $v4 "static" }}
{{- $ip := dict "enabled" true "dhcp" false }}
{{- $addrs := list }}
{{- range (dig "ipv4" "addresses" list $override) }}
{{- $addrs = append $addrs (dict "ip" .ip "prefix-length" (.prefixLength | int)) }}
{{- end }}
{{- if $addrs }}
{{- $_ := set $ip "address" $addrs }}
{{- end }}
{{- $_ := set $i "ipv4" $ip }}
{{- end }}
{{- $v6 := $t.ipv6 | default "disabled" | toString }}
{{- if eq $v6 "disabled" }}
{{- $_ := set $i "ipv6" (dict "enabled" false) }}
{{- else if eq $v6 "dhcp" }}
{{- $_ := set $i "ipv6" (dict "enabled" true "dhcp" true) }}
{{- else if eq $v6 "autoconf" }}
{{- $_ := set $i "ipv6" (dict "enabled" true "autoconf" true) }}
{{- else if eq $v6 "static" }}
{{- $ip := dict "enabled" true "dhcp" false "autoconf" false }}
{{- $addrs := list }}
{{- range (dig "ipv6" "addresses" list $override) }}
{{- $addrs = append $addrs (dict "ip" .ip "prefix-length" (.prefixLength | int)) }}
{{- end }}
{{- if $addrs }}
{{- $_ := set $ip "address" $addrs }}
{{- end }}
{{- $_ := set $i "ipv6" $ip }}
{{- end }}
{{- if eq $type "bond" }}
{{- $la := dict "mode" ($t.mode | default "802.3ad") }}
{{- $opts := deepCopy ($t.options | default dict) }}
{{- if $t.miimon }}
{{- $_ := set $opts "miimon" $t.miimon }}
{{- end }}
{{- if $opts }}
{{- $_ := set $la "options" $opts }}
{{- end }}
{{- $ports := $override.ports | default ($t.ports | default list) }}
{{- if $ports }}
{{- $_ := set $la "port" $ports }}
{{- end }}
{{- $_ := set $i "link-aggregation" $la }}
{{- $primaryMac := $host.primaryMac | default "" }}
{{- if and (not $primaryMac) $host.interfaces }}
{{- $primaryMac = (index $host.interfaces 0).macAddress | default "" }}
{{- end }}
{{- if $primaryMac }}
{{- $_ := set $i "mac-address" $primaryMac }}
{{- end }}
{{- end }}
{{- if eq $type "vlan" }}
{{- $_ := set $i "vlan" (dict "base-iface" $t.base "id" ($t.id | int)) }}
{{- end }}
{{- $ifaces = append $ifaces $i }}
{{- end }}
{{- end }}
{{- $_ := set $doc "interfaces" $ifaces }}
{{- $routes := list }}
{{- range $_, $r := ($networking.routes | default dict) }}
{{- $routes = append $routes (dict "destination" $r.destination "next-hop-address" $r.gateway "next-hop-interface" $r.interface) }}
{{- end }}
{{- range $_, $r := ($hostNet.routes | default dict) }}
{{- $routes = append $routes (dict "destination" $r.destination "next-hop-address" $r.gateway "next-hop-interface" $r.interface) }}
{{- end }}
{{- if $routes }}
{{- $_ := set $doc "routes" (dict "config" $routes) }}
{{- end }}
{{- toYaml $doc }}
{{- end -}}

{{/*
registries.conf for the Assisted Installer, same content as siteconfig.yaml's mirror-registry-config.
Call with the disconnected.mirrorRegistry dict. Returns the TOML text.
*/}}
{{- define "cluster.autoshift.registriesConf" -}}
{{- $host := .host }}
{{- $url := $host }}
{{- if .path }}{{ $url = printf "%s/%s" $host .path }}{{ end -}}
unqualified-search-registries = ["registry.access.redhat.com", "docker.io"]
{{- range .mirrors }}
{{- $loc := $url }}
{{- if .mirror }}{{ $loc = printf "%s/%s" $host .mirror }}{{ end }}
[[registry]]
  prefix = ""
  location = "{{ .source }}"
  mirror-by-digest-only = true
  [[registry.mirror]]
    location = "{{ $loc }}"
{{- end }}
{{- end -}}

{{/*
The translation itself. Emits the flat chart values as YAML, or {Error: "..."}.
*/}}
{{- define "cluster.autoshift.translate" -}}
{{- $a := .Values.autoshift }}
{{- $name := $a.clusterName | default "" }}
{{- $cfg := $a.config | default dict }}
{{- $ci := $cfg.clusterInstall | default dict }}
{{- $ac := $ci.argocd | default dict }}
{{- $net := $cfg.networking | default dict }}
{{- $hosts := $cfg.hosts | default dict }}
{{- $mr := dig "mirrorRegistry" dict ($cfg.disconnected | default dict) }}
{{- $errors := list }}
{{- if not $name }}{{ $errors = append $errors "autoshift.clusterName is required" }}{{ end }}
{{- if not $ci.baseDomain }}{{ $errors = append $errors "clusterInstall.baseDomain is required" }}{{ end }}
{{- if not $ci.sshPublicKey }}{{ $errors = append $errors "clusterInstall.sshPublicKey is required (sshPublicKeyRef is not supported with method: argocd)" }}{{ end }}
{{- if not $hosts }}{{ $errors = append $errors "hosts must define at least one host" }}{{ end }}
{{- if $errors }}
Error: {{ join "; " $errors | quote }}
{{- else }}
{{- $baseDomain := $ci.baseDomain }}
{{- $cp := $ci.controlPlaneAgents | default 3 | int }}
{{- $workers := $ci.workerAgents | default 0 | int }}
{{- $arbiters := 0 }}
{{- range $_, $h := $hosts }}
{{- if eq ($h.role | default "master") "arbiter" }}{{ $arbiters = add1 $arbiters }}{{ end }}
{{- end }}
{{- if eq $workers 0 }}{{ $workers = sub (sub (len $hosts) $cp) $arbiters | int }}{{ end }}
{{- $imageSet := $ci.clusterImageSet | default (printf "openshift-image-set-%s" (toString $ci.openshiftVersion)) }}
{{- $bmcEndpoint := $ci.bmcEndpoint | default "/redfish/v1/Systems/1" }}

{{- /* ---- nodes ---- */}}
{{- $nodes := list }}
{{- range $hostname, $host := $hosts }}
{{- $hostEndpoint := $host.bmcEndpoint | default $bmcEndpoint }}
{{- $n := dict "name" $hostname "hostname" (printf "%s.%s.%s" $hostname $name $baseDomain) "role" ($host.role | default "master") "bootMACAddress" $host.bootMACAddress "bmcSecretName" (printf "%s-bmc-cred" $hostname) }}
{{- if $host.bmcIP }}
{{- $_ := set $n "bmcAddress" (printf "%s://%s%s" ($host.bmcPrefix | default "redfish-virtualmedia") $host.bmcIP $hostEndpoint) }}
{{- end }}
{{- if $host.rootDeviceHints }}
{{- $_ := set $n "rootDeviceHints" $host.rootDeviceHints }}
{{- end }}
{{- if $host.bootMode }}
{{- $_ := set $n "bootMode" $host.bootMode }}
{{- end }}
{{- if dig "bmcCredentialRef" "name" "" $host }}
{{- $_ := set $n "bmcExternalSecretKey" $host.bmcCredentialRef.name }}
{{- end }}
{{- $hwIfaces := list }}
{{- range $idx, $iface := ($host.interfaces | default list) }}
{{- $hwIfaces = append $hwIfaces (dict "name" ($iface.name | default (printf "eno%d" (add $idx 1))) "macAddress" $iface.macAddress) }}
{{- end }}
{{- $nm := include "cluster.autoshift.nmstate" (dict "networking" $net "host" $host) | fromYaml }}
{{- $_ := set $n "network" (dict "interfaces" $hwIfaces "config" $nm) }}
{{- $nodes = append $nodes $n }}
{{- end }}

{{- /* ---- AgentClusterInstall ---- */}}
{{- $acinet := dict }}
{{- $cn := $net.clusterNetwork | default (dict "cidr" "10.128.0.0/14" "hostPrefix" 23) }}
{{- $_ := set $acinet "clusterNetwork" (list (dict "cidr" $cn.cidr "hostPrefix" ($cn.hostPrefix | int))) }}
{{- $_ := set $acinet "serviceNetwork" ($net.serviceNetwork | default (list "172.30.0.0/16")) }}
{{- if dig "machineNetwork" "cidr" "" $net }}
{{- $_ := set $acinet "machineNetwork" (list (dict "cidr" $net.machineNetwork.cidr)) }}
{{- end }}
{{- if $ac.clusterNetworkMTU }}
{{- $_ := set $acinet "clusterNetworkMTU" $ac.clusterNetworkMTU }}
{{- end }}
{{- $ico := dict }}
{{- if eq ($ci.cpuPartitioning | default "None" | toString) "AllNodes" }}
{{- $_ := set $ico "cpuPartitioningMode" "AllNodes" }}
{{- end }}
{{- if eq (toString $ci.fips) "true" }}
{{- $_ := set $ico "fips" true }}
{{- end }}
{{- if $ac.capabilities }}
{{- $_ := set $ico "capabilities" $ac.capabilities }}
{{- end }}
{{- if $ac.proxy }}
{{- $_ := set $ico "proxy" $ac.proxy }}
{{- end }}
{{- $prov := dict "controlPlaneAgents" $cp "workerAgents" $workers }}
{{- if gt $arbiters 0 }}
{{- $_ := set $prov "arbiterAgents" $arbiters }}
{{- end }}
{{- $aci := dict "imageSetRef" $imageSet "networking" $acinet "provisionRequirements" $prov "installConfigOverrides" $ico }}
{{- if gt (add $cp $workers | int) 1 }}
{{- $_ := set $aci "platformType" "BareMetal" }}
{{- $_ := set $aci "apiVIP" $ci.apiVip }}
{{- $_ := set $aci "ingressVIP" $ci.ingressVip }}
{{- end }}
{{- if hasKey $ci "mastersSchedulable" }}
{{- $_ := set $aci "mastersSchedulable" $ci.mastersSchedulable }}
{{- end }}

{{- /* ---- InfraEnv + mirror registry ---- */}}
{{- $ie := dict "cpuArchitecture" ($ci.cpuArch | default "x86_64") }}
{{- if $ci.ntpSources }}
{{- $_ := set $ie "additionalNTPSources" $ci.ntpSources }}
{{- end }}
{{- if $ac.kernelArguments }}
{{- $_ := set $ie "kernelArguments" $ac.kernelArguments }}
{{- end }}
{{- $manifests := deepCopy ($ac.clusterManifests | default dict) }}
{{- $mirrors := $mr.mirrors | default list }}
{{- $mirrorCfg := dict }}
{{- if $mirrors }}
{{- $mirrorCfg = dict "name" "mirror-registry-config" "registriesConf" (include "cluster.autoshift.registriesConf" $mr) }}
{{- if $mr.ca }}
{{- $_ := set $mirrorCfg "caBundle" $mr.ca }}
{{- end }}
{{- $_ := set $ie "imageType" "full-iso" }}
{{- $_ := set $ie "ignitionConfigOverride" "{\"ignition\":{\"version\":\"3.1.0\"},\"storage\":{\"files\":[{\"path\":\"/etc/containers/policy.json\",\"mode\":420,\"overwrite\":true,\"contents\":{\"source\":\"data:text/plain;base64,ewogICJkZWZhdWx0IjogW3sidHlwZSI6ICJpbnNlY3VyZUFjY2VwdEFueXRoaW5nIn1dCn0K\"}}]}}" }}
{{- $idms := list }}
{{- range $mirrors }}
{{- $loc := $mr.host }}
{{- if $mr.path }}{{ $loc = printf "%s/%s" $mr.host $mr.path }}{{ end }}
{{- if .mirror }}{{ $loc = printf "%s/%s" $mr.host .mirror }}{{ end }}
{{- $idms = append $idms (dict "source" .source "mirrors" (list $loc)) }}
{{- end }}
{{- $_ := set $manifests "99-autoshift-idms.yaml" (dict "apiVersion" "config.openshift.io/v1" "kind" "ImageDigestMirrorSet" "metadata" (dict "name" "autoshift-disconnected-mirrors") "spec" (dict "imageDigestMirrors" $idms) | toYaml) }}
{{- end }}
{{- if $mr.ca }}
{{- $_ := set $ie "additionalTrustBundle" $mr.ca }}
{{- end }}

{{- /* ---- ManagedCluster labels ----
     autoshift.io/* labels are stamped by the cluster-labels policy, as for the other install methods.
     Only the two ownership labels are set here, with the values cluster-labels writes: the
     cluster-install policies stop managing a cluster whose ManagedCluster lacks them, so they must
     be there from the moment the chart creates it. */}}
{{- $mcLabels := dict }}
{{- if $a.owningNamespace }}
{{- $_ := set $mcLabels "autoshift.io/owning-namespace" $a.owningNamespace }}
{{- $_ := set $mcLabels "autoshift.io/owning-deployment" (trimPrefix "policies-" $a.owningNamespace) }}
{{- end }}

{{- $commonLabels := dict }}
{{- range $k, $v := ($ac.commonLabels | default dict) }}
{{- if not (hasPrefix "autoshift.io/" $k) }}
{{- $_ := set $commonLabels $k $v }}
{{- end }}
{{- end }}

{{- /* ---- Secrets: policy copy (default) or External Secrets Operator ---- */}}
{{- $secrets := $ac.secrets | default dict }}
{{- $secretSource := $secrets.source | default "policy" }}
{{- $es := dict "enabled" "false" }}
{{- if eq $secretSource "eso" }}
{{- $es = deepCopy ($secrets.eso | default dict) }}
{{- $_ := set $es "enabled" "true" }}
{{- end }}

{{- /* ---- addons: KlusterletAddonConfig (prereqs policy) owns the governance addons ---- */}}
{{- $addons := dict "governancePolicyFramework" false "configPolicyController" false "governanceStandaloneHubTemplating" (dig "addons" "governanceStandaloneHubTemplating" false $ac) }}
{{- if dig "addons" "hubTemplatingSecretAccess" nil $ac }}
{{- $_ := set $addons "hubTemplatingSecretAccess" $ac.addons.hubTemplatingSecretAccess }}
{{- end }}

{{- /* argocd-agent: AutoShift enrolls clusters with its own agent policies (gitops-infra label,
     docs/gitops-agent.md), so the chart's install-time enrollment is never used in AutoShift mode. */}}
{{- $argocdAgent := dict }}

{{- $out := dict
  "clusterName" $name
  "namespace" $name
  "baseDomain" $baseDomain
  "sshPublicKey" $ci.sshPublicKey
  "deployMethod" "argocd"
  "fencing" (eq (printf "%v" ($ci.fencing | default false)) "true" | toString)
  "createSecrets" "false"
  "waitForSecrets" "true"
  "rejectSiteConfigClusterInstance" "true"
  "pullSecretName" (printf "%s-pull-secret" $name)
  "pullSecret" (dict)
  "externalSecrets" $es
  "namespaceResourcePolicy" ($ac.namespaceResourcePolicy | default "keep")
  "registrationMode" ($ac.registrationMode | default "push")
  "createManagedCluster" "true"
  "clusterSet" (printf "%s%s" ($cfg.clusterSet | default "default") ($a.clusterSetSuffix | default ""))
  "createClusterSet" "false"
  "managedClusterLabels" $mcLabels
  "commonLabels" $commonLabels
  "addons" $addons
  "resetBMCs" ($ac.resetBMCs | default false | toString)
  "rebootBMCs" ($ac.rebootBMCs | default false | toString)
  "cleanIronicNodes" ($ac.cleanIronicNodes | default false | toString)
  "resetBMCsOnEverySync" "false"
  "deployCertsToBMCs" ($ac.deployCertsToBMCs | default false | toString)
  "autoApproveHosts" ($ac.autoApproveHosts | default false | toString)
  "baremetalHostPaused" ($ac.baremetalHostPaused | default false | toString)
  "baremetalHostInspectionEnabled" ($ac.inspection | default false | toString)
  "baremetalHostAutomatedCleaningMode" ($ac.automatedCleaningMode | default "disabled")
  "baremetalHostBootMode" ($ac.bootMode | default "UEFI")
  "baremetalHostResourcePolicy" ($ac.baremetalHostResourcePolicy | default "keep")
  "agentClusterInstall" $aci
  "infraEnv" $ie
  "clusterManifests" $manifests
  "nodes" $nodes
  "mirrorRegistryConfig" $mirrorCfg
  "clusterCurator" ($ac.clusterCurator | default dict)
  "argocdAgent" $argocdAgent
}}
{{- if $ac.executionEnvironmentImage }}
{{- $_ := set $out "executionEnvironmentImage" $ac.executionEnvironmentImage }}
{{- end }}
{{- toYaml $out }}
{{- end }}
{{- end -}}
