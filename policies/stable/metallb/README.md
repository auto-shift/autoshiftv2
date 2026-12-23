With these Autoshift policies you can automate the deployment of the MetalLB operator and manage its objects from source control. These policies will deploy the operator with its controller, and give you the ability to drop in your manifests to configure L2 Advertisement, IP Pools, BGP Mode, and Resource Quotas for the metallb-system namespace.

In your MetalLB policy folder, you will see a directory called files.

├── files
│   ├── bgp
│   ├── ippools
│   ├── l2advertisements
│   └── peers

These directories hold example manifests only. Nothing reads them: the manifests the policies apply are stored, base64 encoded under the `adv` key, in ConfigMaps declared in `manifests/ippools-configmaps.yaml`, `manifests/l2-configmaps.yaml`, `manifests/bgp-configmaps.yaml` and `manifests/peer-configmaps.yaml`, named `ippool-<name>`, `l2-<name>`, `bgp-<name>` and `peer-<name>`. To add a configuration, add a ConfigMap with that name and your encoded manifest to the matching file. The ConfigMaps are created in the policy namespace on the hub, and the manifest each one holds is applied to the managed cluster. The policy that creates them is placed only on a hub that has `metallb: 'true'` itself, so set that label on the hub as well when only its managed clusters use MetalLB.

In your clusterset values file (e.g., `autoshift/values/clustersets/hub.yaml`), you will specify which of those ConfigMaps you want to process.


This true or false flag controls if MetalLB should be installed or not.
metallb: 'false'
metallb-source: redhat-operators
metallb-source-namespace: openshift-marketplace
metallb-version: 'metallb-operator.v4.22.0-202612090832'  # Optional: pin to specific CSV version
metallb-channel: stable

This true or false flag controls if you want to apply a quota to your namespace
metallb-quota: 'false'

If quota is set to true, set your memory and cpu as needed. The default is 100m cpu, and 256Mi memory.
metallb-quota-cpu: ''
metallb-quota-memory: ''


Based on name, you will set these values to the `<name>` part of the ConfigMap that holds your manifest. For example, if your IP Pool ConfigMap is called `ippool-internal`, your value would be `internal`. You can copy more values by increasing the number value on each line!

IP Pool Files:
metallb-ippool-1: ''

L2 Advertisement Files:
metallb-l2-1: ''

BGP Advertisement Files:
metallb-bgp-1: ''

BGP Peer Files:
metallb-peer-1: ''

Once you have everything set, push your changes to your git repo. The ApplicationSet will automatically detect the changes and deploy MetalLB to the appropriate clusters.

To test locally before pushing:

```bash
helm template autoshift autoshift -f autoshift/values/global.yaml -f autoshift/values/clustersets/hub.yaml -f autoshift/values/clustersets/managed.yaml
```
