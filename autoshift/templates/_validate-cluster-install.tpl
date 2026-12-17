{{/*
Validate disconnected config block.
Called with dict "path" (string prefix for errors) "config" (the disconnected dict).
Returns newline-separated error strings (empty string = no errors).
*/}}
{{/*
Validate an osImages list. Called with dict "path" (full field prefix for errors) "images" (list).
Shared so config.acm.provisioning.osImages and the deprecated disconnected.osImages agree.
*/}}
{{- define "autoshift.validate-os-images" -}}
  {{- $path := .path -}}
  {{- $validOsImageKeys := list "openshiftVersion" "version" "cpuArchitecture" "url" "rootFSUrl" -}}
  {{- range $idx, $img := (.images | default list) -}}
    {{- range $key, $_ := $img -}}
      {{- if not (has $key $validOsImageKeys) }}
{{ printf "%s[%d].%s is not a recognized field (valid: %s)" $path $idx $key (join ", " $validOsImageKeys) }}
      {{- end -}}
    {{- end -}}
    {{- if not (index $img "openshiftVersion") }}
{{ printf "%s[%d].openshiftVersion is required" $path $idx }}
    {{- end -}}
    {{- if not (index $img "version") }}
{{ printf "%s[%d].version is required (RHCOS version string)" $path $idx }}
    {{- end -}}
    {{- if not (index $img "url") }}
{{ printf "%s[%d].url is required (path to RHCOS live ISO)" $path $idx }}
    {{- end -}}
  {{- end -}}
{{- end -}}

{{/*
Validate acm.provisioning.annotations and acm.provisioning.assistedServiceConfig.
Called with dict "path" (string prefix for errors) "provisioning" (the acm.provisioning dict).
Both become string maps on the cluster. An unquoted true or 1000000 would not stay a string.
*/}}
{{- define "autoshift.validate-acm-provisioning-maps" -}}
  {{- $path := .path -}}
  {{- $provisioning := .provisioning -}}
  {{- $cmAnnotation := "unsupported.agent-install.openshift.io/assisted-service-configmap" -}}
  {{- $cmName := "assisted-service-config" -}}
  {{- range $field := (list "annotations" "assistedServiceConfig") -}}
    {{- $entries := (index $provisioning $field) -}}
    {{- if kindIs "map" $entries -}}
      {{- range $key, $value := $entries -}}
        {{- if not (kindIs "string" $value) }}
{{ printf "%s: acm.provisioning.%s.%s must be a quoted string" $path $field $key }}
        {{- end -}}
      {{- end -}}
    {{- else if not (kindIs "invalid" $entries) }}
{{ printf "%s: acm.provisioning.%s must be a map of strings" $path $field }}
    {{- end -}}
  {{- end -}}
  {{- if and (kindIs "map" $provisioning.annotations) $provisioning.assistedServiceConfig -}}
    {{- if ne (toString (dig $cmAnnotation $cmName $provisioning.annotations)) $cmName }}
{{ printf "%s: acm.provisioning.annotations sets %s to another ConfigMap while assistedServiceConfig is set; remove one" $path $cmAnnotation }}
    {{- end -}}
  {{- end -}}
{{- end -}}

{{- define "autoshift.validate-disconnected" -}}
  {{- $path := .path -}}
  {{- $disconnected := .config -}}
  {{- $validDisconnectedKeys := list "mirrorRegistry" "useIDMS" "disableDefaultCatalogs" "catalogs" "osImages" "releaseSignatures" -}}
  {{- $validSignatureKeys := list "version" "digest" "signatures" -}}
  {{- $validMirrorRegKeys := list "host" "path" "ca" "caRef" "mirrors" "tagMirrors" "releaseImage" -}}
  {{- $validMirrorEntryKeys := list "source" "mirror" -}}
  {{- $validCaRefKeys := list "name" "key" "namespace" -}}
  {{- $validCatalogKeys := list "source" "imagePath" "tag" "publisher" "displayName" "updateInterval" -}}
  {{- range $key, $_ := $disconnected -}}
    {{- if not (has $key $validDisconnectedKeys) }}
{{ printf "%s: disconnected.%s is not a recognized field (valid: %s)" $path $key (join ", " $validDisconnectedKeys) }}
    {{- end -}}
  {{- end -}}
  {{- $mirrorReg := ($disconnected.mirrorRegistry | default dict) -}}
  {{- range $key, $_ := $mirrorReg -}}
    {{- if not (has $key $validMirrorRegKeys) }}
{{ printf "%s: disconnected.mirrorRegistry.%s is not a recognized field (valid: %s)" $path $key (join ", " $validMirrorRegKeys) }}
    {{- end -}}
  {{- end -}}
  {{- $mirrorEntries := ($mirrorReg.mirrors | default list) -}}
  {{- if gt (len $mirrorEntries) 0 -}}
    {{- if not $mirrorReg.host }}
{{ printf "%s: disconnected.mirrorRegistry.host is required when mirrors are defined" $path }}
    {{- end -}}
    {{- range $idx, $entry := $mirrorEntries -}}
      {{- range $key, $_ := $entry -}}
        {{- if not (has $key $validMirrorEntryKeys) }}
{{ printf "%s: disconnected.mirrorRegistry.mirrors[%d].%s is not a recognized field (valid: %s)" $path $idx $key (join ", " $validMirrorEntryKeys) }}
        {{- end -}}
      {{- end -}}
      {{- if not (index $entry "source") }}
{{ printf "%s: disconnected.mirrorRegistry.mirrors[%d].source is required" $path $idx }}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- $tagMirrorEntries := ($mirrorReg.tagMirrors | default list) -}}
  {{- range $idx, $entry := $tagMirrorEntries -}}
    {{- range $key, $_ := $entry -}}
      {{- if not (has $key $validMirrorEntryKeys) }}
{{ printf "%s: disconnected.mirrorRegistry.tagMirrors[%d].%s is not a recognized field (valid: %s)" $path $idx $key (join ", " $validMirrorEntryKeys) }}
      {{- end -}}
    {{- end -}}
    {{- if not (index $entry "source") }}
{{ printf "%s: disconnected.mirrorRegistry.tagMirrors[%d].source is required" $path $idx }}
    {{- end -}}
  {{- end -}}
  {{- if and (gt (len $tagMirrorEntries) 0) (not $mirrorReg.host) }}
{{ printf "%s: disconnected.mirrorRegistry.host is required when tagMirrors are defined" $path }}
  {{- end -}}
  {{- $caRef := ($mirrorReg.caRef | default dict) -}}
  {{- if not (empty $caRef) -}}
    {{- range $key, $_ := $caRef -}}
      {{- if not (has $key $validCaRefKeys) }}
{{ printf "%s: disconnected.mirrorRegistry.caRef.%s is not a recognized field (valid: %s)" $path $key (join ", " $validCaRefKeys) }}
      {{- end -}}
    {{- end -}}
    {{- if not (index $caRef "name") }}
{{ printf "%s: disconnected.mirrorRegistry.caRef.name is required" $path }}
    {{- end -}}
    {{- if not (index $caRef "key") }}
{{ printf "%s: disconnected.mirrorRegistry.caRef.key is required" $path }}
    {{- end -}}
  {{- end -}}
  {{- $signatureList := list -}}
  {{- if hasKey $disconnected "releaseSignatures" -}}
    {{- if kindIs "slice" $disconnected.releaseSignatures -}}
      {{- $signatureList = $disconnected.releaseSignatures -}}
    {{- else }}
{{ printf "%s: disconnected.releaseSignatures must be a list; set [] for none" $path }}
    {{- end -}}
  {{- end -}}
  {{- range $idx, $entry := $signatureList -}}
    {{- range $key, $_ := $entry -}}
      {{- if not (has $key $validSignatureKeys) }}
{{ printf "%s: disconnected.releaseSignatures[%d].%s is not a recognized field (valid: %s)" $path $idx $key (join ", " $validSignatureKeys) }}
      {{- end -}}
    {{- end -}}
    {{- if not (regexMatch "^sha256:[a-f0-9]{64}$" (toString (index $entry "digest" | default ""))) }}
{{ printf "%s: disconnected.releaseSignatures[%d].digest must be sha256: followed by 64 lowercase hex characters" $path $idx }}
    {{- end -}}
    {{- if not (index $entry "signatures") }}
{{ printf "%s: disconnected.releaseSignatures[%d].signatures needs at least one signature" $path $idx }}
    {{- end -}}
  {{- end -}}
  {{- $catalogs := ($disconnected.catalogs | default list) -}}
  {{- if and (gt (len $catalogs) 0) (not $mirrorReg.host) }}
{{ printf "%s: disconnected.mirrorRegistry.host is required when catalogs are defined" $path }}
  {{- end -}}
  {{- range $idx, $catalog := $catalogs -}}
    {{- range $key, $_ := $catalog -}}
      {{- if not (has $key $validCatalogKeys) }}
{{ printf "%s: disconnected.catalogs[%d].%s is not a recognized field (valid: %s)" $path $idx $key (join ", " $validCatalogKeys) }}
      {{- end -}}
    {{- end -}}
    {{- if not (index $catalog "source") }}
{{ printf "%s: disconnected.catalogs[%d].source is required" $path $idx }}
    {{- end -}}
    {{- if not (index $catalog "imagePath") }}
{{ printf "%s: disconnected.catalogs[%d].imagePath is required" $path $idx }}
    {{- end -}}
    {{- if not (index $catalog "tag") }}
{{ printf "%s: disconnected.catalogs[%d].tag is required" $path $idx }}
    {{- end -}}
  {{- end -}}
  {{- include "autoshift.validate-os-images" (dict "path" (printf "%s: disconnected.osImages" $path) "images" ($disconnected.osImages | default list)) -}}
{{- end -}}

{{/*
Validate workloadPartitioning config block.
Called with dict "path" (string prefix for errors) "config" (the workloadPartitioning dict).
Returns newline-separated error strings (empty string = no errors).
*/}}
{{- define "autoshift.validate-workload-partitioning" -}}
  {{- $path := .path -}}
  {{- $wp := .config -}}
  {{- $validWpKeys := list "performanceProfile" "reservedCpus" "isolatedCpus" "nodeSelector" "machineConfigPoolSelector" "numaTopology" "realTimeKernel" "globallyDisableIrqLoadBalancing" "hugepages" -}}
  {{- $validWpHugepagesKeys := list "defaultSize" "pages" -}}
  {{- $validWpPageKeys := list "size" "count" "node" -}}
  {{- $validNumaTopologies := list "single-numa-node" "best-effort" "restricted" -}}
  {{- range $key, $_ := $wp -}}
    {{- if not (has $key $validWpKeys) }}
{{ printf "%s: workloadPartitioning.%s is not a recognized field (valid: %s)" $path $key (join ", " $validWpKeys) }}
    {{- end -}}
  {{- end -}}
  {{- /* Full mode (performanceProfile) and simple mode (the other keys) are exclusive within one
         block. rendered-config deep-merges blocks, so a cluster may still set performanceProfile
         under a clusterset that uses simple mode; the policy lets performanceProfile win there. */ -}}
  {{- if hasKey $wp "performanceProfile" -}}
    {{- $pp := index $wp "performanceProfile" -}}
    {{- range $key := (list "reservedCpus" "isolatedCpus" "nodeSelector" "machineConfigPoolSelector" "numaTopology" "realTimeKernel" "globallyDisableIrqLoadBalancing" "hugepages") -}}
      {{- if hasKey $wp $key }}
{{ printf "%s: workloadPartitioning.%s cannot be combined with workloadPartitioning.performanceProfile; use one mode" $path $key }}
      {{- end -}}
    {{- end -}}
    {{- if not (kindIs "map" $pp) }}
{{ printf "%s: workloadPartitioning.performanceProfile must be a map with a spec" $path }}
    {{- else -}}
      {{- range $key, $_ := $pp -}}
        {{- if eq $key "name" }}
{{ printf "%s: workloadPartitioning.performanceProfile.name is not supported; the profile is always named workload-partitioning" $path }}
        {{- else if not (has $key (list "spec" "annotations")) }}
{{ printf "%s: workloadPartitioning.performanceProfile.%s is not a recognized field (valid: spec, annotations)" $path $key }}
        {{- end -}}
      {{- end -}}
      {{- $ppSpec := index $pp "spec" -}}
      {{- if not (kindIs "map" $ppSpec) }}
{{ printf "%s: workloadPartitioning.performanceProfile.spec is required and must be a map" $path }}
      {{- else -}}
        {{- if not (and (dig "cpu" "reserved" "" $ppSpec) (dig "cpu" "isolated" "" $ppSpec)) }}
{{ printf "%s: workloadPartitioning.performanceProfile.spec.cpu.reserved and .isolated are required" $path }}
        {{- end -}}
        {{- if not (dig "nodeSelector" dict $ppSpec) }}
{{ printf "%s: workloadPartitioning.performanceProfile.spec.nodeSelector is required" $path }}
        {{- end -}}
      {{- end -}}
    {{- end -}}
  {{- else -}}
  {{- if and (index $wp "reservedCpus") (not (index $wp "isolatedCpus")) }}
{{ printf "%s: workloadPartitioning.isolatedCpus is required when reservedCpus is set" $path }}
  {{- end -}}
  {{- if and (index $wp "isolatedCpus") (not (index $wp "reservedCpus")) }}
{{ printf "%s: workloadPartitioning.reservedCpus is required when isolatedCpus is set" $path }}
  {{- end -}}
  {{- end -}}
  {{- $wpNuma := (index $wp "numaTopology" | default "") -}}
  {{- if and (not (empty $wpNuma)) (not (has (toString $wpNuma) $validNumaTopologies)) }}
{{ printf "%s: workloadPartitioning.numaTopology must be one of: %s (got: %s)" $path (join ", " $validNumaTopologies) $wpNuma }}
  {{- end -}}
  {{- $wpHugepages := (index $wp "hugepages" | default dict) -}}
  {{- if not (empty $wpHugepages) -}}
    {{- range $key, $_ := $wpHugepages -}}
      {{- if not (has $key $validWpHugepagesKeys) }}
{{ printf "%s: workloadPartitioning.hugepages.%s is not a recognized field (valid: %s)" $path $key (join ", " $validWpHugepagesKeys) }}
      {{- end -}}
    {{- end -}}
    {{- range $idx, $page := ($wpHugepages.pages | default list) -}}
      {{- range $key, $_ := $page -}}
        {{- if not (has $key $validWpPageKeys) }}
{{ printf "%s: workloadPartitioning.hugepages.pages[%d].%s is not a recognized field (valid: %s)" $path $idx $key (join ", " $validWpPageKeys) }}
        {{- end -}}
      {{- end -}}
      {{- if not (index $page "size") }}
{{ printf "%s: workloadPartitioning.hugepages.pages[%d].size is required" $path $idx }}
      {{- end -}}
      {{- if not (index $page "count") }}
{{ printf "%s: workloadPartitioning.hugepages.pages[%d].count is required" $path $idx }}
      {{- end -}}
    {{- end -}}
  {{- end -}}
{{- end -}}

{{/*
Validate cluster-install config for clusters with createCluster: 'true'.
Runs at Helm render time to catch config errors before they reach ACM.
Collects all errors and reports them together.
*/}}
{{- define "autoshift.validate-cluster-install" -}}

{{/* ===== Valid key lists — add new fields here ===== */}}
{{- $validCiKeys := list "createCluster" "platform" "baseDomain" "openshiftVersion" "cpuArch" "clusterImageSet" "openshiftChannel" "controlPlaneAgents" "workerAgents" "apiVip" "ingressVip" "mastersSchedulable" "cpuPartitioning" "imageType" "fips" "installAttemptsLimit" "pullSecretRef" "bmcCredentialRef" "bmcEndpoint" "hostnameFormat" "secretSourceNamespace" "sshPublicKey" "sshPublicKeyRef" "ntpSources" "klusterletAddons" "diskPartitions" "extraManifests" }}
{{- $validHostKeys := list "role" "hostname" "bmcIP" "bmcPrefix" "bmcEndpoint" "bmcCredentialRef" "bootMACAddress" "primaryMac" "rootDeviceHints" "interfaces" "networking" }}
{{- $validNetworkingKeys := list "clusterNetwork" "machineNetwork" "serviceNetwork" "interfaces" "routes" "dns" "ovsBridges" "ovnMappings" "nodeSelector" "brEx" }}
{{- $validInterfaceKeys := list "type" "name" "state" "mode" "mtu" "mac" "miimon" "ports" "ipv4" "ipv6" "id" "base" "ethtool" "stp" "mcastSnooping" "options" "promiscuous" }}
{{- $validRouteKeys := list "destination" "gateway" "interface" "metric" "tableId" }}
{{- $validSshRefKeys := list "name" "key" "namespace" }}
{{- $validAwsKeys := list "region" "credentialRef" "sshPrivateKeyRef" "sshPublicKey" "sshKeyRef" "fips" "networkType" "zones" "controlPlane" "workers" }}
{{- $validAwsCpKeys := list "instanceType" "rootVolume" }}
{{- $validAwsWorkerKeys := list "replicas" "instanceType" "rootVolume" }}
{{- $validAwsVolumeKeys := list "iops" "size" "type" }}
{{- $validVsphereKeys := list "credentialRef" "certificatesRef" "sshKeyRef" "sshPublicKey" "fips" "networkType" "apiVIPs" "ingressVIPs" "vcenter" "failureDomains" "controlPlane" "workers" "hosts" }}
{{- $validVcenterKeys := list "server" "port" "datacenters" }}
{{- $validFailureDomainKeys := list "name" "region" "zone" "server" "topology" }}
{{- $validFdTopologyKeys := list "computeCluster" "datacenter" "datastore" "networks" "resourcePool" "folder" }}
{{- $validVsphereNodeKeys := list "replicas" "coresPerSocket" "cpus" "memoryMB" "osDisk" }}
{{- $validVsphereHostKeys := list "role" "failureDomain" "networkDevice" }}
{{- $validNetworkDeviceKeys := list "gateway" "ipAddrs" "nameservers" }}

{{- range $clusterName, $cluster := ($.Values.clusters | default dict) }}
  {{- $ci := (dig "config" "clusterInstall" dict $cluster) }}
  {{- if eq (toString ($ci.createCluster | default "")) "true" }}
    {{- $networking := (dig "config" "networking" dict $cluster) }}
    {{- $hosts := (dig "config" "hosts" dict $cluster) }}
    {{- $errors := list }}
    {{- $path := (printf "cluster %s" $clusterName) }}

    {{/* Validate platform */}}
    {{- $validPlatforms := list "baremetal" "aws" "vmware" }}
    {{- $platform := ($ci.platform | default "baremetal" | toString) }}
    {{- if not (has $platform $validPlatforms) }}
      {{- $errors = append $errors (printf "%s: clusterInstall.platform must be one of: %s (got: %s)" $path (join ", " $validPlatforms) $platform) }}
    {{- end }}

    {{/* Validate imageType (bare metal InfraEnv) */}}
    {{- $validImageTypes := list "full-iso" "minimal-iso" }}
    {{- $imageType := ($ci.imageType | default "" | toString) }}
    {{- if and $imageType (not (has $imageType $validImageTypes)) }}
      {{- $errors = append $errors (printf "%s: clusterInstall.imageType must be one of: %s (got: %s)" $path (join ", " $validImageTypes) $imageType) }}
    {{- end }}

    {{/* ===== Validate unexpected keys (only sections this policy owns) ===== */}}
    {{- range $key, $_ := $ci }}
      {{- if not (has $key $validCiKeys) }}
        {{- $errors = append $errors (printf "%s: clusterInstall.%s is not a recognized field (valid: %s)" $path $key (join ", " $validCiKeys)) }}
      {{- end }}
    {{- end }}
    {{- range $key, $_ := $networking }}
      {{- if not (has $key $validNetworkingKeys) }}
        {{- $errors = append $errors (printf "%s: networking.%s is not a recognized field (valid: %s)" $path $key (join ", " $validNetworkingKeys)) }}
      {{- end }}
    {{- end }}
    {{- range $hostname, $host := $hosts }}
      {{- range $key, $_ := $host }}
        {{- if not (has $key $validHostKeys) }}
          {{- $errors = append $errors (printf "%s host %s: %s is not a recognized field (valid: %s)" $path $hostname $key (join ", " $validHostKeys)) }}
        {{- end }}
      {{- end }}
      {{- if hasKey $host "hostname" }}
        {{- $hn := (toString $host.hostname) }}
        {{- if or (gt (len $hn) 253) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$" $hn)) }}
          {{- $errors = append $errors (printf "%s host %s: hostname must be a lowercase DNS name, such as master-0 or master-0.example.com" $path $hostname) }}
        {{- end }}
      {{- end }}
    {{- end }}
    {{- if hasKey $ci "hostnameFormat" }}
      {{- if not (has (toString $ci.hostnameFormat) (list "fqdn" "short")) }}
        {{- $errors = append $errors (printf "%s: clusterInstall.hostnameFormat must be fqdn or short" $path) }}
      {{- end }}
    {{- end }}

    {{/* The installation documentation describes adding one partition, at /var or a subdirectory
         of it. Ignition itself allows arbitrary partitioning. The NIST moderate profile needs five
         partitions to pass every partition-for-var-log rule, so allowMultiple opens that up.
         A mountPath outside /var is not described anywhere and stays an error. */}}
    {{- $dpParts := (dig "config" "clusterInstall" "diskPartitions" "partitions" (list) $cluster) }}
    {{- $dpAck := (dig "config" "clusterInstall" "diskPartitions" "allowMultiple" false $cluster) }}
    {{- if and (gt (len $dpParts) 1) (not $dpAck) }}
      {{- $errors = append $errors (printf "%s: clusterInstall.diskPartitions.partitions has %d entries, the installation documentation describes adding a single partition at /var or a subdirectory of it. The NIST moderate profile needs five to pass every partition-for-var-log rule; set clusterInstall.diskPartitions.allowMultiple: true to create more than one" $path (len $dpParts)) }}
    {{- end }}
    {{- range $idx, $part := $dpParts }}
      {{- $mp := (dig "mountPath" "" $part) }}
      {{- if and $mp (not (or (eq $mp "/var") (hasPrefix "/var/" $mp))) }}
        {{- $errors = append $errors (printf "%s: clusterInstall.diskPartitions.partitions[%d].mountPath is %s; the installation documentation covers /var or a subdirectory of /var" $path $idx $mp) }}
      {{- end }}
    {{- end }}

    {{/* startMiB caps the root filesystem, which grows only up to the first partition. Container
         images live in /var/lib/containers and stay on root unless /var is a partition of its own,
         so a low startMiB starves root and kubelet reports DiskPressure before the install
         finishes: cluster operators never get pods and the install times out. */}}
    {{- if $dpParts }}
      {{- $hasVar := false }}
      {{- $minStart := 0 }}
      {{- range $part := $dpParts }}
        {{- if eq (dig "mountPath" "" $part) "/var" }}
          {{- $hasVar = true }}
        {{- end }}
        {{- $s := (dig "startMiB" 0 $part) | int }}
        {{- if and (gt $s 0) (or (eq $minStart 0) (lt $s $minStart)) }}
          {{- $minStart = $s }}
        {{- end }}
      {{- end }}
      {{- if and (not $hasVar) (gt $minStart 0) (lt $minStart 51200) }}
        {{- $errors = append $errors (printf "%s: clusterInstall.diskPartitions has no partition mounting /var and its lowest startMiB is %dMiB, which caps the root filesystem at about that size. Container images stay on root without a separate /var, so the node fills up and kubelet reports DiskPressure before the install completes. Add a /var partition with sizeMiB 0 as the last entry, or raise startMiB above 51200" $path $minStart) }}
      {{- end }}
    {{- end }}

    {{/* diskPartitions.device must be the disk the install actually lands on. rootDeviceHints is
         per host and chooses that disk; the partition MachineConfig is per role and carries one
         device path, so a disagreement silently partitions the wrong disk. Only deviceName can be
         compared here: size and hardware hints are resolved by Ironic at provision time.

         An absent device is the more dangerous case, because nothing downstream defaults it. The
         manifests emit the field unconditionally, so the template resolver writes the literal
         <no value> into the Ignition config and the node fails its first boot rather than failing
         here. */}}
    {{- $dp := (dig "config" "clusterInstall" "diskPartitions" dict $cluster) }}
    {{- $dpDevice := (dig "device" "" $dp) }}
    {{- if and $dpParts (not $dpDevice) }}
      {{- $errors = append $errors (printf "%s: clusterInstall.diskPartitions.partitions is set but clusterInstall.diskPartitions.device is empty; the partition MachineConfig carries a single device path and an empty one reaches Ignition as <no value>, failing the node on first boot. Set it to the install disk, preferring a /dev/disk/by-id/ path because device names move between boots" $path) }}
    {{- end }}
    {{- if $dpDevice }}
      {{- range $hostname, $host := $hosts }}
        {{- $hint := (dig "rootDeviceHints" "deviceName" "" $host) }}
        {{- if and $hint (ne $hint $dpDevice) }}
          {{- $errors = append $errors (printf "%s host %s: rootDeviceHints.deviceName is %s but clusterInstall.diskPartitions.device is %s; the partition would be created on a different disk from the one the OS installs to" $path $hostname $hint $dpDevice) }}
        {{- end }}
      {{- end }}
    {{- end }}

    {{/* extraManifests become keys of an install ConfigMap, so each key must be a valid ConfigMap
         key. The autoshift- prefix is reserved: on AWS and VMware the partition MachineConfigs
         share that ConfigMap. The installer applies each value as an object, so it needs the
         fields every object has. */}}
    {{- $extraManifests := (dig "config" "clusterInstall" "extraManifests" dict $cluster) }}
    {{- if not (kindIs "map" $extraManifests) }}
      {{- $errors = append $errors (printf "%s: clusterInstall.extraManifests must be a map of file name to manifest" $path) }}
    {{- else }}
      {{- range $emKey, $emObj := $extraManifests }}
        {{- $emPath := (printf "%s: clusterInstall.extraManifests.%s" $path $emKey) }}
        {{- if not (regexMatch "^[-._a-zA-Z0-9]+$" $emKey) }}
          {{- $errors = append $errors (printf "%s: the key becomes a ConfigMap key and may contain only letters, digits, '-', '_' and '.'" $emPath) }}
        {{- end }}
        {{- if hasPrefix "autoshift-" $emKey }}
          {{- $errors = append $errors (printf "%s: keys starting with autoshift- are reserved for manifests AutoShift generates" $emPath) }}
        {{- end }}
        {{- if not (kindIs "map" $emObj) }}
          {{- $errors = append $errors (printf "%s: the value must be a Kubernetes object" $emPath) }}
        {{- else if not (and (dig "apiVersion" "" $emObj) (dig "kind" "" $emObj) (dig "metadata" "name" "" $emObj)) }}
          {{- $errors = append $errors (printf "%s: the manifest needs apiVersion, kind and metadata.name" $emPath) }}
        {{- end }}
      {{- end }}
    {{- end }}

    {{/* Validate acm.provisioning.osImages, the canonical path */}}
    {{- $acmOsImages := (dig "config" "acm" "provisioning" "osImages" (list) $cluster) }}
    {{- if $acmOsImages }}
      {{- $acmErrStr := (include "autoshift.validate-os-images" (dict "path" (printf "%s: acm.provisioning.osImages" $path) "images" $acmOsImages)) | trim }}
      {{- if $acmErrStr }}
        {{- range splitList "\n" $acmErrStr }}
          {{- $errors = append $errors . }}
        {{- end }}
      {{- end }}
    {{- end }}

    {{/* Validate acm.provisioning.annotations and acm.provisioning.assistedServiceConfig */}}
    {{- $acmProvisioning := (dig "config" "acm" "provisioning" (dict) $cluster) | default dict }}
    {{- $acmMapsErrStr := (include "autoshift.validate-acm-provisioning-maps" (dict "path" $path "provisioning" $acmProvisioning)) | trim }}
    {{- if $acmMapsErrStr }}
      {{- range splitList "\n" $acmMapsErrStr }}
        {{- $errors = append $errors . }}
      {{- end }}
    {{- end }}

    {{/* Validate disconnected config via shared template */}}
    {{- $disconnected := (dig "config" "disconnected" dict $cluster) }}
    {{- if not (empty $disconnected) }}
      {{- $dcErrorStr := (include "autoshift.validate-disconnected" (dict "path" $path "config" $disconnected)) | trim }}
      {{- if $dcErrorStr }}
        {{- range splitList "\n" $dcErrorStr }}
          {{- $errors = append $errors . }}
        {{- end }}
      {{- end }}
    {{- end }}

    {{/* Required clusterInstall fields */}}
    {{/* baseDomain is optional — when empty it inherits the hub's base domain (DNS baseDomain minus the hub cluster-name label) */}}
    {{- if not $ci.openshiftVersion }}
      {{- if not $ci.clusterImageSet }}
        {{- $errors = append $errors (printf "%s: clusterInstall.openshiftVersion or clusterImageSet is required" $path) }}
      {{- end }}
    {{- end }}
    {{- if and (eq $platform "baremetal") (not (or $ci.sshPublicKey $ci.sshPublicKeyRef)) }}
      {{- $errors = append $errors (printf "%s: clusterInstall.sshPublicKey or sshPublicKeyRef is required" $path) }}
    {{- end }}

    {{/* Required secret references */}}
    {{- if not $ci.pullSecretRef }}
      {{- $errors = append $errors (printf "%s: clusterInstall.pullSecretRef is required" $path) }}
    {{- end }}

    {{/* ===== AWS-specific validations ===== */}}
    {{- if eq $platform "aws" }}
    {{- $aws := (dig "config" "aws" dict $cluster) }}
    {{- if empty $aws }}
      {{- $errors = append $errors (printf "%s: config.aws is required for platform 'aws'" $path) }}
    {{- else }}
      {{- if not $aws.region }}
        {{- $errors = append $errors (printf "%s: aws.region is required" $path) }}
      {{- end }}
      {{- if not $aws.credentialRef }}
        {{- $errors = append $errors (printf "%s: aws.credentialRef is required" $path) }}
      {{- end }}
      {{- if not $aws.sshPrivateKeyRef }}
        {{- $errors = append $errors (printf "%s: aws.sshPrivateKeyRef is required" $path) }}
      {{- end }}
      {{- if hasKey $aws "zones" }}
        {{- if not (kindIs "slice" $aws.zones) }}
          {{- $errors = append $errors (printf "%s: aws.zones must be a list" $path) }}
        {{- else }}
          {{- range $z := $aws.zones }}
            {{- if not (hasPrefix (printf "%v" $aws.region) (printf "%v" $z)) }}
              {{- $errors = append $errors (printf "%s: aws.zones entry '%v' is not in region '%v'" $path $z $aws.region) }}
            {{- end }}
          {{- end }}
        {{- end }}
      {{- end }}
      {{- range $key, $_ := $aws }}
        {{- if not (has $key $validAwsKeys) }}
          {{- $errors = append $errors (printf "%s: aws.%s is not a recognized field (valid: %s)" $path $key (join ", " $validAwsKeys)) }}
        {{- end }}
      {{- end }}
    {{- end }}
    {{- end }}

    {{/* ===== vSphere-specific validations ===== */}}
    {{- if eq $platform "vmware" }}
    {{- $vsphere := (dig "config" "vsphere" dict $cluster) }}
    {{- if empty $vsphere }}
      {{- $errors = append $errors (printf "%s: config.vsphere is required for platform 'vmware'" $path) }}
    {{- else }}
      {{- range $key, $_ := $vsphere }}
        {{- if not (has $key $validVsphereKeys) }}
          {{- $errors = append $errors (printf "%s: vsphere.%s is not a recognized field (valid: %s)" $path $key (join ", " $validVsphereKeys)) }}
        {{- end }}
      {{- end }}
      {{- if not $vsphere.credentialRef }}
        {{- $errors = append $errors (printf "%s: vsphere.credentialRef is required" $path) }}
      {{- end }}
      {{- if and (not $vsphere.sshPublicKey) (empty ($vsphere.sshKeyRef | default dict)) }}
        {{- $errors = append $errors (printf "%s: vsphere.sshPublicKey or vsphere.sshKeyRef is required" $path) }}
      {{- end }}

      {{/* Secret-ref sub-keys */}}
      {{- range $refField := (list "certificatesRef" "sshKeyRef") }}
        {{- $ref := (index $vsphere $refField | default dict) }}
        {{- if not (empty $ref) }}
          {{- range $key, $_ := $ref }}
            {{- if not (has $key $validSshRefKeys) }}
              {{- $errors = append $errors (printf "%s: vsphere.%s.%s is not a recognized field (valid: %s)" $path $refField $key (join ", " $validSshRefKeys)) }}
            {{- end }}
          {{- end }}
          {{- if not (index $ref "name") }}
            {{- $errors = append $errors (printf "%s: vsphere.%s.name is required" $path $refField) }}
          {{- end }}
        {{- end }}
      {{- end }}

      {{/* vCenter */}}
      {{- $vcenter := ($vsphere.vcenter | default dict) }}
      {{- if empty $vcenter }}
        {{- $errors = append $errors (printf "%s: vsphere.vcenter is required" $path) }}
      {{- else }}
        {{- range $key, $_ := $vcenter }}
          {{- if not (has $key $validVcenterKeys) }}
            {{- $errors = append $errors (printf "%s: vsphere.vcenter.%s is not a recognized field (valid: %s)" $path $key (join ", " $validVcenterKeys)) }}
          {{- end }}
        {{- end }}
        {{- if not $vcenter.server }}
          {{- $errors = append $errors (printf "%s: vsphere.vcenter.server is required" $path) }}
        {{- end }}
        {{- if empty ($vcenter.datacenters | default list) }}
          {{- $errors = append $errors (printf "%s: vsphere.vcenter.datacenters is required (at least one)" $path) }}
        {{- end }}
      {{- end }}

      {{/* Virtual IPs */}}
      {{- if empty ($vsphere.apiVIPs | default list) }}
        {{- $errors = append $errors (printf "%s: vsphere.apiVIPs is required (at least one)" $path) }}
      {{- end }}
      {{- if empty ($vsphere.ingressVIPs | default list) }}
        {{- $errors = append $errors (printf "%s: vsphere.ingressVIPs is required (at least one)" $path) }}
      {{- end }}

      {{/* Failure domains */}}
      {{- $fds := ($vsphere.failureDomains | default list) }}
      {{- if empty $fds }}
        {{- $errors = append $errors (printf "%s: vsphere.failureDomains is required (at least one)" $path) }}
      {{- else }}
        {{- range $idx, $fd := $fds }}
          {{- range $key, $_ := $fd }}
            {{- if not (has $key $validFailureDomainKeys) }}
              {{- $errors = append $errors (printf "%s: vsphere.failureDomains[%d].%s is not a recognized field (valid: %s)" $path $idx $key (join ", " $validFailureDomainKeys)) }}
            {{- end }}
          {{- end }}
          {{- if not (index $fd "name") }}
            {{- $errors = append $errors (printf "%s: vsphere.failureDomains[%d].name is required" $path $idx) }}
          {{- end }}
          {{- if not (index $fd "region") }}
            {{- $errors = append $errors (printf "%s: vsphere.failureDomains[%d].region is required" $path $idx) }}
          {{- end }}
          {{- if not (index $fd "zone") }}
            {{- $errors = append $errors (printf "%s: vsphere.failureDomains[%d].zone is required" $path $idx) }}
          {{- end }}
          {{- $topo := (index $fd "topology" | default dict) }}
          {{- if empty $topo }}
            {{- $errors = append $errors (printf "%s: vsphere.failureDomains[%d].topology is required" $path $idx) }}
          {{- else }}
            {{- range $key, $_ := $topo }}
              {{- if not (has $key $validFdTopologyKeys) }}
                {{- $errors = append $errors (printf "%s: vsphere.failureDomains[%d].topology.%s is not a recognized field (valid: %s)" $path $idx $key (join ", " $validFdTopologyKeys)) }}
              {{- end }}
            {{- end }}
            {{- if not (index $topo "computeCluster") }}
              {{- $errors = append $errors (printf "%s: vsphere.failureDomains[%d].topology.computeCluster is required" $path $idx) }}
            {{- end }}
            {{- if not (index $topo "datacenter") }}
              {{- $errors = append $errors (printf "%s: vsphere.failureDomains[%d].topology.datacenter is required" $path $idx) }}
            {{- end }}
            {{- if not (index $topo "datastore") }}
              {{- $errors = append $errors (printf "%s: vsphere.failureDomains[%d].topology.datastore is required" $path $idx) }}
            {{- end }}
            {{- if empty (index $topo "networks" | default list) }}
              {{- $errors = append $errors (printf "%s: vsphere.failureDomains[%d].topology.networks is required (at least one)" $path $idx) }}
            {{- end }}
          {{- end }}
        {{- end }}
      {{- end }}

      {{/* Control plane / worker node sizing keys */}}
      {{- range $section := (list "controlPlane" "workers") }}
        {{- $node := (index $vsphere $section | default dict) }}
        {{- range $key, $_ := $node }}
          {{- if not (has $key $validVsphereNodeKeys) }}
            {{- $errors = append $errors (printf "%s: vsphere.%s.%s is not a recognized field (valid: %s)" $path $section $key (join ", " $validVsphereNodeKeys)) }}
          {{- end }}
        {{- end }}
      {{- end }}

      {{/* Static-IP hosts (optional — omit for DHCP). When present, install-config
           requires exactly one bootstrap + one host per control-plane + one per
           compute node, each with a complete networkDevice. */}}
      {{- $vsphereHosts := ($vsphere.hosts | default list) }}
      {{- $validVsphereRoles := list "bootstrap" "control-plane" "compute" }}
      {{- range $idx, $h := $vsphereHosts }}
        {{- range $key, $_ := $h }}
          {{- if not (has $key $validVsphereHostKeys) }}
            {{- $errors = append $errors (printf "%s: vsphere.hosts[%d].%s is not a recognized field (valid: %s)" $path $idx $key (join ", " $validVsphereHostKeys)) }}
          {{- end }}
        {{- end }}
        {{- $role := ($h.role | default "" | toString) }}
        {{- if not $role }}
          {{- $errors = append $errors (printf "%s: vsphere.hosts[%d].role is required (bootstrap, control-plane, compute)" $path $idx) }}
        {{- else if not (has $role $validVsphereRoles) }}
          {{- $errors = append $errors (printf "%s: vsphere.hosts[%d].role must be one of: bootstrap, control-plane, compute (got: %s)" $path $idx $role) }}
        {{- end }}
        {{- $nd := (index $h "networkDevice" | default dict) }}
        {{- if empty $nd }}
          {{- $errors = append $errors (printf "%s: vsphere.hosts[%d].networkDevice is required for static-IP hosts" $path $idx) }}
        {{- else }}
          {{- range $key, $_ := $nd }}
            {{- if not (has $key $validNetworkDeviceKeys) }}
              {{- $errors = append $errors (printf "%s: vsphere.hosts[%d].networkDevice.%s is not a recognized field (valid: %s)" $path $idx $key (join ", " $validNetworkDeviceKeys)) }}
            {{- end }}
          {{- end }}
          {{- if empty (index $nd "ipAddrs" | default list) }}
            {{- $errors = append $errors (printf "%s: vsphere.hosts[%d].networkDevice.ipAddrs is required (at least one)" $path $idx) }}
          {{- end }}
          {{- if not (index $nd "gateway") }}
            {{- $errors = append $errors (printf "%s: vsphere.hosts[%d].networkDevice.gateway is required" $path $idx) }}
          {{- end }}
          {{- if empty (index $nd "nameservers" | default list) }}
            {{- $errors = append $errors (printf "%s: vsphere.hosts[%d].networkDevice.nameservers is required (at least one)" $path $idx) }}
          {{- end }}
        {{- end }}
      {{- end }}

      {{/* Host count must match topology: 1 bootstrap + control-plane + compute */}}
      {{- if gt (len $vsphereHosts) 0 }}
        {{- $cpReplicas := (index ($vsphere.controlPlane | default dict) "replicas" | default 3 | int) }}
        {{- $wkReplicas := (index ($vsphere.workers | default dict) "replicas" | default 3 | int) }}
        {{- $expectedHosts := (add 1 $cpReplicas $wkReplicas | int) }}
        {{- if ne (len $vsphereHosts) $expectedHosts }}
          {{- $errors = append $errors (printf "%s: vsphere.hosts has %d entries but static-IP installs require exactly %d (1 bootstrap + %d control-plane + %d compute)" $path (len $vsphereHosts) $expectedHosts $cpReplicas $wkReplicas) }}
        {{- end }}
        {{- $bootstrapCount := 0 }}
        {{- range $_, $h := $vsphereHosts }}
          {{- if eq ($h.role | default "" | toString) "bootstrap" }}
            {{- $bootstrapCount = add $bootstrapCount 1 | int }}
          {{- end }}
        {{- end }}
        {{- if ne $bootstrapCount 1 }}
          {{- $errors = append $errors (printf "%s: vsphere.hosts must contain exactly 1 host with role 'bootstrap' (got: %d)" $path $bootstrapCount) }}
        {{- end }}
      {{- end }}

      {{/* Networking required for vSphere IPI */}}
      {{- if empty $networking }}
        {{- $errors = append $errors (printf "%s: config.networking is required" $path) }}
      {{- else }}
        {{- if not (dig "clusterNetwork" "cidr" "" $networking) }}
          {{- $errors = append $errors (printf "%s: networking.clusterNetwork.cidr is required" $path) }}
        {{- end }}
        {{- if not (dig "machineNetwork" "cidr" "" $networking) }}
          {{- $errors = append $errors (printf "%s: networking.machineNetwork.cidr is required" $path) }}
        {{- end }}
        {{- if not $networking.serviceNetwork }}
          {{- $errors = append $errors (printf "%s: networking.serviceNetwork is required" $path) }}
        {{- end }}
      {{- end }}
    {{- end }}
    {{- end }}{{/* end vmware-specific validations */}}

    {{/* ===== Baremetal-specific validations ===== */}}
    {{- if eq $platform "baremetal" }}
    {{- if not $ci.bmcCredentialRef }}
      {{- $errors = append $errors (printf "%s: clusterInstall.bmcCredentialRef is required (default BMC credential secret name)" $path) }}
    {{- end }}

    {{/* Multi-node requires VIPs */}}
    {{- $cpCount := ($ci.controlPlaneAgents | default 3 | int) }}
    {{- if gt $cpCount 1 }}
      {{- if not $ci.apiVip }}
        {{- $errors = append $errors (printf "%s: clusterInstall.apiVip is required for multi-node clusters" $path) }}
      {{- end }}
      {{- if not $ci.ingressVip }}
        {{- $errors = append $errors (printf "%s: clusterInstall.ingressVip is required for multi-node clusters" $path) }}
      {{- end }}
    {{- end }}

    {{/* Required networking fields */}}
    {{- if empty $networking }}
      {{- $errors = append $errors (printf "%s: config.networking is required" $path) }}
    {{- else }}
      {{- if not (dig "clusterNetwork" "cidr" "" $networking) }}
        {{- $errors = append $errors (printf "%s: networking.clusterNetwork.cidr is required" $path) }}
      {{- end }}
      {{- if not (dig "machineNetwork" "cidr" "" $networking) }}
        {{- $errors = append $errors (printf "%s: networking.machineNetwork.cidr is required" $path) }}
      {{- end }}
      {{- if not $networking.serviceNetwork }}
        {{- $errors = append $errors (printf "%s: networking.serviceNetwork is required" $path) }}
      {{- end }}
    {{- end }}

    {{- $netInterfaces := (dig "interfaces" dict $networking) }}

    {{/* Validate host count matches topology */}}
    {{- if empty $hosts }}
      {{- $errors = append $errors (printf "%s: config.hosts is required (at least one host)" $path) }}
    {{- else }}
      {{- $hostCount := (len (keys $hosts)) }}
      {{- if lt $hostCount $cpCount }}
        {{- $errors = append $errors (printf "%s: %d hosts defined but controlPlaneAgents requires at least %d" $path $hostCount $cpCount) }}
      {{- end }}
      {{- $workerAgents := ($ci.workerAgents | default 0 | int) }}
      {{- if and (gt $workerAgents 0) (lt $hostCount (add $cpCount $workerAgents | int)) }}
        {{- $errors = append $errors (printf "%s: %d hosts defined but %d required (%d control plane + %d workers)" $path $hostCount (add $cpCount $workerAgents | int) $cpCount $workerAgents) }}
      {{- end }}
      {{- if and (eq $cpCount 1) (gt $hostCount 1) }}
        {{- $errors = append $errors (printf "%s: SNO (controlPlaneAgents: 1) must have exactly 1 host, got %d" $path $hostCount) }}
      {{- end }}
    {{- end }}

    {{/* Valid modes */}}
    {{- $validIpv4 := list "disabled" "dhcp" "static" }}
    {{- $validIpv6 := list "disabled" "dhcp" "autoconf" "static" }}
    {{- $validTypes := list "bond" "vlan" "ethernet" "linux-bridge" "mac-vlan" }}

    {{/* Build map of interface names for VLAN base validation */}}
    {{- $ifaceNames := dict }}
    {{- range $ifaceId, $iface := $netInterfaces }}
      {{- if $iface.name }}
        {{- $_ := set $ifaceNames $iface.name $ifaceId }}
      {{- end }}
    {{- end }}

    {{/* Validate interface keys */}}
    {{- range $ifaceId, $iface := $netInterfaces }}
      {{- range $key, $_ := $iface }}
        {{- if not (has $key $validInterfaceKeys) }}
          {{- $errors = append $errors (printf "%s interface %s: %s is not a recognized field (valid: %s)" $path $ifaceId $key (join ", " $validInterfaceKeys)) }}
        {{- end }}
      {{- end }}
    {{- end }}

    {{/* Validate route keys */}}
    {{- range $routeId, $route := (dig "routes" dict $networking) }}
      {{- range $key, $_ := $route }}
        {{- if not (has $key $validRouteKeys) }}
          {{- $errors = append $errors (printf "%s route %s: %s is not a recognized field (valid: %s)" $path $routeId $key (join ", " $validRouteKeys)) }}
        {{- end }}
      {{- end }}
    {{- end }}

    {{/* Validate sshPublicKeyRef keys */}}
    {{- if not (empty ($ci.sshPublicKeyRef | default dict)) }}
      {{- range $key, $_ := $ci.sshPublicKeyRef }}
        {{- if not (has $key $validSshRefKeys) }}
          {{- $errors = append $errors (printf "%s: clusterInstall.sshPublicKeyRef.%s is not a recognized field (valid: %s)" $path $key (join ", " $validSshRefKeys)) }}
        {{- end }}
      {{- end }}
    {{- end }}

    {{/* Validate each interface */}}
    {{- range $ifaceId, $iface := $netInterfaces }}
      {{- if not $iface.type }}
        {{- $errors = append $errors (printf "%s interface %s: type is required (bond, vlan, ethernet, linux-bridge, mac-vlan)" $path $ifaceId) }}
      {{- else if not (has (toString $iface.type) $validTypes) }}
        {{- $errors = append $errors (printf "%s interface %s: type must be one of: bond, vlan, ethernet, linux-bridge, mac-vlan (got: %s)" $path $ifaceId $iface.type) }}
      {{- end }}
      {{- if not $iface.name }}
        {{- $errors = append $errors (printf "%s interface %s: name is required" $path $ifaceId) }}
      {{- end }}

      {{/* Validate ipv4 mode */}}
      {{- $ipv4Mode := ($iface.ipv4 | default "disabled" | toString) }}
      {{- if not (has $ipv4Mode $validIpv4) }}
        {{- $errors = append $errors (printf "%s interface %s: ipv4 must be one of: disabled, dhcp, static (got: %s)" $path $ifaceId $ipv4Mode) }}
      {{- end }}

      {{/* Validate ipv6 mode */}}
      {{- $ipv6Mode := ($iface.ipv6 | default "disabled" | toString) }}
      {{- if not (has $ipv6Mode $validIpv6) }}
        {{- $errors = append $errors (printf "%s interface %s: ipv6 must be one of: disabled, dhcp, autoconf, static (got: %s)" $path $ifaceId $ipv6Mode) }}
      {{- end }}

      {{/* Bond-specific validation */}}
      {{- if eq (toString ($iface.type | default "")) "bond" }}
        {{- if not $iface.mode }}
          {{- $errors = append $errors (printf "%s interface %s: mode is required for bond type (e.g., 802.3ad, active-backup)" $path $ifaceId) }}
        {{- end }}
        {{- if not $iface.ports }}
          {{- $errors = append $errors (printf "%s interface %s: ports is required for bond type" $path $ifaceId) }}
        {{- end }}
      {{- end }}

      {{/* VLAN-specific validation */}}
      {{- if eq (toString ($iface.type | default "")) "vlan" }}
        {{- if not $iface.id }}
          {{- $errors = append $errors (printf "%s interface %s: id is required for vlan type" $path $ifaceId) }}
        {{- end }}
        {{- if not $iface.base }}
          {{- $errors = append $errors (printf "%s interface %s: base is required for vlan type" $path $ifaceId) }}
        {{- else if not (hasKey $ifaceNames (toString $iface.base)) }}
          {{- $errors = append $errors (printf "%s interface %s: base '%s' does not match any interface name in the topology" $path $ifaceId $iface.base) }}
        {{- end }}
      {{- end }}

      {{/* MAC VLAN-specific validation */}}
      {{- if eq (toString ($iface.type | default "")) "mac-vlan" }}
        {{- if not $iface.base }}
          {{- $errors = append $errors (printf "%s interface %s: base is required for mac-vlan type" $path $ifaceId) }}
        {{- end }}
      {{- end }}

      {{/* Static ipv4 requires per-host addresses from at least one host */}}
      {{- if eq $ipv4Mode "static" }}
        {{- $hasAddr := false }}
        {{- range $hostname, $host := $hosts }}
          {{- $hostIpv4 := (dig "networking" "interfaces" $ifaceId "ipv4" "addresses" list $host) }}
          {{- if (gt (len $hostIpv4) 0) }}
            {{- $hasAddr = true }}
          {{- end }}
        {{- end }}
        {{- if not $hasAddr }}
          {{- $errors = append $errors (printf "%s interface %s: ipv4 is 'static' but no host has networking.interfaces.%s.ipv4.addresses" $path $ifaceId $ifaceId) }}
        {{- end }}
      {{- end }}

      {{/* Static ipv6 requires per-host addresses from at least one host */}}
      {{- if eq $ipv6Mode "static" }}
        {{- $hasAddr := false }}
        {{- range $hostname, $host := $hosts }}
          {{- $hostIpv6 := (dig "networking" "interfaces" $ifaceId "ipv6" "addresses" list $host) }}
          {{- if (gt (len $hostIpv6) 0) }}
            {{- $hasAddr = true }}
          {{- end }}
        {{- end }}
        {{- if not $hasAddr }}
          {{- $errors = append $errors (printf "%s interface %s: ipv6 is 'static' but no host has networking.interfaces.%s.ipv6.addresses" $path $ifaceId $ifaceId) }}
        {{- end }}
      {{- end }}
    {{- end }}

    {{/* Validate routes */}}
    {{- range $routeId, $route := (dig "routes" dict $networking) }}
      {{- if not $route.destination }}
        {{- $errors = append $errors (printf "%s route %s: destination is required" $path $routeId) }}
      {{- end }}
      {{- if not $route.gateway }}
        {{- $errors = append $errors (printf "%s route %s: gateway is required" $path $routeId) }}
      {{- end }}
      {{- if not $route.interface }}
        {{- $errors = append $errors (printf "%s route %s: interface is required" $path $routeId) }}
      {{- end }}
    {{- end }}

    {{/* networking.brEx builds a custom br-ex on an OVS bond. The bond ports leave the install
         network once br-ex exists, so no topology interface may claim them, and no route may name
         br-ex because the install network has no br-ex yet. */}}
    {{- $brEx := (dig "brEx" dict $networking) }}
    {{- if $brEx }}
      {{- $validBrExKeys := list "mode" "ports" "mtu" "portMtu" "ipv4" "gateway" "bondOtherConfig" "vlan" "hostVlans" }}
      {{- $validHostBrExKeys := list "ports" "ipv4" "hostVlans" }}
      {{- range $key, $_ := $brEx }}
        {{- if not (has $key $validBrExKeys) }}
          {{- $errors = append $errors (printf "%s: networking.brEx.%s is not a recognized field (valid: %s)" $path $key (join ", " $validBrExKeys)) }}
        {{- end }}
      {{- end }}
      {{- $brMode := ($brEx.mode | default "" | toString) }}
      {{- if not (has $brMode (list "balance-slb" "active-backup")) }}
        {{- $errors = append $errors (printf "%s: networking.brEx.mode is required and must be balance-slb or active-backup (got: '%s')" $path $brMode) }}
      {{- end }}
      {{- $brIpv4 := ($brEx.ipv4 | default "" | toString) }}
      {{- if not (has $brIpv4 (list "static" "dhcp")) }}
        {{- $errors = append $errors (printf "%s: networking.brEx.ipv4 is required and must be static or dhcp (got: '%s')" $path $brIpv4) }}
      {{- end }}
      {{- if and (eq $brIpv4 "static") (not $brEx.gateway) }}
        {{- $errors = append $errors (printf "%s: networking.brEx.gateway is required when networking.brEx.ipv4 is static; it becomes the default route on br-ex" $path) }}
      {{- end }}
      {{- if hasKey $brEx "vlan" }}
        {{- $brVlan := (toString $brEx.vlan) }}
        {{- if or (not (regexMatch "^[1-9][0-9]*$" $brVlan)) (gt (atoi $brVlan) 4094) }}
          {{- $errors = append $errors (printf "%s: networking.brEx.vlan must be a decimal VLAN ID from 1 to 4094 with no leading zeros (got: '%s')" $path $brVlan) }}
        {{- else }}
          {{/* At install the host address sits on <first port>.<vlan>; Linux caps interface names at 15 characters. */}}
          {{- range $hostname, $host := $hosts }}
            {{- $firstPort := (toString (first ((dig "networking" "brEx" "ports" list $host) | default ($brEx.ports | default (list ""))))) }}
            {{- $vlanIface := (printf "%s.%s" $firstPort $brVlan) }}
            {{- if gt (len $vlanIface) 15 }}
              {{- $errors = append $errors (printf "%s host %s: the install VLAN interface %s is longer than the 15 characters Linux allows; use a shorter first bond port name" $path $hostname $vlanIface) }}
            {{- end }}
          {{- end }}
        {{- end }}
      {{- end }}
      {{- $csName := (dig "config" "clusterSet" "" $cluster | toString) }}
      {{- $cs := (index ($.Values.managedClusterSets | default dict) $csName) | default (index ($.Values.hubClusterSets | default dict) $csName) | default dict }}
      {{/* Host records as the rendered config merges them: the cluster's own over its clusterset's
           over the global config. A hostname or route inherited from a clusterset counts. */}}
      {{- $effHosts := dict }}
      {{- range $layer := (list (dig "hosts" dict ($.Values.config | default dict)) (dig "config" "hosts" dict $cs) $hosts) }}
        {{- range $hn, $h := $layer }}
          {{- if kindIs "map" $h }}
            {{- $_ := set $effHosts $hn (merge (deepCopy $h) (index $effHosts $hn | default dict)) }}
          {{- end }}
        {{- end }}
      {{- end }}
      {{/* The first-boot br-ex state is one file per role, named for the node's short hostname, so
           two hosts of one role with the same short name would share a file. */}}
      {{- $shortSeen := dict }}
      {{- range $hostname, $host := $effHosts }}
        {{- $short := (toString ($host.hostname | default $hostname) | splitList "." | first) }}
        {{- $seenKey := printf "%s/%s" (toString ($host.role | default "master")) $short }}
        {{- if hasKey $shortSeen $seenKey }}
          {{- $errors = append $errors (printf "%s host %s: short hostname %s is also used by host %s of the same role; networking.brEx writes one file per short hostname" $path $hostname $short (index $shortSeen $seenKey)) }}
        {{- else }}
          {{- $_ := set $shortSeen $seenKey $hostname }}
        {{- end }}
      {{- end }}
      {{/* brEx.hostVlans: host interfaces on further VLANs over the bond, each an OVS internal
           interface on br-phy. Names are Linux interface names and must avoid the ones OpenShift
           and OVN-Kubernetes reserve. */}}
      {{- $hostVlans := ($brEx.hostVlans | default dict) }}
      {{- if not (kindIs "map" $hostVlans) }}
        {{- $errors = append $errors (printf "%s: networking.brEx.hostVlans must be a map keyed by interface name" $path) }}
        {{- $hostVlans = dict }}
      {{- end }}
      {{- $hvSeenIds := dict }}
      {{/* mtu sets br-ex, portMtu the bond ports (default mtu). A port MTU below br-ex's, or below a
           hostVlans interface's, would drop the larger frames. */}}
      {{- $brMtuStr := (toString ($brEx.mtu | default "")) }}
      {{- $brPortMtuStr := (toString ($brEx.portMtu | default $brMtuStr)) }}
      {{- range $key := list "mtu" "portMtu" }}
        {{- if hasKey $brEx $key }}
          {{- $m := (toString (index $brEx $key)) }}
          {{- if or (not (regexMatch "^[1-9][0-9]*$" $m)) (lt (atoi $m) 576) (gt (atoi $m) 65536) }}
            {{- $errors = append $errors (printf "%s: networking.brEx.%s must be an integer from 576 to 65536 (got: '%s')" $path $key $m) }}
          {{- end }}
        {{- end }}
      {{- end }}
      {{- if and (regexMatch "^[1-9][0-9]*$" $brMtuStr) (regexMatch "^[1-9][0-9]*$" $brPortMtuStr) (gt (atoi $brMtuStr) (atoi $brPortMtuStr)) }}
        {{- $errors = append $errors (printf "%s: networking.brEx.mtu %s is larger than networking.brEx.portMtu %s" $path $brMtuStr $brPortMtuStr) }}
      {{- end }}
      {{- range $hvName, $hv := $hostVlans }}
        {{- $hvAt := printf "%s: networking.brEx.hostVlans.%s" $path $hvName }}
        {{- if or (gt (len $hvName) 15) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $hvName)) }}
          {{- $errors = append $errors (printf "%s: the name must be a lowercase interface name of 15 characters or fewer" $hvAt) }}
        {{- else if or (has $hvName (list "br-ex" "br-phy" "br-int" "br-ext" "br-local" "br-nexthop" "br0" "ext" "int" "tun0" "ext-vxlan" "ovs-bond")) (regexMatch "^(patch-|k8s-|ovn-k8s-|genev_sys_|vxlan_sys_)" $hvName) }}
          {{- $errors = append $errors (printf "%s: '%s' is reserved by OpenShift or used by br-ex" $hvAt $hvName) }}
        {{- end }}
        {{- $bondPorts := ($brEx.ports | default list) }}
        {{- range $_, $host := $hosts }}
          {{- $bondPorts = concat $bondPorts (dig "networking" "brEx" "ports" list $host) }}
        {{- end }}
        {{- if has $hvName (without $bondPorts "") }}
          {{- $errors = append $errors (printf "%s: '%s' is a networking.brEx bond port; a host VLAN interface needs its own name" $hvAt $hvName) }}
        {{- end }}
        {{- if not (kindIs "map" $hv) }}
          {{- $errors = append $errors (printf "%s must be a map with id, and optionally mtu and routes" $hvAt) }}
          {{- continue }}
        {{- end }}
        {{- range $key, $_ := $hv }}
          {{- if not (has $key (list "id" "mtu" "routes")) }}
            {{- $errors = append $errors (printf "%s.%s is not a recognized field (valid: id, mtu, routes)" $hvAt $key) }}
          {{- end }}
        {{- end }}
        {{- $hvId := (toString ($hv.id | default "")) }}
        {{- if or (not (regexMatch "^[1-9][0-9]*$" $hvId)) (gt (atoi $hvId) 4094) }}
          {{- $errors = append $errors (printf "%s.id must be a decimal VLAN ID from 1 to 4094 with no leading zeros" $hvAt) }}
        {{- else if eq $hvId (toString ($brEx.vlan | default "")) }}
          {{- $errors = append $errors (printf "%s.id %s is the machine network VLAN, networking.brEx.vlan" $hvAt $hvId) }}
        {{- else if hasKey $hvSeenIds $hvId }}
          {{- $errors = append $errors (printf "%s.id %s is already used by hostVlans.%s" $hvAt $hvId (index $hvSeenIds $hvId)) }}
        {{- end }}
        {{- $_ := set $hvSeenIds $hvId $hvName }}
        {{- if hasKey $hv "mtu" }}
          {{- $hvMtu := (toString $hv.mtu) }}
          {{- if not (regexMatch "^[1-9][0-9]*$" $hvMtu) }}
            {{- $errors = append $errors (printf "%s.mtu must be a decimal integer with no leading zeros" $hvAt) }}
          {{- else if and (regexMatch "^[1-9][0-9]*$" $brPortMtuStr) (gt (atoi $hvMtu) (atoi $brPortMtuStr)) }}
            {{- $errors = append $errors (printf "%s.mtu %s is larger than %s, the bond ports' MTU" $hvAt $hvMtu (ternary (printf "networking.brEx.portMtu %s" $brPortMtuStr) (printf "networking.brEx.mtu %s" $brPortMtuStr) (hasKey $brEx "portMtu"))) }}
          {{- end }}
        {{- end }}
        {{- range $ri, $r := ($hv.routes | default list) }}
          {{- if not (and (kindIs "map" $r) $r.destination $r.gateway) }}
            {{- $errors = append $errors (printf "%s.routes[%d] needs destination and gateway" $hvAt $ri) }}
          {{- end }}
        {{- end }}
        {{- range $hostname, $host := $hosts }}
          {{- if not (dig "networking" "brEx" "hostVlans" $hvName "ipv4" "addresses" list $host) }}
            {{- $errors = append $errors (printf "%s host %s: networking.brEx.hostVlans.%s.ipv4.addresses is required" $path $hostname $hvName) }}
          {{- end }}
        {{- end }}
      {{- end }}
      {{- range $hostname, $host := $hosts }}
        {{- range $hvName, $_ := (dig "networking" "brEx" "hostVlans" dict $host) }}
          {{- if not (hasKey $hostVlans $hvName) }}
            {{- $errors = append $errors (printf "%s host %s: networking.brEx.hostVlans.%s is not defined in networking.brEx.hostVlans" $path $hostname $hvName) }}
          {{- end }}
        {{- end }}
      {{- end }}
      {{/* The nmstate policy builds every interface and OVS bridge in the rendered config, which
           deep-merges global config, the cluster's clusterset and the cluster. One on a bond port,
           br-ex or br-phy takes it from br-ex and cuts the node off, wherever it was set. */}}
      {{- $netLayers := list (list "global config" (dig "networking" dict ($.Values.config | default dict))) (list (printf "clusterset %s" $csName) (dig "config" "networking" dict $cs)) (list "" $networking) }}
      {{- $mergedIfaces := dict }}
      {{- $mergedBridges := dict }}
      {{- range $layer := $netLayers }}
        {{- $from := ternary "" (printf " (from %s)" (index $layer 0)) (eq (index $layer 0) "") }}
        {{- range $ifaceId, $iface := (dig "interfaces" dict (index $layer 1)) }}
          {{- $_ := set $mergedIfaces $ifaceId (dict "from" $from "item" (merge (deepCopy $iface) (dig $ifaceId "item" dict $mergedIfaces))) }}
        {{- end }}
        {{- range $bridgeId, $bridge := (dig "ovsBridges" dict (index $layer 1)) }}
          {{- $_ := set $mergedBridges $bridgeId (dict "from" $from "item" (merge (deepCopy $bridge) (dig $bridgeId "item" dict $mergedBridges))) }}
        {{- end }}
      {{- end }}
      {{- $claimed := dict }}
      {{- range $ifaceId, $entry := $mergedIfaces }}
        {{- range $u := (append ($entry.item.ports | default list) ($entry.item.name | default "")) }}
          {{- if $u }}
            {{- $_ := set $claimed (toString $u) (printf "networking.interfaces.%s%s" $ifaceId $entry.from) }}
          {{- end }}
        {{- end }}
      {{- end }}
      {{- $brOwned := list "br-ex" "br-phy" }}
      {{- range $p := ($brEx.ports | default list) }}
        {{- $brOwned = append $brOwned (toString $p) }}
      {{- end }}
      {{- if kindIs "map" ($brEx.hostVlans | default dict) }}
        {{- range $vn, $_ := ($brEx.hostVlans | default dict) }}
          {{- $brOwned = append $brOwned (toString $vn) }}
        {{- end }}
      {{- end }}
      {{- range $hostname, $host := $hosts }}
        {{- if kindIs "map" (dig "networking" "brEx" "hostVlans" dict $host) }}
          {{- range $vn, $_ := (dig "networking" "brEx" "hostVlans" dict $host) }}
            {{- $brOwned = append $brOwned (toString $vn) }}
          {{- end }}
        {{- end }}
        {{- range $p := (dig "networking" "brEx" "ports" list $host) }}
          {{- $brOwned = append $brOwned (toString $p) }}
        {{- end }}
      {{- end }}
      {{- range $name := (list "br-ex" "br-phy") }}
        {{- if hasKey $claimed $name }}
          {{- $errors = append $errors (printf "%s: %s uses %s, which networking.brEx builds; map VM localnets to br-phy with networking.ovnMappings instead" $path (index $claimed $name) $name) }}
        {{- end }}
      {{- end }}
      {{- range $bridgeId, $entry := $mergedBridges }}
        {{- $bridge := $entry.item }}
        {{- range $u := (append ($bridge.ports | default list) ($bridge.name | default (printf "ovs-br-%s" $bridgeId))) }}
          {{- if has (toString $u) $brOwned }}
            {{- $errors = append $errors (printf "%s: networking.ovsBridges.%s%s uses %s, which networking.brEx owns; map VM localnets to br-phy with networking.ovnMappings instead" $path $bridgeId $entry.from (toString $u)) }}
          {{- end }}
        {{- end }}
      {{- end }}
      {{- $mergedRoutes := dict }}
      {{- range $layer := $netLayers }}
        {{- $from := ternary "" (printf " (from %s)" (index $layer 0)) (eq (index $layer 0) "") }}
        {{- range $routeId, $route := (dig "routes" dict (index $layer 1)) }}
          {{- $_ := set $mergedRoutes $routeId (dict "from" $from "item" (merge (deepCopy $route) (dig $routeId "item" dict $mergedRoutes))) }}
        {{- end }}
      {{- end }}
      {{- range $routeId, $entry := $mergedRoutes }}
        {{- if eq (toString ($entry.item.interface | default "")) "br-ex" }}
          {{- $errors = append $errors (printf "%s route %s%s: interface br-ex does not exist on the install network; networking.brEx.gateway sets the default route on br-ex" $path $routeId $entry.from) }}
        {{- end }}
      {{- end }}
      {{- range $hostname, $host := $hosts }}
        {{- $hostBrEx := (dig "networking" "brEx" dict $host) }}
        {{- range $key, $_ := $hostBrEx }}
          {{- if not (has $key $validHostBrExKeys) }}
            {{- $errors = append $errors (printf "%s host %s: networking.brEx.%s is not a recognized field (valid: %s)" $path $hostname $key (join ", " $validHostBrExKeys)) }}
          {{- end }}
        {{- end }}
        {{- $brPorts := ($hostBrEx.ports | default $brEx.ports | default list) }}
        {{- if lt (len $brPorts) 2 }}
          {{- $errors = append $errors (printf "%s host %s: networking.brEx.ports needs at least two interfaces for the OVS bond" $path $hostname) }}
        {{- end }}
        {{- range $_, $port := $brPorts }}
          {{- if hasKey $claimed (toString $port) }}
            {{- $errors = append $errors (printf "%s host %s: networking.brEx port %s is also used by %s" $path $hostname $port (index $claimed (toString $port))) }}
          {{- end }}
        {{- end }}
        {{- $hostOverrides := dict }}
        {{- range $layer := (list (dig "hosts" $hostname "networking" "interfaces" dict ($.Values.config | default dict)) (dig "config" "hosts" $hostname "networking" "interfaces" dict $cs) (dig "networking" "interfaces" dict $host)) }}
          {{- range $ifaceId, $override := $layer }}
            {{- $_ := set $hostOverrides $ifaceId (merge (deepCopy $override) (index $hostOverrides $ifaceId | default dict)) }}
          {{- end }}
        {{- end }}
        {{- range $ifaceId, $override := $hostOverrides }}
          {{- range $u := ($override.ports | default list) }}
            {{- if has (toString $u) (concat $brPorts (list "br-ex" "br-phy")) }}
              {{- $errors = append $errors (printf "%s host %s: networking.interfaces.%s uses %s, which networking.brEx owns" $path $hostname $ifaceId (toString $u)) }}
            {{- end }}
          {{- end }}
        {{- end }}
        {{- /* The discovery ISO maps the NMStateConfig to real NICs by hosts.<host>.interfaces, MAC to
               name. A bond port missing there, or there under another name, is never configured, so
               the host never comes up on the machine network. */}}
        {{- $hwNames := list }}
        {{- range $_, $hw := ($host.interfaces | default list) }}
          {{- $hwNames = append $hwNames (toString (index $hw "name" | default "")) }}
        {{- end }}
        {{- range $_, $port := $brPorts }}
          {{- if not (has (toString $port) $hwNames) }}
            {{- $errors = append $errors (printf "%s host %s: networking.brEx port %s is not named in hosts.%s.interfaces; add it with the NIC's macAddress and name: %s" $path $hostname $port $hostname $port) }}
          {{- end }}
        {{- end }}
        {{- if eq $brIpv4 "static" }}
          {{- $brAddrs := (dig "ipv4" "addresses" list $hostBrEx) }}
          {{- if not $brAddrs }}
            {{- $errors = append $errors (printf "%s host %s: networking.brEx.ipv4 is static but the host has no networking.brEx.ipv4.addresses" $path $hostname) }}
          {{- end }}
          {{- range $idx, $addr := $brAddrs }}
            {{- if not (and (index $addr "ip") (index $addr "prefixLength")) }}
              {{- $errors = append $errors (printf "%s host %s: networking.brEx.ipv4.addresses[%d] needs ip and prefixLength" $path $hostname $idx) }}
            {{- end }}
          {{- end }}
        {{- end }}
        {{- range $routeId, $route := (dig $hostname "networking" "routes" dict $effHosts) }}
          {{- if eq (toString ($route.interface | default "")) "br-ex" }}
            {{- $errors = append $errors (printf "%s host %s route %s: interface br-ex does not exist on the install network; networking.brEx.gateway sets the default route on br-ex" $path $hostname $routeId) }}
          {{- end }}
        {{- end }}
      {{- end }}
    {{- end }}

    {{/* Validate each host */}}
    {{- range $hostname, $host := $hosts }}
      {{- if not $host.bmcIP }}
        {{- $errors = append $errors (printf "%s host %s: bmcIP is required" $path $hostname) }}
      {{- end }}
      {{- if not $host.bmcPrefix }}
        {{- $errors = append $errors (printf "%s host %s: bmcPrefix is required" $path $hostname) }}
      {{- end }}
      {{- if not $host.bootMACAddress }}
        {{- $errors = append $errors (printf "%s host %s: bootMACAddress is required" $path $hostname) }}
      {{- end }}
      {{- range $idx, $iface := ($host.interfaces | default list) }}
        {{- if not (index $iface "macAddress") }}
          {{- $errors = append $errors (printf "%s host %s: interfaces[%d].macAddress is required" $path $hostname $idx) }}
        {{- end }}
      {{- end }}

      {{/* Validate role */}}
      {{- $validRoles := list "master" "worker" }}
      {{- $role := ($host.role | default "master" | toString) }}
      {{- if not (has $role $validRoles) }}
        {{- $errors = append $errors (printf "%s host %s: role must be 'master' or 'worker' (got: %s)" $path $hostname $role) }}
      {{- end }}

      {{/* Validate rootDeviceHints keys */}}
      {{- $validHintKeys := list "deviceName" "serialNumber" "model" "vendor" "wwn" "wwnWithExtension" "wwnVendorExtension" "hctl" "rotational" "minSizeGigabytes" }}
      {{- range $hintKey, $_ := ($host.rootDeviceHints | default dict) }}
        {{- if not (has $hintKey $validHintKeys) }}
          {{- $errors = append $errors (printf "%s host %s: rootDeviceHints.%s is not a valid hint (valid: %s)" $path $hostname $hintKey (join ", " $validHintKeys)) }}
        {{- end }}
      {{- end }}

      {{/* Validate per-host networking references topology interfaces */}}
      {{- range $ifaceId, $override := (dig "networking" "interfaces" dict $host) }}
        {{- if not (hasKey $netInterfaces $ifaceId) }}
          {{- $errors = append $errors (printf "%s host %s: networking.interfaces.%s references unknown topology interface" $path $hostname $ifaceId) }}
        {{- end }}
        {{/* Validate per-host ipv4 addresses */}}
        {{- range $idx, $addr := (dig "ipv4" "addresses" list $override) }}
          {{- if not (index $addr "ip") }}
            {{- $errors = append $errors (printf "%s host %s interface %s: ipv4.addresses[%d].ip is required" $path $hostname $ifaceId $idx) }}
          {{- end }}
          {{- if not (index $addr "prefixLength") }}
            {{- $errors = append $errors (printf "%s host %s interface %s: ipv4.addresses[%d].prefixLength is required" $path $hostname $ifaceId $idx) }}
          {{- end }}
        {{- end }}
        {{/* Validate per-host ipv6 addresses */}}
        {{- range $idx, $addr := (dig "ipv6" "addresses" list $override) }}
          {{- if not (index $addr "ip") }}
            {{- $errors = append $errors (printf "%s host %s interface %s: ipv6.addresses[%d].ip is required" $path $hostname $ifaceId $idx) }}
          {{- end }}
          {{- if not (index $addr "prefixLength") }}
            {{- $errors = append $errors (printf "%s host %s interface %s: ipv6.addresses[%d].prefixLength is required" $path $hostname $ifaceId $idx) }}
          {{- end }}
        {{- end }}
      {{- end }}

      {{/* Validate per-host routes */}}
      {{- range $routeId, $route := (dig "networking" "routes" dict $host) }}
        {{- if not $route.destination }}
          {{- $errors = append $errors (printf "%s host %s route %s: destination is required" $path $hostname $routeId) }}
        {{- end }}
        {{- if not $route.gateway }}
          {{- $errors = append $errors (printf "%s host %s route %s: gateway is required" $path $hostname $routeId) }}
        {{- end }}
        {{- if not $route.interface }}
          {{- $errors = append $errors (printf "%s host %s route %s: interface is required" $path $hostname $routeId) }}
        {{- end }}
      {{- end }}
    {{- end }}

    {{/* Validate role counts match topology */}}
    {{- $masterCount := 0 }}
    {{- $workerCount := 0 }}
    {{- range $hostname, $host := $hosts }}
      {{- $role := ($host.role | default "master" | toString) }}
      {{- if eq $role "master" }}
        {{- $masterCount = add $masterCount 1 | int }}
      {{- else if eq $role "worker" }}
        {{- $workerCount = add $workerCount 1 | int }}
      {{- end }}
    {{- end }}
    {{- if ne $masterCount $cpCount }}
      {{- $errors = append $errors (printf "%s: %d hosts have role 'master' but controlPlaneAgents is %d" $path $masterCount $cpCount) }}
    {{- end }}

    {{- end }}{{/* end baremetal-specific validations */}}

    {{/* Fail with all collected errors */}}
    {{- if gt (len $errors) 0 }}
      {{- fail (printf "\n\nCluster-install validation failed for '%s' (%d errors):\n  - %s\n" $clusterName (len $errors) (join "\n  - " $errors)) }}
    {{- end }}

  {{- end }}

  {{/* ===== Validate shared config sections (applies to all clusters) ===== */}}
  {{- $wp := (dig "config" "workloadPartitioning" dict $cluster) }}
  {{- if not (empty $wp) }}
    {{- $wpErrorStr := (include "autoshift.validate-workload-partitioning" (dict "path" (printf "cluster %s" $clusterName) "config" $wp)) | trim }}
    {{- if $wpErrorStr }}
      {{- fail (printf "\n\nWorkload partitioning validation failed for '%s':\n  - %s\n" $clusterName (join "\n  - " (splitList "\n" $wpErrorStr))) }}
    {{- end }}
  {{- end }}

{{- end }}

{{/* ===== Validate clusterset configs ===== */}}
{{- $allClusterSets := dict }}
{{- range $name, $cs := ($.Values.hubClusterSets | default dict) }}
  {{- $_ := set $allClusterSets (printf "hubClusterSets.%s" $name) $cs }}
{{- end }}
{{- range $name, $cs := ($.Values.managedClusterSets | default dict) }}
  {{- $_ := set $allClusterSets (printf "managedClusterSets.%s" $name) $cs }}
{{- end }}
{{- range $csPath, $cs := $allClusterSets }}
  {{- $csConfig := ($cs.config | default dict) }}
  {{- if not (empty $csConfig) }}
    {{- $errors := list }}

    {{/* Validate acm.provisioning.osImages, the canonical path */}}
    {{- $csAcmOsImages := (dig "acm" "provisioning" "osImages" (list) $csConfig) }}
    {{- if $csAcmOsImages }}
      {{- $csAcmErrStr := (include "autoshift.validate-os-images" (dict "path" (printf "%s: acm.provisioning.osImages" $csPath) "images" $csAcmOsImages)) | trim }}
      {{- if $csAcmErrStr }}
        {{- range splitList "\n" $csAcmErrStr }}
          {{- $errors = append $errors . }}
        {{- end }}
      {{- end }}
    {{- end }}

    {{/* Validate acm.provisioning.annotations and acm.provisioning.assistedServiceConfig */}}
    {{- $csAcmProvisioning := (dig "acm" "provisioning" (dict) $csConfig) | default dict }}
    {{- $csAcmMapsErrStr := (include "autoshift.validate-acm-provisioning-maps" (dict "path" $csPath "provisioning" $csAcmProvisioning)) | trim }}
    {{- if $csAcmMapsErrStr }}
      {{- range splitList "\n" $csAcmMapsErrStr }}
        {{- $errors = append $errors . }}
      {{- end }}
    {{- end }}

    {{/* Validate disconnected config via shared template */}}
    {{- $csDisconnected := ($csConfig.disconnected | default dict) }}
    {{- if not (empty $csDisconnected) }}
      {{- $csDcErrorStr := (include "autoshift.validate-disconnected" (dict "path" $csPath "config" $csDisconnected)) | trim }}
      {{- if $csDcErrorStr }}
        {{- range splitList "\n" $csDcErrorStr }}
          {{- $errors = append $errors . }}
        {{- end }}
      {{- end }}
    {{- end }}

    {{/* Validate workloadPartitioning config via shared template */}}
    {{- $csWp := ($csConfig.workloadPartitioning | default dict) }}
    {{- if not (empty $csWp) }}
      {{- $csWpErrorStr := (include "autoshift.validate-workload-partitioning" (dict "path" $csPath "config" $csWp)) | trim }}
      {{- if $csWpErrorStr }}
        {{- range splitList "\n" $csWpErrorStr }}
          {{- $errors = append $errors . }}
        {{- end }}
      {{- end }}
    {{- end }}

    {{- if gt (len $errors) 0 }}
      {{- fail (printf "\n\nClusterset config validation failed for '%s' (%d errors):\n  - %s\n" $csPath (len $errors) (join "\n  - " $errors)) }}
    {{- end }}
  {{- end }}
{{- end }}
{{- end -}}
