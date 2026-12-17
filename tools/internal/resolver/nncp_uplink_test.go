//go:build integration

package resolver

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
)

// resolveNNCP resolves the nmstate nncp hub template against a rendered-config built from
// the given networking (and optional hosts) and returns the resolved YAML.
func resolveNNCP(t *testing.T, networking, hosts map[string]interface{}) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(repoRoot(t), "policies", "stable", "nmstate", "manifests", "nncp.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var b strings.Builder
	b.WriteString("apiVersion: policy.open-cluster-management.io/v1\nkind: Policy\nmetadata:\n  name: policy-nmstate-nncp\n  namespace: policies-autoshift\nspec:\n  policy-templates:\n    - objectDefinition:\n        apiVersion: policy.open-cluster-management.io/v1\n        kind: ConfigurationPolicy\n        metadata:\n          name: policy-nmstate-nncp\n        spec:\n")
	for _, line := range strings.Split(string(raw), "\n") {
		b.WriteString("          " + line + "\n")
	}

	cfg := map[string]interface{}{"networking": networking}
	if hosts != nil {
		cfg["hosts"] = hosts
	}
	cfgJSON, _ := json.Marshal(cfg)
	cm := unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": "v1", "kind": "ConfigMap",
		"metadata": map[string]interface{}{"name": "c1.rendered-config", "namespace": "policies-autoshift"},
		"data":     map[string]interface{}{"config": string(cfgJSON)},
	}}
	r, err := NewResolver([]unstructured.Unstructured{cm})
	if err != nil {
		t.Fatal(err)
	}
	res := r.ResolvePolicy(b.String(), HubContext{
		ManagedClusterName: "c1",
		PolicyMetadata:     map[string]interface{}{"namespace": "policies-autoshift"},
	})
	if len(res.Errors) > 0 {
		t.Fatalf("hub template errors: %v", res.Errors)
	}
	return res.Resolved
}

func eth(name string) map[string]interface{} {
	return map[string]interface{}{"type": "ethernet", "name": name, "ipv4": "disabled", "ipv6": "disabled"}
}

// baseNetworking: uplink chain eno1/eno2 -> bond0 -> bond0.100 (machine network), plus a
// storage chain ens2f0/ens2f1 -> bond1 -> bond1.200 that is not the uplink.
func baseNetworking(defaultVia string) map[string]interface{} {
	return map[string]interface{}{
		"interfaces": map[string]interface{}{
			"eno1": eth("eno1"), "eno2": eth("eno2"), "ens2f0": eth("ens2f0"), "ens2f1": eth("ens2f1"),
			"mgmt":         map[string]interface{}{"type": "bond", "name": "bond0", "ports": []interface{}{"eno1", "eno2"}, "ipv4": "disabled"},
			"mgmt-vlan":    map[string]interface{}{"type": "vlan", "name": "bond0.100", "base": "bond0", "id": 100, "ipv4": "static"},
			"storage":      map[string]interface{}{"type": "bond", "name": "bond1", "ports": []interface{}{"ens2f0", "ens2f1"}, "ipv4": "disabled"},
			"storage-vlan": map[string]interface{}{"type": "vlan", "name": "bond1.200", "base": "bond1", "id": 200, "ipv4": "static"},
		},
		"routes": map[string]interface{}{
			"default": map[string]interface{}{"destination": "0.0.0.0/0", "gateway": "10.0.0.1", "interface": defaultVia},
			"storage": map[string]interface{}{"destination": "10.20.0.0/16", "gateway": "10.0.200.1", "interface": "bond1.200"},
		},
		"dns": map[string]interface{}{"servers": []interface{}{"10.0.0.53"}},
		"ovnMappings": map[string]interface{}{
			"physnet1": map[string]interface{}{"localnet": "physnet1", "bridge": "br-ex"},
		},
	}
}

func assertNNCP(t *testing.T, out string, present, absent []string) {
	t.Helper()
	for _, s := range present {
		if !strings.Contains(out, s) {
			t.Errorf("expected %q in rendered NNCPs", s)
		}
	}
	for _, s := range absent {
		if strings.Contains(out, s) {
			t.Errorf("did not expect %q in rendered NNCPs", s)
		}
	}
	if t.Failed() {
		for _, l := range strings.Split(out, "\n") {
			if strings.Contains(l, "name: nmstate-") || strings.Contains(l, "next-hop-interface") {
				t.Logf("rendered: %s", strings.TrimSpace(l))
			}
		}
	}
}

// TestNNCP_SkipsBrExUplink: the interface carrying the default route becomes OVN's br-ex uplink
// at install. Its VLAN base, bond and bond ports, routes through it and DNS must not be
// re-declared day-2 (those NNCPs fail, roll back, and left a node without bond ports after reboot).
func TestNNCP_SkipsBrExUplink(t *testing.T) {
	t.Run("uplink is a VLAN on a bond", func(t *testing.T) {
		out := resolveNNCP(t, baseNetworking("bond0.100"), nil)
		assertNNCP(t, out,
			[]string{"nmstate-ethernet-ens2f0", "nmstate-ethernet-ens2f1", "nmstate-bond-storage", "nmstate-vlan-storage-vlan",
				"next-hop-interface: bond1.200", "bridge-mappings"},
			[]string{"nmstate-ethernet-eno1", "nmstate-ethernet-eno2", "nmstate-bond-mgmt", "nmstate-vlan-mgmt-vlan",
				"next-hop-interface: bond0.100", "dns-resolver"})
	})
	t.Run("uplink is the bond", func(t *testing.T) {
		out := resolveNNCP(t, baseNetworking("bond0"), nil)
		assertNNCP(t, out,
			[]string{"nmstate-bond-storage", "nmstate-vlan-mgmt-vlan"},
			[]string{"nmstate-ethernet-eno1", "nmstate-ethernet-eno2", "nmstate-bond-mgmt", "next-hop-interface: bond0\n", "dns-resolver"})
	})
	t.Run("no default route: everything rendered (unchanged behaviour)", func(t *testing.T) {
		n := baseNetworking("bond0")
		delete(n["routes"].(map[string]interface{}), "default")
		out := resolveNNCP(t, n, nil)
		assertNNCP(t, out,
			[]string{"nmstate-ethernet-eno1", "nmstate-bond-mgmt", "nmstate-vlan-mgmt-vlan", "nmstate-bond-storage", "dns-resolver"},
			nil)
	})
	t.Run("day2 true forces, day2 false suppresses", func(t *testing.T) {
		n := baseNetworking("bond0.100")
		ifs := n["interfaces"].(map[string]interface{})
		ifs["mgmt"].(map[string]interface{})["day2"] = true
		ifs["ens2f1"].(map[string]interface{})["day2"] = "false"
		n["dns"].(map[string]interface{})["day2"] = "true"
		out := resolveNNCP(t, n, nil)
		assertNNCP(t, out,
			[]string{"nmstate-bond-mgmt", "dns-resolver", "nmstate-ethernet-ens2f0"},
			[]string{"nmstate-ethernet-eno1", "nmstate-ethernet-ens2f1", "nmstate-vlan-mgmt-vlan"})
	})
	t.Run("per-host: uplink override dropped, storage override kept, empty host NNCP not emitted", func(t *testing.T) {
		hosts := map[string]interface{}{
			"node-a": map[string]interface{}{"networking": map[string]interface{}{"interfaces": map[string]interface{}{
				"mgmt-vlan":    map[string]interface{}{"ipv4": map[string]interface{}{"addresses": []interface{}{map[string]interface{}{"ip": "10.0.0.10", "prefixLength": 25}}}},
				"storage-vlan": map[string]interface{}{"ipv4": map[string]interface{}{"addresses": []interface{}{map[string]interface{}{"ip": "10.0.200.10", "prefixLength": 24}}}},
			}}},
			"node-b": map[string]interface{}{"networking": map[string]interface{}{"interfaces": map[string]interface{}{
				"mgmt-vlan": map[string]interface{}{"ipv4": map[string]interface{}{"addresses": []interface{}{map[string]interface{}{"ip": "10.0.0.11", "prefixLength": 25}}}},
			}}},
		}
		out := resolveNNCP(t, baseNetworking("bond0.100"), hosts)
		assertNNCP(t, out,
			[]string{"nmstate-host-node-a", "ip: 10.0.200.10", "name: bond1.200"},
			[]string{"nmstate-host-node-b", "ip: 10.0.0.10", "ip: 10.0.0.11", "name: bond0.100"})
	})
	t.Run("per-host: each host's own uplink, from its own default route", func(t *testing.T) {
		// node-a's uplink is bond0.100, node-b's is bond1.200. Each host keeps the other chain's
		// override; the cluster-wide NNCPs skip both chains (one NNCP cannot be both).
		n := baseNetworking("bond0.100")
		delete(n["routes"].(map[string]interface{}), "default")
		addr := func(ip string, prefix int) map[string]interface{} {
			return map[string]interface{}{"ipv4": map[string]interface{}{"addresses": []interface{}{map[string]interface{}{"ip": ip, "prefixLength": prefix}}}}
		}
		hosts := map[string]interface{}{
			"node-a": map[string]interface{}{"networking": map[string]interface{}{
				"interfaces": map[string]interface{}{"mgmt-vlan": addr("10.0.0.10", 25), "storage-vlan": addr("10.0.200.10", 24)},
				"routes":     map[string]interface{}{"default": map[string]interface{}{"destination": "0.0.0.0/0", "gateway": "10.9.9.1", "interface": "bond0.100"}},
			}},
			"node-b": map[string]interface{}{"networking": map[string]interface{}{
				"interfaces": map[string]interface{}{"mgmt-vlan": addr("10.0.0.11", 25), "storage-vlan": addr("10.0.200.11", 24)},
				"routes":     map[string]interface{}{"default": map[string]interface{}{"destination": "0.0.0.0/0", "gateway": "10.8.8.1", "interface": "bond1.200"}},
			}},
		}
		out := resolveNNCP(t, n, hosts)
		assertNNCP(t, out,
			[]string{"nmstate-host-node-a", "ip: 10.0.200.10", "nmstate-host-node-b", "ip: 10.0.0.11"},
			[]string{"ip: 10.0.0.10", "ip: 10.0.200.11", "10.9.9.1", "10.8.8.1",
				"nmstate-bond-mgmt", "nmstate-bond-storage", "nmstate-ethernet-eno1", "nmstate-ethernet-ens2f0"})
	})
	t.Run("per-host: a host's override ports join only that host's chain", func(t *testing.T) {
		// node-b's bond0 uses ens2f0/ens2f1 instead of eno1/eno2. node-a's storage NICs
		// (ens2f0/ens2f1, declared per host) must still render on node-a.
		n := baseNetworking("bond0.100")
		hosts := map[string]interface{}{
			"node-a": map[string]interface{}{"networking": map[string]interface{}{"interfaces": map[string]interface{}{
				"ens2f0": map[string]interface{}{"mac": "aa:bb:cc:00:00:01"},
			}}},
			"node-b": map[string]interface{}{"networking": map[string]interface{}{"interfaces": map[string]interface{}{
				"mgmt":   map[string]interface{}{"ports": []interface{}{"ens2f0", "ens2f1"}},
				"ens2f0": map[string]interface{}{"mac": "aa:bb:cc:00:00:02"},
			}}},
		}
		out := resolveNNCP(t, n, hosts)
		assertNNCP(t, out,
			[]string{"nmstate-host-node-a", "aa:bb:cc:00:00:01"},
			[]string{"nmstate-host-node-b", "aa:bb:cc:00:00:02"})
	})
}

// TestAutoshiftChart_Day2KeyAccepted: the cluster-install validator whitelists interface and
// route keys, so day2 must be allowed there.
func TestAutoshiftChart_Day2KeyAccepted(t *testing.T) {
	root := repoRoot(t)
	override := filepath.Join(t.TempDir(), "day2.yaml")
	if err := os.WriteFile(override, []byte(`clusters:
  my-cluster:
    config:
      networking:
        interfaces:
          mgmt:
            day2: true
        routes:
          default:
            day2: false
`), 0o600); err != nil {
		t.Fatal(err)
	}
	_, err := HelmTemplate(filepath.Join(root, "autoshift"),
		filepath.Join(root, "autoshift", "values", "global.yaml"),
		filepath.Join(root, "autoshift", "values", "clustersets", "hub.yaml"),
		filepath.Join(root, "autoshift", "values", "clusters", "_example-cluster-install-baremetal.yaml"),
		override)
	if err != nil {
		t.Fatalf("day2 on an interface/route must pass validation: %v", err)
	}
}
