//go:build integration

package resolver

import (
	"path/filepath"
	"strings"
	"testing"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	sigsyaml "sigs.k8s.io/yaml"
)

const (
	farChart          = "policies/stable/far"
	farESOSecretsName = "policy-far-eso-secrets"
	farESOReadyName   = "policy-far-eso-ready"
)

func renderFARChart(t *testing.T) string {
	t.Helper()
	raw, err := KustomizeBuild(filepath.Join(repoRoot(t), farChart))
	if err != nil {
		t.Fatalf("kustomize build: %v", err)
	}
	return raw
}

func renderedConfigCMFAR(t *testing.T, far map[string]interface{}) unstructured.Unstructured {
	t.Helper()
	cfgYAML, err := sigsyaml.Marshal(map[string]interface{}{"far": far})
	if err != nil {
		t.Fatalf("marshal rendered-config: %v", err)
	}
	return unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": "v1",
		"kind":       "ConfigMap",
		"metadata": map[string]interface{}{
			"name":      "lint-cluster.rendered-config",
			"namespace": "policies-autoshift",
		},
		"data": map[string]interface{}{"config": string(cfgYAML)},
	}}
}

func seedForFAR(t *testing.T, far map[string]interface{}) []unstructured.Unstructured {
	t.Helper()
	testdata, err := LoadTestResources(filepath.Join(repoRoot(t), "tools", "testdata"))
	if err != nil {
		t.Fatalf("LoadTestResources: %v", err)
	}
	return append([]unstructured.Unstructured{renderedConfigCMFAR(t, far)}, testdata...)
}

func farTemplateStub() []interface{} {
	return []interface{}{
		map[string]interface{}{
			"name":             "far-template-redfish",
			"agent":            "fence_redfish",
			"sharedSecretName": "bmc-shared-creds",
			"sharedparameters": map[string]interface{}{
				"--action": "reboot",
			},
			"nodeparameters": map[string]interface{}{
				"--ip": map[string]interface{}{
					"worker-0": "10.0.0.11",
				},
			},
		},
	}
}

// secretsMode=eso must emit ExternalSecrets into openshift-workload-availability with
// secretStoreRef pointing at hub-bootstrap-bmc (ClusterSecretStore), and must not copy from eso-shared.
func TestFAR_SecretsModeESO_EmitsExternalSecretStoreRef(t *testing.T) {
	raw := renderFARChart(t)
	selected := selectPolicies(t, raw, map[string]bool{farESOSecretsName: true})
	seed := seedForFAR(t, map[string]interface{}{
		"secretsMode": "eso",
		"secretStoreRef": map[string]interface{}{
			"name": "hub-bootstrap-bmc",
			"kind": "ClusterSecretStore",
		},
		"secrets": []interface{}{
			map[string]interface{}{
				"name": "bmc-shared-creds",
			},
			map[string]interface{}{
				"name": "bmc-worker-0-creds",
				"storeRef": map[string]interface{}{
					"name": "hub-bootstrap-bmc",
					"kind": "ClusterSecretStore",
				},
			},
		},
		"templates": farTemplateStub(),
	})
	out := resolveBoth(t, selected, seed)

	if !strings.Contains(out, "kind: ExternalSecret") {
		t.Fatalf("secretsMode=eso: expected ExternalSecret objects; not found in:\n%s", out)
	}
	if !strings.Contains(out, "name: bmc-shared-creds") {
		t.Errorf("secretsMode=eso: expected ExternalSecret name bmc-shared-creds")
	}
	if !strings.Contains(out, "name: bmc-worker-0-creds") {
		t.Errorf("secretsMode=eso: expected ExternalSecret name bmc-worker-0-creds")
	}
	if !strings.Contains(out, "namespace: openshift-workload-availability") {
		t.Errorf("secretsMode=eso: ExternalSecrets must land in openshift-workload-availability")
	}
	if !strings.Contains(out, "secretStoreRef:") {
		t.Fatalf("secretsMode=eso: expected secretStoreRef on ExternalSecret")
	}
	if !strings.Contains(out, "name: hub-bootstrap-bmc") {
		t.Errorf("secretsMode=eso: secretStoreRef.name must be hub-bootstrap-bmc")
	}
	if !strings.Contains(out, "kind: ClusterSecretStore") {
		t.Errorf("secretsMode=eso: secretStoreRef.kind must be ClusterSecretStore")
	}
	if !strings.Contains(out, "autoshift.io/far-secret") {
		t.Errorf("secretsMode=eso: ExternalSecrets must carry autoshift.io/far-secret")
	}
	if strings.Contains(out, "fromSecret") && strings.Contains(out, "eso-shared") {
		t.Errorf("secretsMode=eso: must not copy Secrets from eso-shared")
	}
}

// secretsMode=eso with an empty secrets list must fail loudly.
func TestFAR_SecretsModeESO_RequiresSecretsList(t *testing.T) {
	raw := renderFARChart(t)
	selected := selectPolicies(t, raw, map[string]bool{farESOSecretsName: true})
	seed := seedForFAR(t, map[string]interface{}{
		"secretsMode": "eso",
		"templates":   farTemplateStub(),
	})

	r, err := NewResolver(seed)
	if err != nil {
		t.Fatalf("NewResolver: %v", err)
	}
	hub := r.ResolvePolicy(selected, HubContext{ManagedClusterName: "lint-cluster"})
	joined := strings.Join(hub.Errors, "\n") + "\n" + hub.Resolved
	if !strings.Contains(joined, "far.secretsMode=eso requires config.far.secrets") {
		t.Fatalf("expected fail for empty far.secrets; got errors=%v resolved=\n%s", hub.Errors, hub.Resolved)
	}
}

func farReadyCondition(status, reason, message string) map[string]interface{} {
	return map[string]interface{}{
		"type":    "Ready",
		"status":  status,
		"reason":  reason,
		"message": message,
	}
}

func farClusterSecretStore(name, status, reason string) unstructured.Unstructured {
	return unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": "external-secrets.io/v1",
		"kind":       "ClusterSecretStore",
		"metadata":   map[string]interface{}{"name": name},
		"status": map[string]interface{}{
			"conditions": []interface{}{farReadyCondition(status, reason, "store validated")},
		},
	}}
}

func farExternalSecret(name, ns, status, reason string) unstructured.Unstructured {
	return unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": "external-secrets.io/v1",
		"kind":       "ExternalSecret",
		"metadata": map[string]interface{}{
			"name":      name,
			"namespace": ns,
		},
		"status": map[string]interface{}{
			"conditions": []interface{}{farReadyCondition(status, reason, "secret synced")},
		},
	}}
}

// policy-far-eso-ready must lookup configured stores/ExternalSecrets and require Ready/Valid
// and Ready/SecretSynced (spoke-side), not musthave on status.conditions.
func TestFAR_SecretsModeESO_ReadyGate_StoreAndExternalSecretConditions(t *testing.T) {
	raw := renderFARChart(t)
	selected := selectPolicies(t, raw, map[string]bool{farESOReadyName: true})
	far := map[string]interface{}{
		"secretsMode": "eso",
		"secretStoreRef": map[string]interface{}{
			"name": "hub-bootstrap-bmc",
			"kind": "ClusterSecretStore",
		},
		"secrets": []interface{}{
			map[string]interface{}{"name": "bmc-shared-creds"},
			map[string]interface{}{"name": "bmc-worker-0-creds"},
		},
		"templates": farTemplateStub(),
	}
	seed := append(seedForFAR(t, far),
		farClusterSecretStore("hub-bootstrap-bmc", "True", "Valid"),
		farExternalSecret("bmc-shared-creds", "openshift-workload-availability", "True", "SecretSynced"),
		farExternalSecret("bmc-worker-0-creds", "openshift-workload-availability", "True", "SecretSynced"),
	)
	out := resolveBoth(t, selected, seed)

	if !strings.Contains(out, "kind: ClusterSecretStore") {
		t.Fatalf("eso-ready: expected musthave evidence for ClusterSecretStore; not found in:\n%s", out)
	}
	if !strings.Contains(out, "name: hub-bootstrap-bmc") {
		t.Errorf("eso-ready: expected store name hub-bootstrap-bmc")
	}
	if !strings.Contains(out, "kind: ExternalSecret") {
		t.Fatalf("eso-ready: expected musthave evidence for ExternalSecret; not found in:\n%s", out)
	}
	if !strings.Contains(out, "name: bmc-shared-creds") {
		t.Errorf("eso-ready: expected ExternalSecret bmc-shared-creds")
	}
	if !strings.Contains(out, "name: bmc-worker-0-creds") {
		t.Errorf("eso-ready: expected ExternalSecret bmc-worker-0-creds")
	}
}

// policy-far-eso-ready must fail with live Ready status when the store is not Valid.
func TestFAR_SecretsModeESO_ReadyGate_FailsWhenStoreNotReady(t *testing.T) {
	raw := renderFARChart(t)
	selected := selectPolicies(t, raw, map[string]bool{farESOReadyName: true})
	far := map[string]interface{}{
		"secretsMode": "eso",
		"secretStoreRef": map[string]interface{}{
			"name": "hub-bootstrap-bmc",
			"kind": "ClusterSecretStore",
		},
		"secrets": []interface{}{
			map[string]interface{}{"name": "bmc-shared-creds"},
		},
		"templates": farTemplateStub(),
	}
	seed := append(seedForFAR(t, far),
		farClusterSecretStore("hub-bootstrap-bmc", "False", "InvalidProviderConfig"),
		farExternalSecret("bmc-shared-creds", "openshift-workload-availability", "True", "SecretSynced"),
	)

	r, err := NewResolver(seed)
	if err != nil {
		t.Fatalf("NewResolver: %v", err)
	}
	spokeR, err := NewSpokeResolver(seed)
	if err != nil {
		t.Fatalf("NewSpokeResolver: %v", err)
	}
	hub := r.ResolvePolicy(selected, HubContext{ManagedClusterName: "lint-cluster"})
	if len(hub.Errors) > 0 {
		t.Fatalf("hub resolution errors: %v", hub.Errors)
	}
	spoke := spokeR.ResolveSpokeTemplates(stripStringDefaults(hub.Resolved), HubContext{ManagedClusterName: "lint-cluster"})
	joined := strings.Join(spoke.Errors, "\n") + "\n" + spoke.Resolved
	if !strings.Contains(joined, "not Ready/Valid") {
		t.Fatalf("expected fail for store not Ready/Valid; got errors=%v resolved=\n%s", spoke.Errors, spoke.Resolved)
	}
	if !strings.Contains(joined, "InvalidProviderConfig") {
		t.Errorf("expected live reason InvalidProviderConfig in fail message; got %v", spoke.Errors)
	}
}
