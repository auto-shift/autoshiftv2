// Package versions checks that every version AutoShift pins agrees with versions.yaml.
//
// Several versions are pinned in more than one place: Helm appears in two GitHub Actions steps,
// GitLab CI and the devcontainer Containerfile. Keeping those identical used to be a comment
// asking the next person to remember. This makes it a failing test instead.
package versions

import (
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/Masterminds/semver/v3"
	"gopkg.in/yaml.v3"
)

type location struct {
	File    string `yaml:"file"`
	Pattern string `yaml:"pattern"`
}

type pin struct {
	Name        string     `yaml:"name"`
	Value       string     `yaml:"value"`
	DerivedFrom string     `yaml:"derivedFrom"`
	ACMVendors  string     `yaml:"acmVendors"`
	Locations   []location `yaml:"locations"`
}

type hold struct {
	Label  string `yaml:"label"`
	Below  string `yaml:"below"`
	Reason string `yaml:"reason"`
	Issue  string `yaml:"issue"`
}

type manifest struct {
	Inputs map[string]string `yaml:"inputs"`
	Holds  []hold            `yaml:"holds"`
	Pins   []pin             `yaml:"pins"`
}

// repoRoot walks up until it finds versions.yaml.
func repoRoot(t *testing.T) string {
	t.Helper()
	dir, err := os.Getwd()
	if err != nil {
		t.Fatalf("getwd: %v", err)
	}
	for {
		if _, err := os.Stat(filepath.Join(dir, "versions.yaml")); err == nil {
			return dir
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			t.Skip("could not find repo root (no versions.yaml in any parent)")
		}
		dir = parent
	}
}

func loadManifest(t *testing.T, root string) manifest {
	t.Helper()
	body, err := os.ReadFile(filepath.Join(root, "versions.yaml"))
	if err != nil {
		t.Fatalf("read versions.yaml: %v", err)
	}
	var m manifest
	if err := yaml.Unmarshal(body, &m); err != nil {
		t.Fatalf("parse versions.yaml: %v", err)
	}
	if len(m.Pins) == 0 {
		t.Fatal("versions.yaml declares no pins")
	}
	return m
}

// normalize makes v3.19.4 and 3.19.4 compare equal, so a table cell written without the prefix
// still counts as agreeing with the pin.
func normalize(s string) string {
	return strings.TrimPrefix(strings.TrimSpace(s), "v")
}

// TestVersionPins fails when any pinned version disagrees with versions.yaml.
func TestVersionPins(t *testing.T) {
	root := repoRoot(t)
	m := loadManifest(t, root)

	for _, p := range m.Pins {
		t.Run(p.Name, func(t *testing.T) {
			if p.Value == "" {
				t.Fatalf("pin %q has no value", p.Name)
			}
			if len(p.Locations) == 0 {
				t.Fatalf("pin %q lists no locations, so nothing enforces it", p.Name)
			}
			for _, loc := range p.Locations {
				body, err := os.ReadFile(filepath.Join(root, loc.File))
				if err != nil {
					t.Errorf("%s: %v", loc.File, err)
					continue
				}
				re, err := regexp.Compile(`(?m)` + loc.Pattern)
				if err != nil {
					t.Errorf("pin %q: bad pattern %q: %v", p.Name, loc.Pattern, err)
					continue
				}
				matches := re.FindAllStringSubmatch(string(body), -1)
				if len(matches) == 0 {
					t.Errorf(`%s: pattern %q matched nothing.
	       Either the pin moved to a different line or the file no longer sets it. Update the
	       pattern in versions.yaml, or drop this location if the version left that file.`,
						loc.File, loc.Pattern)
					continue
				}
				for _, mt := range matches {
					if normalize(mt[1]) != normalize(p.Value) {
						t.Errorf(`%s: %s is %q, want %q
	       versions.yaml is the source of truth. Update this file, or change the value in
	       versions.yaml if the pin genuinely moved.`,
							loc.File, p.Name, mt[1], p.Value)
					}
				}
			}
		})
	}
}

// TestInputsAreReferenced fails an input that no pin derives from, which would mean the input is
// recorded but nothing actually follows it.
func TestInputsAreReferenced(t *testing.T) {
	root := repoRoot(t)
	m := loadManifest(t, root)

	if len(m.Inputs) == 0 {
		t.Fatal("versions.yaml declares no inputs")
	}
	derived := map[string]bool{}
	for _, p := range m.Pins {
		derived[p.DerivedFrom] = true
	}
	for name := range m.Inputs {
		if !derived[name] {
			t.Errorf("input %q is declared but no pin derives from it", name)
		}
	}
	// Every derivedFrom must name an input, another pin, or one of the two literals.
	names := map[string]bool{"input": true, "none": true}
	for name := range m.Inputs {
		names[name] = true
	}
	for _, p := range m.Pins {
		names[p.Name] = true
	}
	for _, p := range m.Pins {
		if !names[p.DerivedFrom] {
			t.Errorf("pin %q derives from %q, which is neither an input nor another pin",
				p.Name, p.DerivedFrom)
		}
	}
}

// TestVersionHolds fails a values file that would let a held operator reach the held version:
// one that pins <label>-version at or above the hold, or that subscribes to the operator's channel
// without pinning a version at all, which lets OLM follow the channel past the hold.
func TestVersionHolds(t *testing.T) {
	root := repoRoot(t)
	m := loadManifest(t, root)

	var files []string
	valuesDir := filepath.Join(root, "autoshift", "values")
	err := filepath.WalkDir(valuesDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if !d.IsDir() && strings.HasSuffix(path, ".yaml") {
			files = append(files, path)
		}
		return nil
	})
	if err != nil {
		t.Fatalf("walk %s: %v", valuesDir, err)
	}

	for _, h := range m.Holds {
		t.Run(h.Label, func(t *testing.T) {
			if h.Reason == "" || h.Issue == "" {
				t.Errorf("hold %q needs a reason and an issue, so whoever lifts it knows why it exists", h.Label)
			}
			below, err := semver.NewVersion(h.Below)
			if err != nil {
				t.Fatalf("hold %q: below %q is not a version: %v", h.Label, h.Below, err)
			}
			label := regexp.QuoteMeta(h.Label)
			versionRe := regexp.MustCompile(`(?m)^\s*(#?)\s*` + label + `-version:\s*['"]?([^'"#\s]+)`)
			// checkCSV fails a CSV name whose version is at or above the hold.
			checkCSV := func(rel, field, csv string) {
				raw := csv
				if i := strings.LastIndex(csv, ".v"); i >= 0 {
					raw = csv[i+2:]
				}
				got, err := semver.NewVersion(raw)
				if err != nil {
					t.Errorf("%s: %s %q carries no version", rel, field, csv)
					return
				}
				if !got.LessThan(below) {
					t.Errorf(`%s: %s is %s, at or above the hold at %s.
	       %s
	       Lift the hold in versions.yaml once %s is resolved.`,
						rel, field, got, h.Below, strings.TrimSpace(h.Reason), h.Issue)
				}
			}
			pinned := 0
			for _, f := range files {
				body, err := os.ReadFile(f)
				if err != nil {
					t.Fatalf("read %s: %v", f, err)
				}
				rel, _ := filepath.Rel(root, f)
				// A commented-out pin is still checked against the hold, so an example cannot
				// suggest a held version, but it pins nothing.
				live := 0
				for _, v := range versionRe.FindAllStringSubmatch(string(body), -1) {
					if v[1] == "" {
						live++
					}
					checkCSV(rel, h.Label+"-version", v[2])
				}
				pinned += live
				// Each cluster set or cluster that subscribes to the channel needs its own pin: the
				// labels of one entry never reach another, so a pin elsewhere in the file holds
				// nothing for it. config.<label>.versions takes precedence over the label, so its
				// entries and startingCSV are held too.
				for _, e := range heldEntities(t, rel, body, h.Label) {
					// An entry that enables the operator subscribes to the default channel even
					// without setting one, so it needs a pin as much as one that names a channel.
					if (e.Channel || e.Enabled) && e.Version == "" && len(e.Config.Versions) == 0 {
						t.Errorf(`%s: %s enables %s or sets %s-channel without %s-version or config.%s.versions.
	       Unpinned, OLM follows the channel to %s and later. Pin a version below %s (%s).`,
							rel, e.Where, h.Label, h.Label, h.Label, h.Label, h.Below, h.Below, h.Issue)
					}
					// The decoded label, so a quoted key the line pattern above misses is held too.
					if e.Version != "" {
						checkCSV(rel, e.Where+" "+h.Label+"-version", e.Version)
					}
					for _, csv := range e.Config.Versions {
						checkCSV(rel, e.Where+" config."+h.Label+".versions entry", csv)
					}
					if e.Config.StartingCSV != "" {
						checkCSV(rel, e.Where+" config."+h.Label+".startingCSV", e.Config.StartingCSV)
					}
				}
			}
			if pinned == 0 {
				t.Errorf("hold %q matches no %s-version pin in autoshift/values, so it holds nothing", h.Label, h.Label)
			}
		})
	}
}

type heldConfig struct {
	Versions    []string `yaml:"versions"`
	StartingCSV string   `yaml:"startingCSV"`
}

// heldEntity is one cluster set or cluster entry in a values file, as it bears on a held label.
type heldEntity struct {
	Where   string // section/name
	Channel bool   // sets <label>-channel
	Enabled bool   // sets <label>: 'true'
	Version string // its <label>-version label
	Config  heldConfig
}

// heldEntities returns every hubClusterSets, managedClusterSets and clusters entry in a values
// file, with its own <label>-channel, <label>-version and config.<label>.
func heldEntities(t *testing.T, rel string, body []byte, label string) []heldEntity {
	t.Helper()
	type entity struct {
		Labels map[string]any       `yaml:"labels"`
		Config map[string]yaml.Node `yaml:"config"`
	}
	var doc struct {
		HubClusterSets     map[string]entity `yaml:"hubClusterSets"`
		ManagedClusterSets map[string]entity `yaml:"managedClusterSets"`
		Clusters           map[string]entity `yaml:"clusters"`
	}
	if err := yaml.Unmarshal(body, &doc); err != nil {
		t.Errorf("%s: %v", rel, err)
		return nil
	}
	var out []heldEntity
	for _, section := range []struct {
		name     string
		entities map[string]entity
	}{
		{"hubClusterSets", doc.HubClusterSets},
		{"managedClusterSets", doc.ManagedClusterSets},
		{"clusters", doc.Clusters},
	} {
		for name, e := range section.entities {
			he := heldEntity{Where: section.name + "." + name}
			_, he.Channel = e.Labels[label+"-channel"]
			he.Enabled = strings.TrimSpace(fmt.Sprint(e.Labels[label])) == "true"
			he.Version, _ = e.Labels[label+"-version"].(string)
			if node, ok := e.Config[label]; ok {
				if err := node.Decode(&he.Config); err != nil {
					t.Errorf("%s: %s config.%s: %v", rel, he.Where, label, err)
				}
			}
			out = append(out, he)
		}
	}
	return out
}
