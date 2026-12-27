package version

import (
	"os"
	"strings"
	"testing"
)

func TestStringNamesBothHalvesOfThePinnedPair(t *testing.T) {
	got := String()
	want := "6net " + Connector + " (tailscale " + Tailscale + ", genscale " + Genscale + ")"
	if got != want {
		t.Fatalf("String() = %q, want %q", got, want)
	}
	if Tailscale != "v1.106.8" {
		t.Fatalf("Tailscale = %q, want the upstream tag genscale's patch is on", Tailscale)
	}
}

func TestTailscaleIsTheTagGoModRequires(t *testing.T) {
	gomod, err := os.ReadFile("../../go.mod")
	if err != nil {
		t.Fatal(err)
	}
	want := "\ttailscale.com " + Tailscale + "\n"
	if !strings.Contains(string(gomod), want) {
		t.Fatalf("go.mod has no line %q; Tailscale and the require line must move together", strings.TrimSpace(want))
	}
}

func TestGenscaleIsTheTagGoModReplacesWith(t *testing.T) {
	gomod, err := os.ReadFile("../../go.mod")
	if err != nil {
		t.Fatal(err)
	}
	want := "replace tailscale.com => github.com/gentility-ai/genscale " + Genscale + "\n"
	if !strings.Contains(string(gomod), want) {
		t.Fatalf("go.mod has no line %q; Genscale and the replace tag must move together", strings.TrimSpace(want))
	}
}

func TestStringReleaseIdentity(t *testing.T) {
	oldConnector, oldCommit := Connector, Commit
	t.Cleanup(func() { Connector, Commit = oldConnector, oldCommit })
	for _, tc := range []struct {
		name, connector, commit, want string
	}{
		{"local", "dev", "", "6net dev"},
		{"desk", "0.1.391", "", "6net 0.1.391"},
		{"server", "server-d6464ff07f5d", "d6464ff07f5d012345678901234567890123456789", "6net server-d6464ff07f5d (commit d6464ff07f5d012345678901234567890123456789)"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			Connector, Commit = tc.connector, tc.commit
			want := tc.want + " (tailscale " + Tailscale + ", genscale " + Genscale + ")"
			if got := String(); got != want {
				t.Fatalf("String() = %q, want %q", got, want)
			}
		})
	}
}
