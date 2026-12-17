package versions

import (
	"os"
	"path/filepath"
	"slices"
	"testing"

	"gopkg.in/yaml.v3"
)

// TestConfigVersionPinsMatchLabels checks every active config.<key>.versions allow-list in the
// repository's values files against the <key>-version label beside it.
//
// The allow-list takes precedence over the label. The update bot moves the label with the channel,
// so an allow-list left on the old CSV would pin the operator behind its own channel and never
// comply. The bot moves a config pin that names the label's old value along with the label, and
// this test catches one it could not move. Commented-out vX.Y.Z placeholders are not read.
func TestConfigVersionPinsMatchLabels(t *testing.T) {
	root := repoRoot(t)
	var files []string
	for _, glob := range []string{"autoshift/values/clustersets/*.yaml", "autoshift/values/clusters/*.yaml"} {
		m, err := filepath.Glob(filepath.Join(root, glob))
		if err != nil {
			t.Fatal(err)
		}
		files = append(files, m...)
	}
	if len(files) == 0 {
		t.Fatal("no values files found")
	}

	type entity struct {
		Labels map[string]any `yaml:"labels"`
		Config map[string]any `yaml:"config"`
	}
	checked := 0
	for _, file := range files {
		data, err := os.ReadFile(file)
		if err != nil {
			t.Fatal(err)
		}
		var doc struct {
			HubClusterSets     map[string]entity `yaml:"hubClusterSets"`
			ManagedClusterSets map[string]entity `yaml:"managedClusterSets"`
			Clusters           map[string]entity `yaml:"clusters"`
		}
		rel, _ := filepath.Rel(root, file)
		if err := yaml.Unmarshal(data, &doc); err != nil {
			t.Errorf("%s: %v", rel, err)
			continue
		}
		sections := map[string]map[string]entity{
			"hubClusterSets":     doc.HubClusterSets,
			"managedClusterSets": doc.ManagedClusterSets,
			"clusters":           doc.Clusters,
		}
		for section, entities := range sections {
			for name, e := range entities {
				for key, raw := range e.Config {
					cfg, ok := raw.(map[string]any)
					if !ok {
						continue
					}
					list, _ := cfg["versions"].([]any)
					if len(list) == 0 {
						continue
					}
					var versions []string
					for _, v := range list {
						if s, ok := v.(string); ok {
							versions = append(versions, s)
						}
					}
					label, _ := e.Labels[key+"-version"].(string)
					if label == "" {
						continue // no label beside it to compare with
					}
					checked++
					if !slices.Contains(versions, label) {
						t.Errorf("%s: %s %s: config.%s.versions %v does not include the %s-version label %q",
							rel, section, name, key, versions, key, label)
					}
					if start, _ := cfg["startingCSV"].(string); start != "" && !slices.Contains(versions, start) {
						t.Errorf("%s: %s %s: config.%s.startingCSV %q is not in config.%s.versions %v",
							rel, section, name, key, start, key, versions)
					}
				}
			}
		}
	}
	// _example.yaml declares config.quay.versions so the suite renders the allow-list branch. If
	// none is found, the check has stopped reading the files rather than found them all correct.
	if checked == 0 {
		t.Fatal("found no config.<key>.versions beside a <key>-version label; the values layout may have changed")
	}
	t.Logf("checked %d config version pins", checked)
}
