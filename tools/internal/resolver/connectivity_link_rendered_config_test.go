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

// TestConnectivityLink_RenderedConfigKey guards the version pin in
// policy-rhcl-operator-install.
//
// fromConfigMap returns "" when the ConfigMap exists without the requested key
// (docs/policy-behavior.md), so a bare `| default "{}"` turns a rendered-config
// that has lost its config key into label mode: the policy stays Compliant
// while a configured version pin is discarded and the Automatic subscription
// can upgrade past it. The template now fails on that state with a message
// naming the ConfigMap and namespace, keeps label mode for a config key that
// exists but is empty, and keeps fromConfigMap's own failure for a missing
// ConfigMap.
//
// Rendering cannot catch any of this: every case here resolves to valid YAML.
// The chart is rendered once and each case resolves it against a hub holding
// only the rendered-config ConfigMap that case describes, so the resolution
// error and the rendered startingCSV are asserted directly.
func TestConnectivityLink_RenderedConfigKey(t *testing.T) {
	root := repoRoot(t)
	rendered, err := KustomizeBuild(filepath.Join(root, "policies", "stable", "connectivity-link"))
	if err != nil {
		t.Fatalf("KustomizeBuild: %v", err)
	}

	declared, err := labels.ExtractDeclaredFromTree(filepath.Join(root, "autoshift", "values"), false)
	if err != nil {
		t.Fatalf("ExtractDeclaredFromTree: %v", err)
	}
	lbls := BuildSyntheticLabels(declared)
	lbls["autoshift.io/connectivity-link-version"] = "rhcl-operator.v1.5.0"
	ctx := HubContext{ManagedClusterName: "lint-cluster", ManagedClusterLabels: lbls}

	// renderedConfig seeds the one ConfigMap the version pin reads. The policy
	// namespace must match the ${POLICY_NAMESPACE} KustomizeBuild substitutes.
	renderedConfig := func(data map[string]interface{}) []unstructured.Unstructured {
		return []unstructured.Unstructured{unrelatedConfigMapWithName("lint-cluster.rendered-config", data)}
	}

	cases := []struct {
		name       string
		seed       []unstructured.Unstructured
		wantErr    string   // required substring of the resolution errors; empty: must resolve
		wantSubs   []string // substrings policy-rhcl-operator-install must render
		wantAbsent []string // substrings it must not render
	}{
		{
			name:    "ConfigMap without a config key fails naming the ConfigMap and namespace",
			seed:    renderedConfig(map[string]interface{}{"other": "value"}),
			wantErr: "error calling fail: ConfigMap lint-cluster.rendered-config in policies-autoshift has no config key",
		},
		{
			// A hub always has the v1 ConfigMap kind installed, so seed an
			// unrelated ConfigMap: the fake API server registers the kind, and the
			// missing named object makes lookup return nil the way a live hub does
			// instead of the fake client's "resource not installed" error.
			// fromConfigMap then fails on its own, naming the ConfigMap.
			name:    "missing ConfigMap keeps the fromConfigMap failure",
			seed:    []unstructured.Unstructured{unrelatedConfigMap()},
			wantErr: "failed getting the ConfigMap lint-cluster.rendered-config",
		},
		{
			name:     "empty config value falls through to label mode",
			seed:     renderedConfig(map[string]interface{}{"config": ""}),
			wantSubs: []string{"rhcl-operator.v1.5.0"},
		},
		{
			name:     "config without a connectivity-link section falls through to label mode",
			seed:     renderedConfig(map[string]interface{}{"config": "clusterSet: hub\n"}),
			wantSubs: []string{"rhcl-operator.v1.5.0"},
		},
		{
			name: "config mode wins over the label",
			seed: renderedConfig(map[string]interface{}{
				"config": "connectivity-link:\n  versions:\n    - rhcl-operator.v1.9.0\n  startingCSV: rhcl-operator.v1.9.0\n",
			}),
			wantSubs:   []string{"rhcl-operator.v1.9.0"},
			wantAbsent: []string{"rhcl-operator.v1.5.0"},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r, err := NewResolver(tc.seed)
			if err != nil {
				t.Fatalf("NewResolver: %v", err)
			}
			res := r.ResolvePolicy(rendered, ctx)
			// Each error names its policy ("<policy>: <error>"), so match the
			// operator-install one specifically: kuadrant and authorino fail with
			// their own has-no-config-key messages whenever the config value is
			// empty, with or without the guard under test.
			installErr := ""
			for _, e := range res.Errors {
				if strings.HasPrefix(e, "policy-rhcl-operator-install: ") {
					installErr = e
				}
			}
			if tc.wantErr != "" {
				if !strings.Contains(installErr, tc.wantErr) {
					t.Fatalf("operator-install should fail with %q, got errors:\n%s", tc.wantErr, strings.Join(res.Errors, "\n"))
				}
				return
			}
			if installErr != "" {
				t.Fatalf("operator-install should resolve, got: %s", installErr)
			}
			install := docNamed(t, res.Resolved, "policy-rhcl-operator-install")
			for _, want := range tc.wantSubs {
				if !strings.Contains(install, want) {
					t.Fatalf("operator-install should render %q, got:\n%s", want, install)
				}
			}
			for _, absent := range tc.wantAbsent {
				if strings.Contains(install, absent) {
					t.Fatalf("operator-install should not render %q, got:\n%s", absent, install)
				}
			}
		})
	}
}

// unrelatedConfigMap is a ConfigMap that exists on the hub but is not the one
// the version pin reads, so a missing <cluster>.rendered-config is modeled the
// way a live API server reports it: the kind is installed, the object is not.
func unrelatedConfigMap() unstructured.Unstructured {
	return unrelatedConfigMapWithName("cluster-set-config.hub", map[string]interface{}{"config": "{}"})
}

func unrelatedConfigMapWithName(name string, data map[string]interface{}) unstructured.Unstructured {
	return unstructured.Unstructured{
		Object: map[string]interface{}{
			"apiVersion": "v1",
			"kind":       "ConfigMap",
			"metadata": map[string]interface{}{
				"name":      name,
				"namespace": "policies-autoshift",
			},
			"data": data,
		},
	}
}

// docNamed returns the resolved document whose metadata.name is name, matching
// the field rather than any mention of the name (generated dependencies
// annotations carry other policies' names).
func docNamed(t *testing.T, resolved, name string) string {
	t.Helper()
	for _, doc := range splitYAMLDocuments(resolved) {
		var obj map[string]interface{}
		if err := sigsyaml.Unmarshal([]byte(doc), &obj); err != nil {
			continue
		}
		if got, _ := nestedString(obj, "metadata", "name"); got == name {
			return doc
		}
	}
	t.Fatalf("no document named %s in the resolved output:\n%s", name, resolved)
	return ""
}
