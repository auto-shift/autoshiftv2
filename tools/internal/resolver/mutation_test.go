//go:build integration

package resolver

import (
	"encoding/json"
	"flag"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/auto-shift/autoshiftv2/tools/internal/labels"
	"k8s.io/klog"
)

// deepCloneConfigs returns a deep copy of ExampleConfigs via JSON round-trip.
func deepCloneConfigs(src *ExampleConfigs) *ExampleConfigs {
	b, _ := json.Marshal(src)
	var dst ExampleConfigs
	_ = json.Unmarshal(b, &dst)
	return &dst
}

// deepCloneDeclared returns a shallow copy of the declared map (values are
// immutable *labels.Declared pointers so a shallow copy is safe).
func deepCloneDeclared(src map[string]*labels.Declared) map[string]*labels.Declared {
	dst := make(map[string]*labels.Declared, len(src))
	for k, v := range src {
		dst[k] = v
	}
	return dst
}

// runMutated runs the full pipeline with a mutated ExampleConfigs and returns
// (resultsByPolicy, label-contract-report).
func runMutated(
	t *testing.T,
	root string,
	configs *ExampleConfigs,
	declared map[string]*labels.Declared,
	mutateLabels func(map[string]string),
) (map[string]ChartResult, *labels.Report) {
	t.Helper()

	policiesDir := filepath.Join(root, "policies")
	testdataDir := filepath.Join(root, "tools", "testdata")

	clusterName := "lint-cluster"
	syntheticLabels := BuildSyntheticLabels(declared)
	if mutateLabels != nil {
		mutateLabels(syntheticLabels)
	}
	ctx := HubContext{
		ManagedClusterName:   clusterName,
		ManagedClusterLabels: syntheticLabels,
	}

	syntheticCMs, err := GenerateSyntheticConfigMaps(configs, clusterName, "policies-autoshift")
	if err != nil {
		t.Fatalf("GenerateSyntheticConfigMaps: %v", err)
	}
	testResources, _ := LoadTestResources(testdataDir)
	seedResources := append(syntheticCMs, testResources...)

	r, err := NewResolver(seedResources)
	if err != nil {
		t.Fatalf("NewResolver: %v", err)
	}
	spokeR, err := NewSpokeResolver(seedResources)
	if err != nil {
		t.Fatalf("NewSpokeResolver: %v", err)
	}

	consumed, results, err := RunPipeline(policiesDir, ctx, nil, r, spokeR, declared, configs, testdataDir)
	if err != nil {
		t.Fatalf("RunPipeline: %v", err)
	}

	byPolicy := make(map[string]ChartResult, len(results))
	for _, res := range results {
		byPolicy[res.Policy] = res
	}

	allow := &labels.Allowlist{}
	report := labels.BuildReport(consumed, declared, allow)
	return byPolicy, &report
}

// TestPipeline_MutationSweep verifies that the CI pipeline catches specific
// gaps in _example.yaml. Each case introduces one deliberate defect and
// asserts that the pipeline surfaces the correct failure.
//
// This is the negative-test counterpart of TestPipeline_EndToEnd: it proves
// the detection mechanism works, not just that the current config is clean.
func TestPipeline_MutationSweep(t *testing.T) {
	// Suppress klog output — mutation cases intentionally trigger hub-resolution
	// errors which klog logs with full policy JSON. All assertions use t.Error,
	// so suppressing the library noise keeps the output readable.
	// klog v1 defaults to logtostderr=true which writes directly to os.Stderr,
	// bypassing SetOutput, so we must also raise the stderrthreshold to FATAL.
	klog.InitFlags(nil)
	flag.Set("logtostderr", "false")     //nolint:errcheck
	flag.Set("stderrthreshold", "FATAL") //nolint:errcheck
	klog.SetOutput(io.Discard)
	t.Cleanup(func() {
		flag.Set("logtostderr", "true")      //nolint:errcheck
		flag.Set("stderrthreshold", "ERROR") //nolint:errcheck
		klog.SetOutput(os.Stderr)
	})

	root := repoRoot(t)
	valuesDir := filepath.Join(root, "autoshift", "values")
	allowlistPath := filepath.Join(root, ".github", "label-lint-allowlist.yaml")

	// Load the baseline config once — each subtest clones and mutates it.
	baseConfigs, err := ExtractExampleConfigs(valuesDir)
	if err != nil {
		t.Fatalf("ExtractExampleConfigs: %v", err)
	}
	baseDeclared, err := labels.ExtractDeclaredFromTree(valuesDir, false)
	if err != nil {
		t.Fatalf("ExtractDeclaredFromTree: %v", err)
	}

	// Load the real allowlist so we don't flag known-exempt keys.
	allow, err := labels.LoadAllowlist(allowlistPath)
	if err != nil {
		allow = &labels.Allowlist{}
	}
	_ = allow // used inside subtests via report

	cases := []struct {
		name string
		// mutateConfigs modifies a deep clone of the base ExampleConfigs.
		mutateConfigs func(*ExampleConfigs)
		// mutateDeclared modifies a shallow clone of the base declared map.
		mutateDeclared func(map[string]*labels.Declared)
		// mutateLabels modifies the synthetic ManagedClusterLabels (keys carry the
		// autoshift.io/ prefix) after they are built from the declarations, so a case
		// can drive a label-dependent branch without changing what is declared.
		mutateLabels func(map[string]string)

		// Output assertions: pipeline must NOT contain this string for the given
		// policy (because the config that drives it was removed).
		expectAbsentInPolicy string
		expectAbsentString   string
		// expectPresentString must appear in the same policy after the mutation, for a
		// mutation that should switch a policy to an alternate branch rather than remove
		// output.
		expectPresentString string

		// Resolution error: the policy should have ResolveOK=false (hub template
		// resolution error), which surfaces the missing/broken config condition.
		expectResolutionError bool

		// Spoke resolution error: a managed-cluster template (a plain {{ }} block, which
		// the spoke pass resolves) must fail with a message containing this text. A
		// managed-side fail does not set ResolveOK=false; it is recorded in SpokeWarns,
		// so expectResolutionError cannot see it.
		expectSpokeErrorContaining string

		// Route assertion: at least one destination line must be empty / <no value>.
		expectEmptyDestination bool

		// Label contract assertion: this key must appear in report.Missing.
		expectMissingLabel string
	}{
		{
			name: "remove ovsBridges → no ovs-bridge NNCP rendered",
			mutateConfigs: func(cfg *ExampleConfigs) {
				net := hubNetworking(cfg)
				delete(net, "ovsBridges")
			},
			expectAbsentInPolicy: "stable/nmstate",
			expectAbsentString:   "type: ovs-bridge",
		},
		{
			name: "remove ovnMappings → no bridge-mappings rendered",
			mutateConfigs: func(cfg *ExampleConfigs) {
				net := hubNetworking(cfg)
				delete(net, "ovnMappings")
			},
			expectAbsentInPolicy: "stable/nmstate",
			expectAbsentString:   "bridge-mappings",
		},
		{
			// The merged profile carries networking.brEx from the ovs-bond example. An OVS
			// bridge named br-ex there would take br-ex from the node, so the policy must fail.
			name: "ovsBridges entry on br-ex with networking.brEx → policy resolution error",
			mutateConfigs: func(cfg *ExampleConfigs) {
				net := hubNetworking(cfg)
				bridges, _ := net["ovsBridges"].(map[string]interface{})
				if bridges == nil {
					bridges = map[string]interface{}{}
					net["ovsBridges"] = bridges
				}
				bridges["br-ex"] = map[string]interface{}{"name": "br-ex", "ports": []interface{}{"bond0"}}
			},
			expectAbsentInPolicy:  "stable/nmstate",
			expectResolutionError: true,
		},
		{
			name: "wrong route key (dest instead of destination) → empty destination",
			mutateConfigs: func(cfg *ExampleConfigs) {
				net := hubNetworking(cfg)
				routes, _ := net["routes"].(map[string]interface{})
				for id, rv := range routes {
					route, _ := rv.(map[string]interface{})
					if dest, ok := route["destination"]; ok {
						route["dest"] = dest
						delete(route, "destination")
						routes[id] = route
					}
				}
			},
			expectAbsentInPolicy:   "stable/nmstate",
			expectEmptyDestination: true,
		},
		{
			name: "nodeFeatureRules map entry enabled: false → its rules not rendered, NodeFeatureRule mustnothave",
			mutateConfigs: func(cfg *ExampleConfigs) {
				rules := nfdRules(cfg).(map[string]interface{})
				rules["amd-gpu"].(map[string]interface{})["enabled"] = false
			},
			expectAbsentInPolicy: "stable/node-feature-discovery",
			expectAbsentString:   "amd gpu present",
			expectPresentString:  "complianceType: mustnothave",
		},
		{
			name: "nodeFeatureRules in list form → still renders one NodeFeatureRule per entry",
			mutateConfigs: func(cfg *ExampleConfigs) {
				rules := nfdRules(cfg).(map[string]interface{})
				nvidia := rules["nvidia-gpu"].(map[string]interface{})
				nfdConfig(cfg)["nodeFeatureRules"] = []interface{}{
					map[string]interface{}{"name": "nvidia-gpu-list", "rules": nvidia["rules"]},
				}
			},
			expectAbsentInPolicy: "stable/node-feature-discovery",
			expectAbsentString:   "name: 'amd-gpu'",
			expectPresentString:  "name: 'nvidia-gpu-list'",
		},
		{
			name: "nodeFeatureRules map entry without rules → policy resolution error",
			mutateConfigs: func(cfg *ExampleConfigs) {
				rules := nfdRules(cfg).(map[string]interface{})
				rules["no-rules"] = map[string]interface{}{"enabled": true}
			},
			expectAbsentInPolicy:  "stable/node-feature-discovery",
			expectResolutionError: true,
		},
		{
			name: "nodeFeatureRules name that is not a Kubernetes object name → policy resolution error",
			mutateConfigs: func(cfg *ExampleConfigs) {
				rules := nfdRules(cfg).(map[string]interface{})
				rules["Bad_Name"] = rules["nvidia-gpu"]
			},
			expectAbsentInPolicy:  "stable/node-feature-discovery",
			expectResolutionError: true,
		},
		{
			name: "remove disconnected catalogs → no CatalogSource rendered",
			mutateConfigs: func(cfg *ExampleConfigs) {
				disc, _ := cfg.HubConfig["disconnected"].(map[string]interface{})
				delete(disc, "catalogs")
			},
			expectAbsentInPolicy: "stable/disconnected-mirror",
			expectAbsentString:   "CatalogSource",
		},
		{
			// Disconnected clusters must have mirrorRegistry configured — a missing
			// mirrorRegistry is a misconfiguration that should surface as a hub
			// template resolution error rather than silently deploying empty policies.
			name: "remove mirror registry → policy resolution error (misconfigured disconnected cluster)",
			mutateConfigs: func(cfg *ExampleConfigs) {
				disc, _ := cfg.HubConfig["disconnected"].(map[string]interface{})
				delete(disc, "mirrorRegistry")
			},
			expectAbsentInPolicy:  "stable/disconnected-mirror",
			expectResolutionError: true,
		},
		{
			// A leaf label: nothing in the examples extends it, so pass b reaches it
			// by the simplest route.
			name: "remove compliance-auto-remediate declaration → contract Missing violation",
			mutateDeclared: func(declared map[string]*labels.Declared) {
				delete(declared, "compliance-auto-remediate")
			},
			expectMissingLabel: "compliance-auto-remediate",
		},
		{
			// Also a leaf label (no workload-partitioning-* in the examples).
			name: "remove workload-partitioning declaration → contract Missing violation",
			mutateDeclared: func(declared map[string]*labels.Declared) {
				delete(declared, "workload-partitioning")
			},
			expectMissingLabel: "workload-partitioning",
		},
		{
			// A label that other declared labels extend, which is the case the two above
			// deliberately avoid: odf-source, odf-channel and the rest all start with
			// "odf-". Only a numbered family (odf-1) may silence its stem, so an
			// undeclared or misspelled label of this shape still has to be reported.
			name: "remove odf declaration → contract Missing violation despite odf-* sub-labels",
			mutateDeclared: func(declared map[string]*labels.Declared) {
				delete(declared, "odf")
			},
			expectMissingLabel: "odf",
		},
		{
			// Managed-side fail: the htpasswd OAuth policy refuses a provider name that a
			// non-HTPasswd identity provider already uses. tools/testdata has an LDAP
			// provider named corp-ldap, so naming an htpasswd provider corp-ldap must fail in
			// the spoke pass.
			name: "htpasswd provider named like an existing LDAP provider → spoke resolution error",
			mutateConfigs: func(cfg *ExampleConfigs) {
				h, _ := cfg.HubConfig["htpasswd"].(map[string]interface{})
				h["providers"] = []interface{}{
					map[string]interface{}{"name": "corp-ldap", "secretName": "cluster-admins-htpass"},
				}
			},
			expectAbsentInPolicy:       "stable/htpasswd",
			expectSpokeErrorContaining: "already used by a non-HTPasswd identity provider",
		},
		{
			// Label-driven: every operator-install kustomization switches its CatalogSource
			// to <source>-<mirror-catalog-suffix> when disconnected-mirror is 'true', which
			// the example values set. With the label off, the plain catalog must come back.
			name: "disconnected-mirror label 'false' → operator source drops the mirror suffix",
			mutateLabels: func(l map[string]string) {
				l["autoshift.io/disconnected-mirror"] = "false"
			},
			expectAbsentInPolicy: "stable/lvm",
			expectAbsentString:   "source: redhat-operators-mirror",
			expectPresentString:  "source: redhat-operators",
		},
		{
			// Label-driven, managed-side: the storage MachineSet readiness check is wrapped in
			// a guard on storage-nodes-provider, because bare-metal storage nodes have no
			// MachineSet. With 'baremetal' the check must not render.
			name: "storage-nodes-provider label 'baremetal' → MachineSet readiness check not rendered",
			mutateLabels: func(l map[string]string) {
				l["autoshift.io/storage-nodes-provider"] = "baremetal"
			},
			expectAbsentInPolicy: "stable/storage-nodes",
			expectAbsentString:   "readyReplicas:",
		},
		{
			// Label-driven, hub-side: aap-noobaa-s3-storage adds the NooBaa-backed S3 fragment
			// to the AnsibleAutomationPlatform spec. The example values leave it off, so this
			// fragment is otherwise never rendered.
			name: "aap-noobaa-s3-storage label 'true' → AAP instance gets the NooBaa S3 secret",
			mutateLabels: func(l map[string]string) {
				l["autoshift.io/aap-noobaa-s3-storage"] = "true"
			},
			expectAbsentInPolicy: "stable/ansible-automation-platform",
			expectPresentString:  "object_storage_s3_secret: s3-aap-odf",
		},
	}

	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			cfg := deepCloneConfigs(baseConfigs)
			decl := deepCloneDeclared(baseDeclared)

			if tc.mutateConfigs != nil {
				tc.mutateConfigs(cfg)
			}
			if tc.mutateDeclared != nil {
				tc.mutateDeclared(decl)
			}

			byPolicy, report := runMutated(t, root, cfg, decl, tc.mutateLabels)

			// --- output absence check ---
			if tc.expectAbsentInPolicy != "" {
				res, ok := byPolicy[tc.expectAbsentInPolicy]
				if !ok {
					t.Fatalf("policy %s not found in results", tc.expectAbsentInPolicy)
				}
				if res.Err != nil {
					t.Fatalf("policy %s had helm error: %v", tc.expectAbsentInPolicy, res.Err)
				}

				if tc.expectResolutionError {
					if res.ResolveOK {
						t.Errorf("expected hub resolution error for %s after mutation, but ResolveOK=true — missing config not detected",
							tc.expectAbsentInPolicy)
					} else {
						t.Logf("PASS: %s correctly has resolution error after mutation (ResolveOK=false)", tc.expectAbsentInPolicy)
					}
				}

				if tc.expectSpokeErrorContaining != "" {
					found := false
					for _, w := range res.SpokeWarns {
						if strings.Contains(w, tc.expectSpokeErrorContaining) {
							found = true
							break
						}
					}
					if !found {
						t.Errorf("expected a spoke resolution error containing %q for %s after mutation, got %d spoke warnings without it",
							tc.expectSpokeErrorContaining, tc.expectAbsentInPolicy, len(res.SpokeWarns))
					} else {
						t.Logf("PASS: %s correctly has a spoke resolution error containing %q", tc.expectAbsentInPolicy, tc.expectSpokeErrorContaining)
					}
				}

				if tc.expectAbsentString != "" {
					if strings.Contains(res.ResolvedYAML, tc.expectAbsentString) {
						t.Errorf("mutation did not suppress %q in %s — config removal was not detected",
							tc.expectAbsentString, tc.expectAbsentInPolicy)
					} else {
						t.Logf("PASS: %q correctly absent from %s after mutation", tc.expectAbsentString, tc.expectAbsentInPolicy)
					}
				}

				if tc.expectPresentString != "" {
					if !strings.Contains(res.ResolvedYAML, tc.expectPresentString) {
						t.Errorf("%q missing from %s after mutation — the alternate branch did not render",
							tc.expectPresentString, tc.expectAbsentInPolicy)
					} else {
						t.Logf("PASS: %q correctly present in %s after mutation", tc.expectPresentString, tc.expectAbsentInPolicy)
					}
				}

				if tc.expectEmptyDestination {
					found := false
					for _, line := range strings.Split(res.ResolvedYAML, "\n") {
						bare := strings.TrimPrefix(strings.TrimSpace(line), "- ")
						if bare == "destination:" || bare == "destination: <no value>" ||
							bare == "destination: \"\"" || bare == "destination: ''" {
							found = true
							break
						}
					}
					if !found {
						t.Errorf("mutation did not produce empty destination in %s — key mismatch not detected",
							tc.expectAbsentInPolicy)
					} else {
						t.Logf("PASS: empty destination correctly detected in %s after mutation", tc.expectAbsentInPolicy)
					}
				}
			}

			// --- label contract check ---
			if tc.expectMissingLabel != "" {
				found := false
				for _, entry := range report.Missing {
					if entry.Key == tc.expectMissingLabel {
						found = true
						break
					}
				}
				if !found {
					t.Errorf("label %q not in report.Missing — declaration removal was not detected", tc.expectMissingLabel)
				} else {
					t.Logf("PASS: label %q correctly in report.Missing after declaration removed", tc.expectMissingLabel)
				}
			}
		})
	}
}

// nfdConfig returns the config.nodeFeatureDiscovery map inside HubConfig.
func nfdConfig(cfg *ExampleConfigs) map[string]interface{} {
	nfd, _ := cfg.HubConfig["nodeFeatureDiscovery"].(map[string]interface{})
	return nfd
}

// nfdRules returns config.nodeFeatureDiscovery.nodeFeatureRules, in whichever form it is.
func nfdRules(cfg *ExampleConfigs) interface{} {
	return nfdConfig(cfg)["nodeFeatureRules"]
}

// hubNetworking is a helper that extracts (or creates) the networking map
// inside HubConfig, for use in mutation functions.
func hubNetworking(cfg *ExampleConfigs) map[string]interface{} {
	if cfg.HubConfig == nil {
		cfg.HubConfig = map[string]interface{}{}
	}
	net, _ := cfg.HubConfig["networking"].(map[string]interface{})
	if net == nil {
		net = map[string]interface{}{}
		cfg.HubConfig["networking"] = net
	}
	return net
}
