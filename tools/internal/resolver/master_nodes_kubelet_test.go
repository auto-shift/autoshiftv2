//go:build integration

package resolver

import (
	"path/filepath"
	"strings"
	"testing"

	"github.com/auto-shift/autoshiftv2/tools/internal/labels"
	"gopkg.in/yaml.v3"
)

// TestMasterNodesKubeletPlacement checks two runtime facts the render suite does not:
// autoSizingReserved is a KubeletConfig spec field, and evictionHard on the master pool
// keeps the disk thresholds while policy-kubelet-eviction stops asserting master (no automatic
// teardown; leftover autoshift-eviction-master is an operator delete).
func TestMasterNodesKubeletPlacement(t *testing.T) {
	root := repoRoot(t)
	valuesDir := filepath.Join(root, "autoshift", "values")
	testdataDir := filepath.Join(root, "tools", "testdata")

	declared, err := labels.ExtractDeclaredFromTree(valuesDir, false)
	if err != nil {
		t.Fatalf("ExtractDeclaredFromTree: %v", err)
	}
	ctx := HubContext{
		ManagedClusterName:   "lint-cluster",
		ManagedClusterLabels: BuildSyntheticLabels(declared),
	}
	configs, err := ExtractExampleConfigs(valuesDir)
	if err != nil {
		t.Fatalf("ExtractExampleConfigs: %v", err)
	}
	cms, err := GenerateSyntheticConfigMaps(configs, ctx.ManagedClusterName, "policies-autoshift")
	if err != nil {
		t.Fatalf("GenerateSyntheticConfigMaps: %v", err)
	}
	stubs, err := LoadTestResources(testdataDir)
	if err != nil {
		t.Fatalf("LoadTestResources: %v", err)
	}
	seed := append(cms, stubs...)
	hubR, err := NewResolver(seed)
	if err != nil {
		t.Fatalf("NewResolver: %v", err)
	}
	spokeR, err := NewSpokeResolver(seed)
	if err != nil {
		t.Fatalf("NewSpokeResolver: %v", err)
	}

	masterRaw, err := KustomizeBuild(filepath.Join(root, "policies", "stable", "master-nodes"))
	if err != nil {
		t.Fatalf("kustomize master-nodes: %v", err)
	}
	master := resolveMasterNodesBoth(t, hubR, spokeR, masterRaw, ctx)
	obj := kubeletSpec(t, master, "master-node-config")
	if obj["autoSizingReserved"] != true {
		t.Errorf("spec.autoSizingReserved = %#v, want true", obj["autoSizingReserved"])
	}
	kubelet, _ := obj["kubeletConfig"].(map[string]any)
	if kubelet == nil {
		t.Fatal("spec.kubeletConfig missing")
	}
	if _, ok := kubelet["autoSizingReserved"]; ok {
		t.Errorf("autoSizingReserved is set under kubeletConfig: %#v", kubelet["autoSizingReserved"])
	}
	eviction, _ := kubelet["evictionHard"].(map[string]any)
	if eviction == nil {
		t.Fatal("kubeletConfig.evictionHard missing")
	}
	for _, key := range []string{"imagefs.available", "imagefs.inodesFree", "nodefs.available", "nodefs.inodesFree", "memory.available"} {
		if _, ok := eviction[key]; !ok {
			t.Errorf("evictionHard missing %s: %#v", key, eviction)
		}
	}
	if eviction["memory.available"] != "500Mi" {
		t.Errorf("memory.available = %#v, want 500Mi", eviction["memory.available"])
	}
	for _, key := range []string{"imagefs.available", "imagefs.inodesFree", "nodefs.available", "nodefs.inodesFree"} {
		if eviction[key] == "" {
			t.Errorf("evictionHard %s is empty", key)
		}
	}

	evictRaw, err := KustomizeBuild(filepath.Join(root, "policies", "stable", "manual-remediations"))
	if err != nil {
		t.Fatalf("kustomize manual-remediations: %v", err)
	}
	disabled := ctx
	disabled.ManagedClusterLabels = copyLabels(ctx.ManagedClusterLabels)
	disabled.ManagedClusterLabels["autoshift.io/master-nodes"] = "false"
	shared := resolveMasterNodesBoth(t, hubR, spokeR, evictRaw, disabled)
	if !hasKubeletTemplate(shared, "autoshift-eviction-master", "musthave") {
		t.Fatal("kubelet-eviction dropped master while master-nodes is disabled")
	}
	if hasKubeletTemplate(shared, "autoshift-eviction-master", "mustnothave") {
		t.Fatal("kubelet-eviction mustnothave-tears down master while master-nodes is disabled")
	}

	owned := ctx
	owned.ManagedClusterLabels = copyLabels(ctx.ManagedClusterLabels)
	owned.ManagedClusterLabels["autoshift.io/master-nodes"] = "true"
	sole := resolveMasterNodesBoth(t, hubR, spokeR, evictRaw, owned)
	if hasKubeletTemplate(sole, "autoshift-eviction-master", "musthave") {
		t.Fatal("kubelet-eviction still writes master while master-nodes owns evictionHard")
	}
	if hasKubeletTemplate(sole, "autoshift-eviction-master", "mustnothave") {
		t.Fatal("kubelet-eviction mustnothave-tears down master on ownership transfer; transfer is operator-controlled")
	}
	if !hasKubeletTemplate(sole, "autoshift-eviction-worker", "musthave") {
		t.Fatal("kubelet-eviction dropped a pool other than master")
	}
}

func resolveMasterNodesBoth(t *testing.T, hubR, spokeR *Resolver, raw string, ctx HubContext) string {
	t.Helper()
	hub := hubR.ResolvePolicy(raw, ctx)
	if len(hub.Errors) > 0 {
		t.Fatalf("hub resolve: %s", strings.Join(hub.Errors, "\n"))
	}
	spoke := spokeR.ResolveSpokeTemplates(hub.Resolved, ctx)
	if len(spoke.Errors) > 0 {
		t.Fatalf("spoke resolve: %s", strings.Join(spoke.Errors, "\n"))
	}
	return spoke.Resolved
}

func kubeletSpec(t *testing.T, resolved, name string) map[string]any {
	t.Helper()
	for _, item := range objectTemplates(t, resolved) {
		od, _ := item["objectDefinition"].(map[string]any)
		meta, _ := od["metadata"].(map[string]any)
		if meta["name"] != name {
			continue
		}
		spec, _ := od["spec"].(map[string]any)
		if spec == nil {
			t.Fatalf("%s has no spec", name)
		}
		return spec
	}
	t.Fatalf("object %s not found", name)
	return nil
}

func hasKubeletTemplate(resolved, name, complianceType string) bool {
	dec := yaml.NewDecoder(strings.NewReader(resolved))
	for {
		var doc map[string]any
		if err := dec.Decode(&doc); err != nil {
			return false
		}
		if doc["kind"] != "Policy" {
			continue
		}
		spec, _ := doc["spec"].(map[string]any)
		templates, _ := spec["policy-templates"].([]any)
		for _, pt := range templates {
			ptm, _ := pt.(map[string]any)
			od, _ := ptm["objectDefinition"].(map[string]any)
			odSpec, _ := od["spec"].(map[string]any)
			raw, _ := odSpec["object-templates-raw"].(string)
			var items []map[string]any
			if yaml.Unmarshal([]byte(raw), &items) != nil {
				continue
			}
			for _, item := range items {
				obj, _ := item["objectDefinition"].(map[string]any)
				meta, _ := obj["metadata"].(map[string]any)
				if meta["name"] != name {
					continue
				}
				if item["complianceType"] == complianceType {
					return true
				}
			}
		}
	}
}

func objectTemplates(t *testing.T, resolved string) []map[string]any {
	t.Helper()
	dec := yaml.NewDecoder(strings.NewReader(resolved))
	var items []map[string]any
	for {
		var doc map[string]any
		if err := dec.Decode(&doc); err != nil {
			break
		}
		if doc["kind"] != "Policy" {
			continue
		}
		spec, _ := doc["spec"].(map[string]any)
		templates, _ := spec["policy-templates"].([]any)
		for _, pt := range templates {
			ptm, _ := pt.(map[string]any)
			od, _ := ptm["objectDefinition"].(map[string]any)
			odSpec, _ := od["spec"].(map[string]any)
			raw, _ := odSpec["object-templates-raw"].(string)
			var parsed []map[string]any
			if err := yaml.Unmarshal([]byte(raw), &parsed); err != nil {
				t.Fatalf("object-templates-raw is not a list: %v\n%s", err, raw)
			}
			items = append(items, parsed...)
		}
	}
	return items
}

func copyLabels(in map[string]string) map[string]string {
	out := make(map[string]string, len(in))
	for k, v := range in {
		out[k] = v
	}
	return out
}
