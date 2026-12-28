package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/sixnet"
)

// A state directory with an identity in it that the command cannot load is
// not a machine that has none. `join` went on to join over it and `login` gave
// the bare error of the file; both now say whose the identity is and what to
// do, before anything is asked of the service, the account or the person.
func TestJoinAndLoginSayWhoseAnIdentityIsThatTheyCannotRead(t *testing.T) {
	commands := map[string]func(dir, accounts string) []string{
		"join": func(dir, _ string) []string {
			return []string{"join", "--yes", "--origin", "https://control.example", "--state-dir", dir, filepath.Join(dir, "no-such-enrollment.json")}
		},
		"login": func(dir, accounts string) []string {
			return []string{"login", "--no-browser", "--yes", "--state-dir", dir, "--accounts-origin", accounts}
		},
	}
	identities := []struct {
		name    string
		spoil   func(t *testing.T, file string)
		says    []string
		notSaid string
	}{
		{
			name: "another account's, which this one may not read",
			spoil: func(t *testing.T, file string) {
				if os.Geteuid() == 0 {
					t.Skip("root reads every file")
				}
				if err := os.Chmod(file, 0); err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { os.Chmod(file, 0o600) })
			},
			says:    []string{"holds an identity this account may not read", "permission denied", "Run this as the account that owns it", "--state-dir", "Nothing was changed"},
			notSaid: "could not be read:",
		},
		{
			name: "one that does not parse",
			spoil: func(t *testing.T, file string) {
				if err := os.WriteFile(file, []byte("{"), 0o600); err != nil {
					t.Fatal(err)
				}
			},
			says:    []string{"holds an identity that could not be read:", "parsing", "Nothing was changed"},
			notSaid: "may not read",
		},
	}
	for command, args := range commands {
		for _, identity := range identities {
			t.Run(command+", "+identity.name, func(t *testing.T) {
				a := newAccounts(t)
				dir, _, _ := onSixnet(t)
				identity.spoil(t, filepath.Join(dir, "node.json"))
				before, err := os.ReadDir(dir)
				if err != nil {
					t.Fatal(err)
				}
				spy := &attachSpy{}
				owner := func(sixnet.Service) error {
					t.Error("the installed service was asked about")
					return nil
				}

				var out, stderr bytes.Buffer
				code := runWithDeps(t.Context(), args(dir, a.URL), strings.NewReader("y\n"), &out, &stderr, owner, loginDeps(t, spy, true))
				if code == 0 {
					t.Fatalf("%s = 0: %s", command, stderr.String())
				}
				for _, piece := range append(identity.says, dir) {
					if !strings.Contains(stderr.String(), piece) {
						t.Errorf("%s does not say %q: %s", command, piece, stderr.String())
					}
				}
				if strings.Contains(stderr.String(), identity.notSaid) {
					t.Errorf("%s says %q of this one: %s", command, identity.notSaid, stderr.String())
				}
				if strings.Contains(stderr.String(), "[y/N]") || spy.asked() != 0 {
					t.Errorf("a person was asked, or the device was added: %s", stderr.String())
				}
				if len(a.calls) != 0 {
					t.Errorf("the account was asked: %v", a.calls)
				}
				after, err := os.ReadDir(dir)
				if err != nil || len(after) != len(before) {
					t.Errorf("the directory holds %d file(s), had %d (%v)", len(after), len(before), err)
				}
			})
		}
	}
}

// A directory with no identity in it is a machine that is not on 6net, and
// `join` goes on to the enrolment it was given.
func TestJoinDoesNotSayAnIdentityIsThereWhenNoneIs(t *testing.T) {
	for name, dir := range map[string]string{
		"an empty directory":         t.TempDir(),
		"a directory not made yet":   filepath.Join(t.TempDir(), "6net"),
		"an identity with no secret": withFile(t, "node.json", `{"node_id":"01950000-0000-7000-8000-000000000001"}`),
	} {
		t.Run(name, func(t *testing.T) {
			missing := filepath.Join(t.TempDir(), "no-such-enrollment.json")
			// A first join asks whether a service is installed, and is
			// refused where one is: this machine has none.
			deps := loginDeps(t, &attachSpy{}, false)
			deps.ServiceInstalled = func(sixnet.Service) bool { return false }
			var out, stderr bytes.Buffer
			code := runWithDeps(t.Context(), []string{"join", "--userspace", "--origin", "https://control.example", "--state-dir", dir, missing},
				nil, &out, &stderr, func(sixnet.Service) error { return nil }, deps)
			if code == 0 || strings.Contains(stderr.String(), "holds an identity") || !strings.Contains(stderr.String(), "cannot open private enrollment file") {
				t.Fatalf("join = %d, want it stopped at the enrolment file it was given: %s", code, stderr.String())
			}
		})
	}
}

func withFile(t *testing.T, name, content string) string {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	return dir
}
