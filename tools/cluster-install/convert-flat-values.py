#!/usr/bin/env python3
"""Convert flat components/cluster-install values to an AutoShift cluster values file.

    convert-flat-values.py FLAT_VALUES.yaml [-o OUT.yaml] [--secret-source-namespace NS]

The output uses clusterInstall.method: argocd and the AutoShift networking / hosts /
clusterInstall schema (see autoshift/values/clusters/_example-cluster-install-edge.yaml).

Secrets are NEVER copied. pullSecret.dockerconfigjson and nodes[].bmcCredentials are dropped and
replaced by pullSecretRef / bmcCredentialRef names. The Secrets to create are listed on stderr.

Supported node network forms:
  - simple:  network: {interface, macAddress, ipv4: {address, prefixLength}, gateway, dns}
  - nmstate: network: {interfaces: [{name, macAddress}], config: <NMState>} with ethernet, bond
             and vlan interfaces. The topology (interface names/types/MTU/bond settings, routes,
             DNS) must be the same on every node; only addresses and MACs may differ.
Anything else is reported and needs hand conversion.
"""
import argparse
import ipaddress
import re
import sys
from urllib.parse import urlsplit

import yaml


def die(msg):
    sys.exit(f"error: {msg}")


def warn(msg):
    print(f"warning: {msg}", file=sys.stderr)


def as_bool(v):
    if isinstance(v, bool):
        return v
    return str(v).strip().lower() == "true"


def parse_bmc(addr):
    """redfish-virtualmedia+https://10.0.0.1/redfish/v1/Systems/1 -> (prefix, ip, endpoint)."""
    u = urlsplit(addr)
    if not u.scheme or not u.hostname:
        die(f"can't parse bmcAddress {addr!r}")
    if ":" in u.hostname:
        die(f"bmcAddress {addr!r}: IPv6 BMC addresses are not supported by this converter; convert by hand")
    host = u.hostname if not u.port else f"{u.hostname}:{u.port}"
    return u.scheme, host, u.path or ""


def topology_from_nmstate(cfg):
    """NMState config -> (topology interfaces, per-iface v4 addresses, routes, dns servers)."""
    topo, addrs = {}, {}
    for i in cfg.get("interfaces", []):
        name, typ = i["name"], i.get("type", "ethernet")
        t = {"type": typ, "name": name}
        if i.get("state", "up") != "up":
            t["state"] = i["state"]
        if i.get("mtu"):
            t["mtu"] = int(i["mtu"])
        v4 = i.get("ipv4") or {}
        if not v4.get("enabled"):
            t["ipv4"] = "disabled"
        elif v4.get("dhcp"):
            t["ipv4"] = "dhcp"
        else:
            t["ipv4"] = "static"
            addrs[name] = [{"ip": a["ip"], "prefixLength": int(a["prefix-length"])} for a in v4.get("address", [])]
        v6 = i.get("ipv6") or {}
        if v6.get("enabled"):
            if v6.get("address"):
                warn(f"{name}: static IPv6 not converted, add hosts.*.networking.interfaces.{name}.ipv6 by hand")
            t["ipv6"] = "dhcp" if v6.get("dhcp") else ("autoconf" if v6.get("autoconf") else "static")
        if typ == "bond":
            la = i.get("link-aggregation") or {}
            t["mode"] = la.get("mode", "802.3ad")
            opts = dict(la.get("options") or {})
            if "miimon" in opts:
                t["miimon"] = str(opts.pop("miimon"))
            if opts:
                t["options"] = {k: str(v) for k, v in opts.items()}
            t["ports"] = list(la.get("port") or la.get("ports") or [])
        elif typ == "vlan":
            vl = i.get("vlan") or {}
            t["base"], t["id"] = vl.get("base-iface"), int(vl.get("id"))
        elif typ != "ethernet":
            warn(f"{name}: interface type {typ!r} not converted")
            continue
        topo[name] = t
    routes = {}
    for n, r in enumerate((cfg.get("routes") or {}).get("config", [])):
        key = "default" if r.get("destination") in ("0.0.0.0/0", "::/0") and "default" not in routes else f"route{n}"
        routes[key] = {"destination": r["destination"], "gateway": r["next-hop-address"], "interface": r["next-hop-interface"]}
        dropped = sorted(set(r) - {"destination", "next-hop-address", "next-hop-interface"})
        if dropped:
            warn(f"route to {r['destination']}: {', '.join(dropped)} not converted (the install network takes "
                 f"destination, gateway and interface only); add them by hand where supported")
    resolver = (cfg.get("dns-resolver") or {}).get("config") or {}
    dns = {"servers": list(resolver.get("server", []))}
    if resolver.get("search"):
        dns["search"] = list(resolver["search"])
    return topo, addrs, routes, dns


def node_network(node):
    """Returns (topology, addrs, routes, dns, hw interfaces) for one flat node."""
    net = node.get("network") or {}
    if "config" in net:
        topo, addrs, routes, dns = topology_from_nmstate(net["config"])
        hw = [{"name": i["name"], "macAddress": i["macAddress"]} for i in net.get("interfaces", [])]
        return topo, addrs, routes, dns, hw
    if "interface" in net:
        name = net["interface"]
        topo = {name: {"type": "ethernet", "name": name, "ipv4": "static"}}
        if net.get("mtu"):
            topo[name]["mtu"] = int(net["mtu"])
        v4 = net.get("ipv4") or {}
        addrs = {name: [{"ip": v4["address"], "prefixLength": int(v4["prefixLength"])}]}
        routes = {"default": {"destination": "0.0.0.0/0", "gateway": net["gateway"], "interface": name}} if net.get("gateway") else {}
        hw = [{"name": name, "macAddress": net.get("macAddress", node.get("bootMACAddress"))}]
        return topo, addrs, routes, {"servers": list(net.get("dns", []))}, hw
    die(f"node {node.get('name')}: unsupported network block (need network.config or network.interface)")


def strip_macs(topo):
    """Per-host MACs come from hosts.*.interfaces; keep the shared topology MAC-free."""
    return {k: {kk: vv for kk, vv in v.items() if kk != "mac"} for k, v in topo.items()}


def convert(flat, secret_ns):
    name = flat.get("clusterName") or die("clusterName missing")
    base_domain = flat.get("baseDomain") or die("baseDomain missing")
    aci = flat.get("agentClusterInstall") or {}
    prov = aci.get("provisionRequirements") or {}
    nets = aci.get("networking") or {}
    nodes = flat.get("nodes") or die("nodes missing")

    topo0 = routes0 = dns0 = None
    hosts, first_addr = {}, None
    for node in nodes:
        topo, addrs, routes, dns, hw = node_network(node)
        if topo0 is None:
            topo0, routes0, dns0 = strip_macs(topo), routes, dns
        elif strip_macs(topo) != topo0 or routes != routes0 or dns != dns0:
            die(f"node {node.get('name')}: network topology differs from the first node; convert by hand")
        hostname = node.get("hostname") or node["name"]
        key = hostname.split(".")[0]
        if key in hosts:
            die(f"node {node['name']}: host key {key!r} (short hostname) is already used by another node; "
                f"AutoShift keys hosts by short hostname, so rename one of them")
        if node.get("hostname") and key != node["name"]:
            warn(f"node {node['name']}: host key is {key!r} (from hostname) so the FQDN stays {key}.{name}.{base_domain}; "
                 f"the BMH is renamed from {node['name']!r}")
        prefix, ip, endpoint = parse_bmc(node.get("bmcAddress") or die(f"node {node.get('name')}: bmcAddress missing"))
        h = {"role": node.get("role", "master"), "bmcIP": ip, "bmcPrefix": prefix}
        if endpoint:
            h["bmcEndpoint"] = endpoint
        h["bootMACAddress"] = node["bootMACAddress"]
        if node.get("rootDeviceHints"):
            h["rootDeviceHints"] = node["rootDeviceHints"]
        elif node.get("rootDeviceWWN"):
            h["rootDeviceHints"] = {"wwn": node["rootDeviceWWN"]}
        elif node.get("rootDeviceByPath"):
            h["rootDeviceHints"] = {"deviceName": node["rootDeviceByPath"]}
        if node.get("bootMode"):
            h["bootMode"] = node["bootMode"]
        h["interfaces"] = hw
        if addrs:
            h["networking"] = {"interfaces": {k: {"ipv4": {"addresses": v}} for k, v in addrs.items()}}
            if first_addr is None:
                a = next(iter(addrs.values()))[0]
                first_addr = f"{a['ip']}/{a['prefixLength']}"
        hosts[key] = h

    networking = {}
    cn = nets.get("clusterNetwork") or [{"cidr": "10.128.0.0/14", "hostPrefix": 23}]
    networking["clusterNetwork"] = {"cidr": cn[0]["cidr"], "hostPrefix": int(cn[0]["hostPrefix"])}
    if len(cn) > 1:
        warn("only the first clusterNetwork entry is converted")
    mn = nets.get("machineNetwork")
    if mn:
        networking["machineNetwork"] = {"cidr": mn[0]["cidr"]}
    elif first_addr:
        networking["machineNetwork"] = {"cidr": str(ipaddress.ip_interface(first_addr).network)}
    networking["serviceNetwork"] = list(nets.get("serviceNetwork") or ["172.30.0.0/16"])
    networking["interfaces"] = topo0
    if routes0:
        networking["routes"] = routes0
    if dns0 and dns0.get("search") and not dns0.get("servers"):
        die("DNS search domains without DNS servers (servers from DHCP) cannot be converted: "
            "AutoShift networking.dns needs servers. Add the servers or drop the search domains.")
    if dns0 and dns0.get("servers"):
        networking["dns"] = dns0

    ci = {"createCluster": "true", "method": "argocd", "platform": "baremetal", "baseDomain": base_domain}
    m = re.match(r"^img(\d+\.\d+\.\d+)", str(aci.get("imageSetRef", "")))
    if m:
        ci["openshiftVersion"] = m.group(1)
    else:
        ci["openshiftVersion"] = "CHANGE-ME"
        warn(f"can't derive openshiftVersion from imageSetRef {aci.get('imageSetRef')!r}; set it by hand")
    ci["controlPlaneAgents"] = int(prov.get("controlPlaneAgents", len(nodes)))
    if as_bool(flat.get("fencing", False)):
        ci["fencing"] = True
    if int(prov.get("workerAgents", 0)):
        ci["workerAgents"] = int(prov["workerAgents"])
    if aci.get("apiVIP"):
        ci["apiVip"], ci["ingressVip"] = aci["apiVIP"], aci.get("ingressVIP")
    ico = aci.get("installConfigOverrides") or {}
    if ico.get("cpuPartitioningMode"):
        ci["cpuPartitioning"] = ico["cpuPartitioningMode"]
    if ico.get("fips"):
        ci["fips"] = True
    if flat.get("sshPublicKey"):
        ci["sshPublicKey"] = flat["sshPublicKey"]  # public key, not a secret
    else:
        ci["sshPublicKey"] = "CHANGE-ME"
        warn("sshPublicKey is empty; set it (inline) by hand")
    ci["pullSecretRef"] = f"{name}-pull-secret"
    ci["bmcCredentialRef"] = f"{name}-bmc-cred"
    ci["secretSourceNamespace"] = secret_ns

    ar = {"registrationMode": flat.get("registrationMode", "push")}
    for k in ("resetBMCs", "rebootBMCs", "cleanIronicNodes", "deployCertsToBMCs", "autoApproveHosts"):
        if k in flat:
            ar[k] = as_bool(flat[k])
    if "baremetalHostPaused" in flat:
        ar["baremetalHostPaused"] = as_bool(flat["baremetalHostPaused"])
    if "baremetalHostInspectionEnabled" in flat:
        ar["inspection"] = as_bool(flat["baremetalHostInspectionEnabled"])
    if flat.get("baremetalHostAutomatedCleaningMode"):
        ar["automatedCleaningMode"] = flat["baremetalHostAutomatedCleaningMode"]
    if flat.get("baremetalHostResourcePolicy"):
        ar["baremetalHostResourcePolicy"] = flat["baremetalHostResourcePolicy"]
    if nets.get("clusterNetworkMTU"):
        ar["clusterNetworkMTU"] = int(nets["clusterNetworkMTU"])
    kargs = (flat.get("infraEnv") or {}).get("kernelArguments")
    if kargs:
        ar["kernelArguments"] = kargs
    if ico.get("capabilities"):
        ar["capabilities"] = ico["capabilities"]
    if ico.get("proxy"):
        ar["proxy"] = ico["proxy"]
    if flat.get("clusterManifests"):
        ar["clusterManifests"] = flat["clusterManifests"]
    addons = flat.get("addons") or {}
    if as_bool(addons.get("governanceStandaloneHubTemplating", False)):
        ar["addons"] = {"governanceStandaloneHubTemplating": True}
    for k in ("argocdAgent", "clusterCurator"):
        if flat.get(k):
            ar[k] = flat[k]
    ci["argocd"] = ar

    cluster = {"config": {"clusterSet": flat.get("clusterSet", "managed"), "networking": networking, "hosts": hosts, "clusterInstall": ci}}
    labels = flat.get("managedClusterLabels") or {}
    if labels:
        cluster["labels"] = {k.split("/", 1)[-1]: str(v) for k, v in labels.items()}
        warn("managedClusterLabels converted to AutoShift labels (prefix dropped); review them")

    secrets = [f"{secret_ns}/{name}-pull-secret (kubernetes.io/dockerconfigjson, key .dockerconfigjson)",
               f"{secret_ns}/{name}-bmc-cred (keys username, password)"]
    # Compare whole credential pairs (never printed): one shared Secret cannot hold two of them.
    pairs = {tuple((n.get("bmcCredentials") or {}).get(k) for k in ("username", "password")) for n in nodes}
    if len(pairs) > 1:
        warn("nodes use different BMC credentials; each host now references its own BMC Secret")
        secrets = secrets[:1]
        for key, h in hosts.items():
            # Prefixed with the cluster name: the source Secrets share one namespace across clusters.
            h["bmcCredentialRef"] = {"name": f"{name}-{key}-bmc-cred"}
            secrets.append(f"{secret_ns}/{name}-{key}-bmc-cred (keys username, password)")
    return {"clusters": {name: cluster}}, secrets


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("flat")
    ap.add_argument("-o", "--output")
    ap.add_argument("--secret-source-namespace", default="cluster-install-secrets")
    a = ap.parse_args()
    with open(a.flat) as f:
        flat = yaml.safe_load(f)
    out, secrets = convert(flat, a.secret_source_namespace)
    header = (f"# Converted from {a.flat.split('/')[-1]} by tools/cluster-install/convert-flat-values.py.\n"
              "# Secrets were not copied. Create them before enabling the cluster:\n"
              + "".join(f"#   {s}\n" for s in secrets))
    text = header + yaml.safe_dump(out, sort_keys=False, default_flow_style=False, width=120)
    if a.output:
        with open(a.output, "w") as f:
            f.write(text)
    else:
        sys.stdout.write(text)
    print("create these Secrets (values were not copied):", *secrets, sep="\n  ", file=sys.stderr)


if __name__ == "__main__":
    main()
