//go:build integration

package resolver

import (
	"path/filepath"
	"strings"
	"testing"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	sigsyaml "sigs.k8s.io/yaml"

	"github.com/auto-shift/autoshiftv2/tools/internal/labels"
)

const nmstateChart = "policies/stable/nmstate"

func seedNMStateNetworking(t *testing.T, networking map[string]interface{}) []unstructured.Unstructured {
	t.Helper()
	cfgYAML, err := sigsyaml.Marshal(map[string]interface{}{"networking": networking})
	if err != nil {
		t.Fatalf("marshal rendered-config: %v", err)
	}
	cm := unrelatedConfigMapWithName("lint-cluster.rendered-config", map[string]interface{}{
		"config": string(cfgYAML),
	})
	testdata, err := LoadTestResources(filepath.Join(repoRoot(t), "tools", "testdata"))
	if err != nil {
		t.Fatalf("LoadTestResources: %v", err)
	}
	return append([]unstructured.Unstructured{cm}, testdata...)
}

func nmstateHubContext(t *testing.T) HubContext {
	t.Helper()
	declared, err := labels.ExtractDeclaredFromTree(filepath.Join(repoRoot(t), "autoshift", "values"), false)
	if err != nil {
		t.Fatalf("ExtractDeclaredFromTree: %v", err)
	}
	return HubContext{
		ManagedClusterName:   "lint-cluster",
		ManagedClusterLabels: BuildSyntheticLabels(declared),
	}
}

// OVS bridge ports may declare an in-bridge bond with balance-slb instead of
// attaching a Linux bond0 by string name.
func TestNMState_OVSBridge_BalanceSLB(t *testing.T) {
	raw, err := KustomizeBuild(filepath.Join(repoRoot(t), nmstateChart))
	if err != nil {
		t.Fatalf("KustomizeBuild: %v", err)
	}
	r, err := NewResolver(seedNMStateNetworking(t, map[string]interface{}{
		"interfaces": map[string]interface{}{
			"eno3": map[string]interface{}{"type": "ethernet", "name": "eno3", "state": "up", "ipv4": "disabled", "ipv6": "disabled"},
			"eno4": map[string]interface{}{"type": "ethernet", "name": "eno4", "state": "up", "ipv4": "disabled", "ipv6": "disabled"},
		},
		"ovsBridges": map[string]interface{}{
			"br-phy": map[string]interface{}{
				"name": "br-phy",
				"ports": []interface{}{
					map[string]interface{}{
						"name": "bond-data",
						"linkAggregation": map[string]interface{}{
							"mode":  "balance-slb",
							"ports": []interface{}{"eno3", "eno4"},
						},
					},
				},
			},
		},
		"ovnMappings": map[string]interface{}{
			"vm": map[string]interface{}{"localnet": "physnet-vm", "bridge": "br-phy"},
		},
	}))
	if err != nil {
		t.Fatalf("NewResolver: %v", err)
	}
	res := r.ResolvePolicy(raw, nmstateHubContext(t))
	nncpErr := ""
	for _, e := range res.Errors {
		if strings.HasPrefix(e, "policy-nmstate-nncp:") {
			nncpErr = e
		}
	}
	if nncpErr != "" {
		t.Fatalf("policy-nmstate-nncp should resolve: %s", nncpErr)
	}
	out := docNamed(t, res.Resolved, "policy-nmstate-nncp")
	for _, want := range []string{
		"name: br-phy",
		"name: bond-data",
		"mode: balance-slb",
		"name: eno3",
		"name: eno4",
		"localnet: physnet-vm",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("balance-slb NNCP missing %q", want)
		}
	}
}

func TestNMState_CUDN_EmitsAccessVLAN(t *testing.T) {
	raw, err := KustomizeBuild(filepath.Join(repoRoot(t), nmstateChart))
	if err != nil {
		t.Fatalf("KustomizeBuild: %v", err)
	}
	r, err := NewResolver(seedNMStateNetworking(t, map[string]interface{}{
		"cudns": map[string]interface{}{
			"vm": map[string]interface{}{
				"physicalNetworkName": "physnet-vm",
				"namespaceSelector": map[string]interface{}{
					"matchLabels": map[string]interface{}{"example.com/vm-net": "true"},
				},
				"vlans": []interface{}{
					map[string]interface{}{"id": 100},
				},
			},
		},
	}))
	if err != nil {
		t.Fatalf("NewResolver: %v", err)
	}
	res := r.ResolvePolicy(raw, nmstateHubContext(t))
	cudnErr := ""
	for _, e := range res.Errors {
		if strings.HasPrefix(e, "policy-nmstate-cudn:") {
			cudnErr = e
		}
	}
	if cudnErr != "" {
		t.Fatalf("policy-nmstate-cudn should resolve: %s", cudnErr)
	}
	out := docNamed(t, res.Resolved, "policy-nmstate-cudn")
	for _, want := range []string{
		"kind: ClusterUserDefinedNetwork",
		"name: vm-vlan-100",
		"physicalNetworkName: physnet-vm",
		"example.com/vm-net",
		"mode: Access",
		"id: 100",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("CUDN missing %q; got:\n%s", want, out)
		}
	}
}

func TestNMState_CUDN_RequiresNamespaceSelector(t *testing.T) {
	raw, err := KustomizeBuild(filepath.Join(repoRoot(t), nmstateChart))
	if err != nil {
		t.Fatalf("KustomizeBuild: %v", err)
	}
	r, err := NewResolver(seedNMStateNetworking(t, map[string]interface{}{
		"cudns": map[string]interface{}{
			"vm": map[string]interface{}{
				"physicalNetworkName": "physnet-vm",
				"vlans":               []interface{}{map[string]interface{}{"id": 100}},
			},
		},
	}))
	if err != nil {
		t.Fatalf("NewResolver: %v", err)
	}
	res := r.ResolvePolicy(raw, nmstateHubContext(t))
	joined := strings.Join(res.Errors, "\n")
	if !strings.Contains(joined, "namespaceSelector is required") {
		t.Fatalf("expected fail for missing namespaceSelector; got errors=%v", res.Errors)
	}
}
