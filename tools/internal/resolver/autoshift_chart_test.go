//go:build integration

package resolver

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TestAutoShiftChart_ValuesProfiles renders the top-level autoshift/ chart against every values
// profile in the repo.
//
// This is the only thing that executes autoshift/templates/_validate-*.tpl. TestPipeline_EndToEnd
// renders policies/ charts and consumes autoshift/values/ as data — it reads the label declarations
// and builds ConfigMaps from hubClusterSets.*.config — but it never renders the chart those values
// are actually written for. So a values file could name a key no schema recognises, or omit a
// required one, and every policy would still resolve cleanly against it: the policies read the keys
// they know about and are indifferent to the rest.
//
// That gap was real. _example.yaml carried disconnected.mirrorRegistry.port (no such field),
// catalogs[].image instead of imagePath + tag, hugepages.defaultHugepagesSize instead of
// defaultSize, and no CA — four violations the validator catches instantly and nothing ever ran it.
//
// The release name is the chart directory's base name, "autoshift" at 9 characters, which keeps the
// derived policy namespace inside the 20-character limit _validate-naming.tpl enforces.
func TestAutoShiftChart_ValuesProfiles(t *testing.T) {
	root := repoRoot(t)

	chartDir := filepath.Join(root, "autoshift")
	globalValues := filepath.Join(root, "autoshift", "values", "global.yaml")
	for _, p := range []string{chartDir, globalValues} {
		if _, err := os.Stat(p); err != nil {
			t.Skipf("required path missing, skipping: %s", p)
		}
	}

	clusterSets := globValues(t, filepath.Join(root, "autoshift", "values", "clustersets"))
	if len(clusterSets) == 0 {
		t.Fatal("no clusterset values files found — the chart would go unvalidated")
	}

	// A clusterset profile stands alone: global.yaml plus the profile is what an Application
	// actually renders in the simplest deployment.
	for _, vf := range clusterSets {
		t.Run("clusterset/"+filepath.Base(vf), func(t *testing.T) {
			renderChart(t, chartDir, globalValues, vf)
		})
	}

	// A labelled clusterset passes when a cluster entry that names no clusterset has the projects,
	// because the validator cannot tell which clusterset that cluster joins at runtime.
	t.Run("project-onboarding/projects-on-cluster-entry", func(t *testing.T) {
		vf := mustWriteFile(t, t.TempDir(), "values.yaml", `
managedClusterSets:
  team-set:
    labels:
      project-onboarding: 'true'
clusters:
  edge-1:
    config:
      projectOnboarding:
        projects:
          team-a:
            roleBindings:
              admins:
                clusterRole: admin
                groups:
                  - team-a-admins
`)
		renderChart(t, chartDir, globalValues, vf)
	})

	// A cluster entry that names the labelled clusterset in config.clusterSet can supply the projects.
	t.Run("project-onboarding/projects-on-cluster-naming-clusterset", func(t *testing.T) {
		vf := mustWriteFile(t, t.TempDir(), "values.yaml", `
managedClusterSets:
  team-set:
    labels:
      project-onboarding: 'true'
clusters:
  edge-1:
    config:
      clusterSet: team-set
      projectOnboarding:
        projects:
          team-a:
            roleBindings:
              admins:
                clusterRole: admin
                groups:
                  - team-a-admins
`)
		renderChart(t, chartDir, globalValues, vf)
	})

	// A cluster entry that names a different clusterset must not supply projects to this one.
	t.Run("project-onboarding/projects-on-cluster-of-other-clusterset", func(t *testing.T) {
		vf := mustWriteFile(t, t.TempDir(), "values.yaml", `
managedClusterSets:
  team-set:
    labels:
      project-onboarding: 'true'
  other-set: {}
clusters:
  edge-1:
    config:
      clusterSet: other-set
      projectOnboarding:
        projects:
          team-a:
            roleBindings:
              admins:
                clusterRole: admin
                groups:
                  - team-a-admins
`)
		_, err := HelmTemplate(chartDir, globalValues, vf)
		if err == nil {
			t.Fatal("helm template succeeded; want the validator to refuse the labelled clusterset with no projects")
		}
		if want := "managedClusterSets.team-set: project-onboarding is 'true' but config.projectOnboarding.projects is empty"; !strings.Contains(err.Error(), want) {
			t.Fatalf("helm template error does not contain %q:\n%v", want, err)
		}
	})

	// A malformed config.projectOnboarding on a cluster entry must reach the type check, not panic the scan.
	t.Run("project-onboarding/non-map-config-on-cluster-entry", func(t *testing.T) {
		vf := mustWriteFile(t, t.TempDir(), "values.yaml", `
managedClusterSets:
  team-set:
    labels:
      project-onboarding: 'true'
clusters:
  edge-1:
    config:
      projectOnboarding: not-a-map
`)
		_, err := HelmTemplate(chartDir, globalValues, vf)
		if err == nil {
			t.Fatal("helm template succeeded; want the validator to refuse a non-map config.projectOnboarding")
		}
		if want := "config.projectOnboarding must be a map"; !strings.Contains(err.Error(), want) {
			t.Fatalf("helm template error does not contain %q:\n%v", want, err)
		}
	})

	// With no cluster entry supplying projects, a labelled clusterset with none must still fail.
	t.Run("project-onboarding/labelled-clusterset-without-projects", func(t *testing.T) {
		vf := mustWriteFile(t, t.TempDir(), "values.yaml", `
managedClusterSets:
  team-set:
    labels:
      project-onboarding: 'true'
`)
		_, err := HelmTemplate(chartDir, globalValues, vf)
		if err == nil {
			t.Fatal("helm template succeeded; want the validator to refuse a labelled clusterset with no projects")
		}
		if want := "config.projectOnboarding.projects is empty"; !strings.Contains(err.Error(), want) {
			t.Fatalf("helm template error does not contain %q:\n%v", want, err)
		}
	})

	// RBAC role names are path segments with no length limit, so a name past the 253 characters of
	// a DNS subdomain must still render.
	t.Run("project-onboarding/long-cluster-role", func(t *testing.T) {
		vf := mustWriteFile(t, t.TempDir(), "values.yaml", `
config:
  projectOnboarding:
    projects:
      team-a:
        roleBindings:
          admins:
            clusterRole: `+strings.Repeat("a", 254)+`
            groups:
              - team-a-admins
`)
		renderChart(t, chartDir, globalValues, vf)
	})

	// Without config.clusterSet the clusterset a cluster inherits from is known only at runtime, and
	// the merge could fill an empty list from it, so the validator must refuse the empty value.
	t.Run("project-onboarding/empty-override-without-clusterset", func(t *testing.T) {
		vf := mustWriteFile(t, t.TempDir(), "values.yaml", `
clusters:
  edge-1:
    config:
      projectOnboarding:
        projects:
          team-a:
            roleBindings:
              admins:
                groups: []
`)
		_, err := HelmTemplate(chartDir, globalValues, vf)
		if err == nil {
			t.Fatal("helm template succeeded; want the validator to refuse the empty groups")
		}
		if want := "is known only at runtime"; !strings.Contains(err.Error(), want) {
			t.Fatalf("helm template error does not contain %q:\n%v", want, err)
		}
	})

	// The nmstate policy builds every interface and OVS bridge in the merged config. On a brEx
	// cluster, one inherited from the clusterset or global config that takes a bond port, br-ex or
	// br-phy cuts the node off, so the validator must check the merged networking, not only the
	// cluster's own. The base is the ovs-bond example, whose cluster joins clusterset "managed".
	ovsBond := filepath.Join(root, "autoshift", "values", "clusters", "_example-cluster-install-baremetal-ovs-bond.yaml")
	brExRefused := []struct {
		name, values, want string
	}{
		{
			name: "clusterset-bond-on-brex-ports",
			values: `
managedClusterSets:
  managed:
    config:
      networking:
        interfaces:
          mgmt:
            type: bond
            name: bond0
            mode: active-backup
            ports:
              - enp1s0
              - enp7s0
`,
			want: "networking.brEx port enp1s0 is also used by networking.interfaces.mgmt (from clusterset managed)",
		},
		{
			name: "global-ovs-bridge-on-br-ex",
			values: `
config:
  networking:
    ovsBridges:
      br-ex:
        name: br-ex
        ports:
          - bond0
`,
			want: "networking.ovsBridges.br-ex (from global config) uses br-ex, which networking.brEx owns",
		},
		{
			name: "host-override-on-brex-port",
			values: `
clusters:
  my-ovs-bond-cluster:
    config:
      networking:
        interfaces:
          data:
            type: bond
            name: bond1
            mode: active-backup
            ports:
              - eno3
              - eno4
      hosts:
        ctrl-0:
          networking:
            interfaces:
              data:
                ports:
                  - enp7s0
                  - eno4
`,
			want: "host ctrl-0: networking.interfaces.data uses enp7s0, which networking.brEx owns",
		},
		{
			name: "clusterset-hostnames-share-a-short-name",
			values: `
managedClusterSets:
  managed:
    config:
      hosts:
        ctrl-0:
          hostname: node.rack-a.example.com
        ctrl-1:
          hostname: node.rack-b.example.com
`,
			want: "short hostname node is also used by host",
		},
		{
			name: "clusterset-host-route-on-br-ex",
			values: `
managedClusterSets:
  managed:
    config:
      hosts:
        ctrl-0:
          networking:
            routes:
              storage:
                destination: 10.30.0.0/24
                gateway: 10.20.0.1
                interface: br-ex
`,
			want: "host ctrl-0 route storage: interface br-ex does not exist on the install network",
		},
		{
			name: "ovs-bridge-on-host-vlan",
			values: `
clusters:
  my-ovs-bond-cluster:
    config:
      networking:
        ovsBridges:
          storage:
            name: br-storage
            ports:
              - storage-a
`,
			want: "networking.ovsBridges.storage uses storage-a, which networking.brEx owns",
		},
	}
	for _, tc := range brExRefused {
		t.Run("brex/"+tc.name, func(t *testing.T) {
			vf := mustWriteFile(t, t.TempDir(), "values.yaml", tc.values)
			_, err := HelmTemplate(chartDir, globalValues, ovsBond, vf)
			if err == nil {
				t.Fatal("helm template succeeded; want the validator to refuse networking that takes br-ex's ports or bridges")
			}
			if !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("helm template error does not contain %q:\n%v", tc.want, err)
			}
		})
	}

	// An interface on other NICs is fine alongside brEx, wherever it is set.
	t.Run("brex/clusterset-bond-on-other-nics", func(t *testing.T) {
		vf := mustWriteFile(t, t.TempDir(), "values.yaml", `
managedClusterSets:
  managed:
    config:
      networking:
        interfaces:
          data:
            type: bond
            name: bond1
            mode: active-backup
            ports:
              - eno3
              - eno4
`)
		renderChart(t, chartDir, globalValues, ovsBond, vf)
	})

	// An empty label value is valid and meaningful, so it renders even without config.clusterSet.
	t.Run("project-onboarding/empty-label-without-clusterset", func(t *testing.T) {
		vf := mustWriteFile(t, t.TempDir(), "values.yaml", `
clusters:
  edge-1:
    config:
      projectOnboarding:
        projects:
          team-a:
            labels:
              vlan-122: ''
            roleBindings:
              admins:
                clusterRole: admin
                groups:
                  - team-a-admins
`)
		renderChart(t, chartDir, globalValues, vf)
	})

	// A per-cluster override is a delta layered on a clusterset, never a whole configuration, so it
	// is rendered on top of the reference profile. _example.yaml declares every option, which makes
	// it the strictest base to layer onto.
	base := filepath.Join(root, "autoshift", "values", "clustersets", "_example.yaml")
	if _, err := os.Stat(base); err != nil {
		t.Logf("no _example.yaml clusterset; skipping per-cluster overrides")
		return
	}
	for _, vf := range globValues(t, filepath.Join(root, "autoshift", "values", "clusters")) {
		t.Run("cluster/"+filepath.Base(vf), func(t *testing.T) {
			renderChart(t, chartDir, globalValues, base, vf)
		})
	}
}

// globValues returns the .yaml files in dir, sorted, or nothing if dir is absent.
func globValues(t *testing.T, dir string) []string {
	t.Helper()
	matches, err := filepath.Glob(filepath.Join(dir, "*.yaml"))
	if err != nil {
		t.Fatalf("glob %s: %v", dir, err)
	}
	return matches
}

// renderChart fails the test if helm template errors or produces nothing.
//
// The empty-output check is not redundant: the chart's guards use `fail`, but a values file that
// disabled every generator would exit zero having emitted nothing, and an ApplicationSet that
// deploys no policies is a silent failure rather than a working minimal install.
func renderChart(t *testing.T, chartDir string, valuesFiles ...string) {
	t.Helper()

	out, err := HelmTemplate(chartDir, valuesFiles...)
	if err != nil {
		// The validator reports every violation at once, so print the lot rather than making the
		// author rerun for each in turn.
		t.Fatalf("helm template failed:\n%v", err)
	}
	if strings.TrimSpace(out) == "" {
		t.Fatalf("rendered zero documents")
	}
}
