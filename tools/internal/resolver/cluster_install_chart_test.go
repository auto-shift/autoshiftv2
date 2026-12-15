//go:build integration

package resolver

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"sigs.k8s.io/yaml"
)

// TestClusterInstallChart_AutoshiftAdapter renders the cluster-install component chart in AutoShift
// mode (the CI fixture) with an override, and checks what the adapter passes through.
func TestClusterInstallChart_AutoshiftAdapter(t *testing.T) {
	root := repoRoot(t)
	chart := filepath.Join(root, "components", "cluster-install")
	override := filepath.Join(t.TempDir(), "override.yaml")
	if err := os.WriteFile(override, []byte(`autoshift:
  config:
    networking:
      interfaces:
        vm-bridge: { type: linux-bridge, name: br-vm, ports: [enp6s0], ipv4: disabled }
    clusterInstall:
      argocd:
        commonLabels:
          team: edge
          autoshift.io/metallb: 'true'
`), 0o600); err != nil {
		t.Fatal(err)
	}
	out, err := HelmTemplate(chart, filepath.Join(chart, "ci", "autoshift-sno-lacp.yaml"), override)
	if err != nil {
		t.Fatalf("helm template: %v", err)
	}

	var mcLabels map[string]interface{}
	for _, doc := range strings.Split(out, "\n---") {
		var obj map[string]interface{}
		if err := yaml.Unmarshal([]byte(doc), &obj); err != nil || obj == nil {
			continue
		}
		kind, _ := obj["kind"].(string)
		if kind == "NMStateConfig" && strings.Contains(doc, "br-vm") {
			t.Errorf("linux-bridge interfaces are day-2 only and must not reach the install network (NMStateConfig)")
		}
		if kind == "ManagedCluster" {
			md, _ := obj["metadata"].(map[string]interface{})
			mcLabels, _ = md["labels"].(map[string]interface{})
		}
	}
	if mcLabels == nil {
		t.Fatal("no ManagedCluster rendered")
	}
	// autoshift.io/* labels belong to the cluster-labels policy; only the ownership labels, which the
	// cluster-install policies need from the moment the ManagedCluster exists, are set here.
	for k := range mcLabels {
		if strings.HasPrefix(k, "autoshift.io/") && k != "autoshift.io/owning-namespace" && k != "autoshift.io/owning-deployment" {
			t.Errorf("ManagedCluster carries %s: autoshift.io/* labels are stamped by the cluster-labels policy", k)
		}
	}
	for _, k := range []string{"autoshift.io/owning-namespace", "autoshift.io/owning-deployment", "team"} {
		if _, ok := mcLabels[k]; !ok {
			t.Errorf("ManagedCluster is missing label %s", k)
		}
	}
}
