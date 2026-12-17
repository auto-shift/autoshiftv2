package versions

import (
	"os"
	"path/filepath"
	"regexp"
	"testing"
)

// TestOperatorChannelDefaults checks that each operator policy's built-in channel, the
// `| default` of its autoshift.io/<label>-channel lookup, matches the channel _example.yaml
// declares for that label.
//
// A cluster with no <label>-channel label installs the built-in channel. The update bot moves
// the values files, never these defaults, so they drifted a release or more behind: the ACM
// default sat at release-2.16 while every profile said release-5.0, and a managed hub without the
// label stayed on a line it could not upgrade from.
func TestOperatorChannelDefaults(t *testing.T) {
	root := repoRoot(t)
	example, err := os.ReadFile(filepath.Join(root, "autoshift/values/clustersets/_example.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	callers, err := filepath.Glob(filepath.Join(root, "policies/*/*/manifests/operator-install/kustomization.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	if len(callers) == 0 {
		t.Fatal("no operator-install callers found")
	}

	defaultRe := regexp.MustCompile(`autoshift\.io/([a-z0-9-]+)-channel" \| default "([^"]+)"`)
	checked := 0
	for _, caller := range callers {
		data, err := os.ReadFile(caller)
		if err != nil {
			t.Fatal(err)
		}
		m := defaultRe.FindSubmatch(data)
		if m == nil {
			continue
		}
		label, def := string(m[1]), string(m[2])
		rel, _ := filepath.Rel(root, caller)
		exampleRe := regexp.MustCompile(`(?m)^\s+` + regexp.QuoteMeta(label) + `-channel:\s*['"]?([^'"\s#]+)`)
		em := exampleRe.FindSubmatch(example)
		if em == nil {
			t.Errorf("%s: autoshift.io/%s-channel has no value in _example.yaml to compare against", rel, label)
			continue
		}
		if want := string(em[1]); def != want {
			t.Errorf("%s: built-in channel for autoshift.io/%s-channel is %q, _example.yaml says %q.\n"+
				"\t A cluster without the label installs the built-in one. Move it to %q.", rel, label, def, want, want)
		}
		checked++
	}
	t.Logf("%d operator channel defaults checked against _example.yaml", checked)
}
