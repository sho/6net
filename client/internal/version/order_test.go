package version

import (
	"encoding/json"
	"testing"

	"github.com/sho/6net/client/internal/contracttest"
)

// The control plane reads versions with Elixir's Version and tests it against
// the same file: a string is a version to both, or to neither, and the two
// put any pair in the same order.
func TestVersionsAreReadTheWayTheControlPlaneReadsThem(t *testing.T) {
	var cases struct {
		Ascending [][]string
		Invalid   []string
	}
	if err := json.Unmarshal(contracttest.Read(t, "connector/versions.json"), &cases); err != nil {
		t.Fatal(err)
	}
	if len(cases.Ascending) == 0 || len(cases.Invalid) == 0 {
		t.Fatal("the fixture names no cases")
	}
	for i, group := range cases.Ascending {
		for _, a := range group {
			for j, other := range cases.Ascending {
				want := 0
				if i < j {
					want = -1
				} else if i > j {
					want = 1
				}
				for _, b := range other {
					if got, ok := Compare(a, b); !ok || got != want {
						t.Errorf("Compare(%q, %q) = %d, %v; want %d, true", a, b, got, ok, want)
					}
				}
			}
		}
	}
	for _, v := range cases.Invalid {
		if _, ok := Compare(v, "1.0.0"); ok {
			t.Errorf("Compare(%q, 1.0.0) concluded something", v)
		}
		if _, ok := Compare("1.0.0", v); ok {
			t.Errorf("Compare(1.0.0, %q) concluded something", v)
		}
		if Below(v, "9.9.9") || Below("0.0.1", v) || Prerelease(v) {
			t.Errorf("Below or Prerelease concluded something about %q", v)
		}
	}
}

// The order is the one semver.org section 11 gives, oldest first. The same
// list is in client/release/moves-latest_test.sh, which decides the image's
// latest tag: the two must agree on which release is newer.
func TestCompareFollowsSemverPrecedence(t *testing.T) {
	ordered := []string{
		"0.3.4",
		"0.4.0-alpha",
		"0.4.0-alpha.1",
		"0.4.0-alpha.beta",
		"0.4.0-beta",
		"0.4.0-beta.2",
		"0.4.0-beta.11",
		"0.4.0-rc.1",
		"0.4.0",
		"0.4.1",
		"0.10.0",
		"1.0.0",
	}
	for i, a := range ordered {
		for j, b := range ordered {
			want := 0
			if i < j {
				want = -1
			} else if i > j {
				want = 1
			}
			got, ok := Compare(a, b)
			if !ok || got != want {
				t.Errorf("Compare(%q, %q) = %d, %v; want %d, true", a, b, got, ok, want)
			}
		}
	}
}

func TestCompareIgnoresBuildMetadata(t *testing.T) {
	if got, ok := Compare("1.2.3+linux", "1.2.3+darwin"); !ok || got != 0 {
		t.Fatalf("Compare = %d, %v; want 0, true", got, ok)
	}
}

func TestCompareRefusesWhatIsNotARelease(t *testing.T) {
	for _, v := range []string{
		"", "unreleased", "dev", "v1.2.3", "1.2", "1.2.3.4", "01.2.3", "1.2.x",
		"1.2.3-", "1.2.3-rc..1", "1.2.3-rc_1", "server-d6464ff07f5d", "-1.2.3",
	} {
		if _, ok := Compare(v, "1.0.0"); ok {
			t.Errorf("Compare(%q, 1.0.0) concluded something", v)
		}
		if _, ok := Compare("1.0.0", v); ok {
			t.Errorf("Compare(1.0.0, %q) concluded something", v)
		}
		if Below(v, "9.9.9") || Below("0.0.1", v) {
			t.Errorf("Below concluded something about %q", v)
		}
	}
}

func TestBelowAndPrerelease(t *testing.T) {
	if !Below("0.3.4", "0.4.0") || Below("0.4.0", "0.4.0") || Below("0.4.1", "0.4.0") {
		t.Fatal("Below is wrong about a release either side of the floor")
	}
	if !Prerelease("0.4.0-rc.1") || Prerelease("0.4.0") || Prerelease("dev") {
		t.Fatal("Prerelease is wrong")
	}
}
