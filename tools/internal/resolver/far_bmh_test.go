//go:build integration

package resolver

import (
	"strings"
	"testing"
)

const farRemediationManagedName = "policy-far-remediation-templates-managed"

// autoNodeIPsFromBMH must fill --ip, --ipport, and --systems-uri from BareMetalHost
// spec.bmc.address (host, optional :port, and path after the host).
func TestFAR_AutoNodeIPsFromBMH_FillsIPPortAndSystemsURI(t *testing.T) {
	raw := renderFARChart(t)
	selected := selectPolicies(t, raw, map[string]bool{farRemediationManagedName: true})
	far := map[string]interface{}{
		"sharedSecretName": "bmc-shared-creds",
		"templates": []interface{}{
			map[string]interface{}{
				"name":               "far-template-redfish",
				"agent":              "fence_redfish",
				"autoNodeIPsFromBMH": true,
				"sharedparameters": map[string]interface{}{
					"--action":       "reboot",
					"--ssl-insecure": "",
				},
			},
		},
	}
	out := resolveBoth(t, selected, seedForFAR(t, far))

	if !strings.Contains(out, `"--ip"`) {
		t.Fatalf("autoNodeIPsFromBMH: expected --ip in nodeparameters; got:\n%s", out)
	}
	if !strings.Contains(out, "10.0.0.11") || !strings.Contains(out, "10.0.0.12") {
		t.Errorf("autoNodeIPsFromBMH: expected BMC hosts from BareMetalHost addresses")
	}
	if !strings.Contains(out, `"--ipport"`) || !strings.Contains(out, `"9000"`) {
		t.Errorf("autoNodeIPsFromBMH: expected --ipport 9000 for the address with an explicit port")
	}
	if !strings.Contains(out, `"--systems-uri"`) {
		t.Fatalf("autoNodeIPsFromBMH: expected --systems-uri from BMC address paths; got:\n%s", out)
	}
	if !strings.Contains(out, `/redfish/v1/Systems/1`) {
		t.Errorf("autoNodeIPsFromBMH: expected systems-uri /redfish/v1/Systems/1")
	}
	if !strings.Contains(out, `/redfish/v1/Systems/System.Embedded.1`) {
		t.Errorf("autoNodeIPsFromBMH: expected systems-uri /redfish/v1/Systems/System.Embedded.1")
	}
	if !strings.Contains(out, "worker-0.example.com") || !strings.Contains(out, "worker-1.example.com") {
		t.Errorf("autoNodeIPsFromBMH: expected Assisted Installer hostname annotation as node keys")
	}
}

// An explicit nodeparameters.--systems-uri map must not be overwritten by BMH path auto-fill.
func TestFAR_AutoNodeIPsFromBMH_PreservesExplicitSystemsURI(t *testing.T) {
	raw := renderFARChart(t)
	selected := selectPolicies(t, raw, map[string]bool{farRemediationManagedName: true})
	far := map[string]interface{}{
		"sharedSecretName": "bmc-shared-creds",
		"templates": []interface{}{
			map[string]interface{}{
				"name":               "far-template-redfish",
				"agent":              "fence_redfish",
				"autoNodeIPsFromBMH": true,
				"sharedparameters": map[string]interface{}{
					"--action": "reboot",
				},
				"nodeparameters": map[string]interface{}{
					"--systems-uri": map[string]interface{}{
						"worker-0.example.com": "/redfish/v1/Systems/KEEP-ME",
					},
				},
			},
		},
	}
	out := resolveBoth(t, selected, seedForFAR(t, far))

	if !strings.Contains(out, "/redfish/v1/Systems/KEEP-ME") {
		t.Fatalf("expected explicit --systems-uri to be preserved; got:\n%s", out)
	}
	if strings.Contains(out, "/redfish/v1/Systems/System.Embedded.1") {
		t.Errorf("explicit --systems-uri must not be replaced by BMH path auto-fill")
	}
}
