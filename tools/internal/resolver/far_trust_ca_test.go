//go:build integration

package resolver

import (
	"strings"
	"testing"
)

const farOperatorInstallName = "policy-far-operator-install"

// trustClusterCA=true must emit far-trusted-ca (inject-trusted-cabundle) and Subscription
// config that mounts it for REQUESTS_CA_BUNDLE / SSL_CERT_FILE.
func TestFAR_TrustClusterCA_EnablesBundleMount(t *testing.T) {
	raw := renderFARChart(t)
	selected := selectPolicies(t, raw, map[string]bool{farOperatorInstallName: true})
	far := map[string]interface{}{
		"trustClusterCA": true,
		"templates":      farTemplateStub(),
	}
	out := resolveBoth(t, selected, seedForFAR(t, far))

	if !strings.Contains(out, "name: far-trusted-ca") {
		t.Fatalf("trustClusterCA: expected ConfigMap far-trusted-ca; got:\n%s", out)
	}
	if !strings.Contains(out, "config.openshift.io/inject-trusted-cabundle") {
		t.Errorf("trustClusterCA: far-trusted-ca must carry inject-trusted-cabundle")
	}
	for _, want := range []string{
		"REQUESTS_CA_BUNDLE",
		"SSL_CERT_FILE",
		"/etc/far-ca/ca-bundle.crt",
		"far-trusted-ca-vol",
		"mountPath: /etc/far-ca",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("trustClusterCA: Subscription config missing %q", want)
		}
	}
}

// trustClusterCA unset/false must leave CA bundle path unset, must not enforce the
// inject-trusted-cabundle ConfigMap, and mustnothave far-trusted-ca for cleanup.
func TestFAR_TrustClusterCA_DisabledSkipsMount(t *testing.T) {
	raw := renderFARChart(t)
	selected := selectPolicies(t, raw, map[string]bool{farOperatorInstallName: true})
	far := map[string]interface{}{
		"templates": farTemplateStub(),
	}
	out := resolveBoth(t, selected, seedForFAR(t, far))

	if strings.Contains(out, "/etc/far-ca/ca-bundle.crt") {
		t.Errorf("trustClusterCA default/false must leave REQUESTS_CA_BUNDLE / SSL_CERT_FILE unset; got:\n%s", out)
	}
	if strings.Contains(out, "inject-trusted-cabundle") {
		t.Errorf("trustClusterCA default/false must not enforce inject-trusted-cabundle ConfigMap")
	}
	if !strings.Contains(out, "far-trusted-ca") {
		t.Fatalf("disabled trustClusterCA should still reference far-trusted-ca for mustnothave cleanup; got:\n%s", out)
	}
}
