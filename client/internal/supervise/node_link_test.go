package supervise

import (
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

// The identity in the daemon's directory is read by an install as a file in
// that directory and nowhere else. The directory is the account's the daemon
// runs as, and a link by the identity's name led root to any file on the
// machine: read as the identity here, with the node it named printed in the
// refusal to replace it. It is refused before anything is stopped or
// written, and the refusal says nothing of what the name led to.
func TestAnIdentityThatIsALinkIsRefusedByAnInstallAndNotRead(t *testing.T) {
	// Another device's identity, where the name leads.
	another := state.Node{NodeID: "node_another_device", NodeCredential: "cred-of-another", LastRevision: 3, HeadURL: "https://head.example", Hostname: "another-host"}
	elsewhere := func(t *testing.T) (file string, v victim) {
		t.Helper()
		v = aVictim(t)
		if err := (&state.Store{Dir: v.dir}).SaveNode(another); err != nil {
			t.Fatal(err)
		}
		v.was = contents(t, v.dir)
		return filepath.Join(v.dir, "node.json"), v
	}

	for name, put := range map[string]struct {
		make func(target, name string) error
		says string
	}{
		"a symbolic link": {os.Symlink, " is a symbolic link"},
		"a second name":   {os.Link, " is a file with 2 names"},
	} {
		for offered, offer := range map[string]func(t *testing.T, opts *Options){
			// A reinstall, which keeps the device it finds.
			"with nothing offered": func(*testing.T, *Options) {},
			// On the identity that was read through the link, this was the
			// refusal to replace it, which named that identity's node.
			"with an enrollment in the environment": func(t *testing.T, opts *Options) {
				opts.LookupEnv = environment(minted(t))
			},
			"with an enrollment in the person's directory": func(t *testing.T, opts *Options) {
				seedEnrollment(t, opts.SourceStateDir)
				asThePerson(t, opts, opts.SourceStateDir, filepath.Join(opts.SourceStateDir, "enrollment.json"))
			},
		} {
			t.Run(name+", "+offered, func(t *testing.T) {
				opts, runner := served(t, "linux")
				offer(t, &opts)
				target, v := elsewhere(t)
				if err := os.MkdirAll(opts.StateDir, 0o711); err != nil {
					t.Fatal(err)
				}
				identity := filepath.Join(opts.StateDir, "node.json")
				if err := put.make(target, identity); err != nil {
					t.Skipf("no such name can be made here: %v", err)
				}
				// The second name is one more name of the victim's file.
				v.was = contents(t, v.dir)
				was, err := os.Lstat(identity)
				if err != nil {
					t.Fatal(err)
				}
				unit := unitText(t, opts)

				err = Install(context.Background(), opts, runner)
				if !errors.Is(err, state.ErrNodeNotAFile) {
					t.Fatalf("Install = %v, want state.ErrNodeNotAFile", err)
				}
				says(t, err, identity+put.says, "follows no link there", "Nothing was written, and nothing was stopped", "Put the identity's own file there in its place")
				var would *WouldReplaceError
				if errors.As(err, &would) {
					t.Errorf("the refusal is to replace an identity, which was not read: %+v", *would)
				}
				for _, of := range []string{another.NodeID, another.NodeCredential, another.Hostname} {
					if strings.Contains(err.Error(), of) {
						t.Errorf("the refusal says %q, which is in the file the name led to:\n%v", of, err)
					}
				}
				if len(runner.calls) != 0 {
					t.Errorf("commands were run:\n%v", runner.argv())
				}
				if got := unitText(t, opts); got != unit {
					t.Errorf("the unit was written:\n%s", got)
				}
				if got := contents(t, v.dir); got != v.was {
					t.Errorf("what the name led to changed:\n%s\nwas:\n%s", got, v.was)
				}
				if is, err := os.Lstat(identity); err != nil || !os.SameFile(was, is) || is.Mode() != was.Mode() {
					t.Errorf("the name is not as it was: %v, %v", is, err)
				}
				if _, err := os.Lstat(filepath.Join(opts.StateDir, "enrollment.json")); !errors.Is(err, fs.ErrNotExist) {
					t.Errorf("an enrollment was staged beside it: %v", err)
				}
			})
		}
	}
}
