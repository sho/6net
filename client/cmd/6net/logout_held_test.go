package main

import (
	"context"
	"io"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/accountscli"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/sixnet"
)

// A logout opens its state directory once, and the machine's service is
// asked about what was opened, by device and inode, when the question is put
// and when the service is removed: not about whatever the directory's name
// leads to at the time.
func TestLogoutAsksTheServiceAboutTheDirectoryItOpened(t *testing.T) {
	seen := &events{}
	accounts := (&account{seen: seen, removes: joinedNode}).server(t)
	dir, node, auth := signedIn(t, accounts.URL)
	there, err := os.Stat(dir)
	mustDo(t, err)

	asked := map[string]os.FileInfo{}
	deps := accountDeps{
		IsTerminal:       func(io.Reader) bool { return false },
		ServiceInstalled: func(sixnet.Service) bool { return true },
		ServiceSupervises: func(svc sixnet.Service) (bool, error) {
			asked["supervises"] = svc.Held()
			return true, nil
		},
		UninstallService: func(_ context.Context, svc sixnet.Service) error {
			asked["uninstall"] = svc.Held()
			return nil
		},
		Euid: func() int { return 0 },
	}
	var out, stderr strings.Builder
	if code := runWithDeps(t.Context(), []string{"logout", "--state-dir", dir}, nil, &out, &stderr, sixnet.Service.CheckOwner, deps); code != 0 {
		t.Fatalf("logout = %d: %s%s", code, out.String(), stderr.String())
	}
	for _, when := range []string{"supervises", "uninstall"} {
		if got := asked[when]; got == nil || !os.SameFile(got, there) {
			t.Errorf("%s: the service was asked about %v, want the directory that was opened", when, got)
		}
	}
	if node.HoldsMachine() || loggedIn(auth) {
		t.Error("the logout left the identity or the login")
	}
}

// The service may be a while stopping. A directory renamed away in that
// time, with another put under its name, is not the one the account's answer
// was about: nothing in the other is read or deleted, the one that was
// opened is not emptied under a name that no longer leads to it, and the
// logout says so and is no success. It used to take the name again after
// the service was gone: a copy of the device under the name was emptied, and
// any other directory there had the logout say that this device's
// credentials were deleted, with its key still where it was.
func TestLogoutDeletesNothingUnderANameThatCameToLeadElsewhereWhileTheServiceStopped(t *testing.T) {
	const other = "01950000-0000-7000-8000-0000000000aa"
	for name, put := range map[string]string{
		"another device is put under the name":        other,
		"a copy of this device is put under the name": joinedNode,
	} {
		t.Run(name, func(t *testing.T) {
			seen := &events{}
			a := &account{seen: seen, removes: joinedNode}
			accounts := a.server(t)
			dir, _, _ := signedIn(t, accounts.URL)
			moved := dir + ".moved"

			m := thisDirectory
			m.events = seen
			var decoyNode *state.Store
			var decoyAuth *accountscli.AuthStore
			var decoyLogin []byte
			m.whileStopping = func() {
				mustDo(t, os.Rename(dir, moved))
				mustDo(t, os.Mkdir(dir, 0o700))
				decoyNode = &state.Store{Dir: dir}
				decoyAuth = &accountscli.AuthStore{Dir: dir}
				mustDo(t, decoyNode.SaveNode(state.Node{NodeID: put, NodeCredential: "other", Origin: accounts.URL}))
				mustDo(t, decoyNode.StartClaims(put, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-2"}))
				mustDo(t, decoyAuth.Save(accountscli.Credentials{Origin: accounts.URL, Token: "6nc_other", NodeID: put}))
				var err error
				decoyLogin, err = os.ReadFile(decoyAuth.Path())
				mustDo(t, err)
			}
			code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)

			if code == 0 || seen.all() != "DELETE /cli/v1/device, uninstall" {
				t.Fatalf("logout = %d, did %q: %s%s", code, seen.all(), out, stderr)
			}
			for _, want := range []string{dir, "was replaced by another directory", joinedNode, "The system service was removed", "key and the login were kept", "Run `6net logout` again"} {
				if !strings.Contains(stderr, want) {
					t.Errorf("logout did not say %q:\n%s", want, stderr)
				}
			}
			if strings.Contains(out, "Logged out") {
				t.Errorf("logout said it was done:\n%s", out)
			}
			// What the name leads to now is as it was put there.
			if !decoyNode.HoldsMachine() {
				t.Error("the identity in the directory the name now leads to is gone")
			}
			if after, err := os.ReadFile(decoyAuth.Path()); err != nil || string(after) != string(decoyLogin) {
				t.Errorf("the login in the directory the name now leads to was changed: %v", err)
			}
			// The directory that was opened keeps its key, and its login
			// with the account's answer in it.
			if !(&state.Store{Dir: moved}).HoldsMachine() {
				t.Error("the identity in the directory that was opened is gone")
			}
			if creds, err := (&accountscli.AuthStore{Dir: moved}).Load(); err != nil || creds.RemovedNodeID != joinedNode {
				t.Errorf("the directory that was opened has %v, %v: want its login, with the account's answer", creds, err)
			}

			// Put back, a second logout finishes there and asks the account
			// nothing.
			mustDo(t, os.RemoveAll(dir))
			mustDo(t, os.Rename(moved, dir))
			m = noService
			m.events = seen
			seen.list = nil
			code, out, stderr = run6net(t, m, "logout", "--state-dir", dir)
			if code != 0 || seen.all() != "" {
				t.Fatalf("logout run again = %d, did %q: %s%s", code, seen.all(), out, stderr)
			}
			if (&state.Store{Dir: dir}).HoldsMachine() || loggedIn(&accountscli.AuthStore{Dir: dir}) {
				t.Error("logout run again left the identity or the login")
			}
		})
	}
}

// Whether the device was revoked is read in the directory that was opened.
// A login the account no longer knows is finished here only for a device
// this machine's own daemon recorded as revoked, and the note that the
// account removed the device is then written into the directory that was
// opened. Read by the directory's name, a directory put there while the
// account answered, with a revoked device's record in it, had that note
// written beside a device that is not revoked: logout run again on it would
// have deleted the key of a device the account still has.
func TestLogoutReadsWhetherTheDeviceWasRevokedInTheDirectoryItOpened(t *testing.T) {
	seen := &events{}
	a := &account{seen: seen, status: http.StatusUnauthorized}
	accounts := a.server(t)
	dir, _, _ := signedIn(t, accounts.URL)
	moved := dir + ".moved"
	a.during = func() {
		mustDo(t, os.Rename(dir, moved))
		mustDo(t, os.Mkdir(dir, 0o700))
		decoy := &state.Store{Dir: dir}
		mustDo(t, decoy.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "other", Origin: accounts.URL}))
		mustDo(t, decoy.SaveStatus(state.Status{WrittenAt: time.Now(), State: state.StateRevoked}))
	}
	m := thisDirectory
	m.events = seen
	code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)

	if code == 0 || seen.all() != "DELETE /cli/v1/device" {
		t.Fatalf("logout = %d, did %q: %s%s", code, seen.all(), out, stderr)
	}
	for _, want := range []string{"the saved login has already ended", "Nothing was removed"} {
		if !strings.Contains(stderr, want) {
			t.Errorf("logout did not say %q:\n%s", want, stderr)
		}
	}
	creds, err := (&accountscli.AuthStore{Dir: moved}).Load()
	if err != nil || creds.RemovedNodeID != "" {
		t.Errorf("the directory that was opened has the login %v, %v: want it as it was, with nothing written down", creds, err)
	}
	if !(&state.Store{Dir: moved}).HoldsMachine() {
		t.Error("the identity in the directory that was opened is gone")
	}
}

// The key and the login are deleted under the directory's lock. A device
// that something else is running, with no installed service to stop, is
// busy: the account has removed it by then, which is written down, and
// nothing is deleted. Run again once the directory is free, logout finishes
// without asking the account.
func TestLogoutDeletesNothingInADirectorySomethingElseHolds(t *testing.T) {
	seen := &events{}
	accounts := (&account{seen: seen, removes: joinedNode}).server(t)
	dir, node, auth := signedIn(t, accounts.URL)

	running, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY, 0)
	mustDo(t, err)
	defer running.Close()
	mustDo(t, unix.Flock(int(running.Fd()), unix.LOCK_EX|unix.LOCK_NB))

	m := noService
	m.root = true
	m.events = seen
	code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)
	if code == 0 || seen.all() != "DELETE /cli/v1/device" {
		t.Fatalf("logout = %d, did %q: %s%s", code, seen.all(), out, stderr)
	}
	if !strings.Contains(stderr, state.ErrBusy.Error()) {
		t.Errorf("logout did not say the directory is in use:\n%s", stderr)
	}
	if code != 75 {
		t.Errorf("logout of a directory that is in use exited %d, want 75, the one answer for a directory that is held", code)
	}
	if !node.HoldsMachine() {
		t.Error("the identity was deleted in a directory something else holds")
	}
	if creds, err := auth.Load(); err != nil || creds.RemovedNodeID != joinedNode {
		t.Errorf("the login is %v, %v: want it kept, with the account's answer written down", creds, err)
	}

	mustDo(t, running.Close())
	seen.list = nil
	code, out, stderr = run6net(t, m, "logout", "--state-dir", dir)
	if code != 0 || seen.all() != "" {
		t.Fatalf("logout run again = %d, did %q: %s%s", code, seen.all(), out, stderr)
	}
	if node.HoldsMachine() || loggedIn(auth) {
		t.Error("logout run again left the identity or the login")
	}
}
