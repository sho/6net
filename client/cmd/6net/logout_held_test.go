package main

import (
	"context"
	"io"
	"net/http"
	"os"
	"path/filepath"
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

// holder is a state directory held by a program that is running the device
// there, until it is closed.
type holder struct{ release func() }

func (h holder) Close() error { h.release(); return nil }

// running holds a state directory as another program of this version that is
// running the device there does, its lock file and the directory both, until it
// is closed. state.Occupy would hold it for this one (state.ErrHeldHere).
func running(t *testing.T, dir string) holder {
	t.Helper()
	file, err := os.OpenFile(filepath.Join(dir, ".lock"), os.O_RDONLY|os.O_CREATE, 0o600)
	mustDo(t, err)
	t.Cleanup(func() { file.Close() })
	mustDo(t, unix.Flock(int(file.Fd()), unix.LOCK_EX|unix.LOCK_NB))
	held := runningBefore(t, dir)
	return holder{release: func() { held.Close(); file.Close() }}
}

// runningBefore holds a state directory as every program from before the
// lock was a file does, and as anything else that has the directory open
// can: the lock on the directory alone.
func runningBefore(t *testing.T, dir string) *os.File {
	t.Helper()
	held, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY, 0)
	mustDo(t, err)
	t.Cleanup(func() { held.Close() })
	mustDo(t, unix.Flock(int(held.Fd()), unix.LOCK_EX|unix.LOCK_NB))
	return held
}

// isHeld reports whether something holds the lock on dir, by trying it.
func isHeld(t *testing.T, dir string) bool {
	t.Helper()
	try, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY, 0)
	mustDo(t, err)
	defer try.Close()
	switch err := unix.Flock(int(try.Fd()), unix.LOCK_EX|unix.LOCK_NB); err {
	case nil:
		return false
	case unix.EWOULDBLOCK:
		return true
	default:
		t.Fatalf("trying the lock on %s: %v", dir, err)
		return false
	}
}

// The directory's lock is taken before the account is asked. A device that
// something else is running, with no installed service to stop, is busy,
// and the account has been asked nothing: it used to be asked first, so
// that the device was gone from the account, the key was kept, and only a
// second run could finish. Nothing is written down, since there is nothing
// to write. Run again once the directory is free, logout asks the account
// and finishes.
func TestLogoutOfADirectorySomethingElseHoldsAsksTheAccountNothing(t *testing.T) {
	t.Run("held by a current 6net", func(t *testing.T) {
		logoutOfAHeldDirectory(t, func(t *testing.T, dir string) io.Closer { return running(t, dir) }, state.ErrBusy.Error())
	})
	// The lock on the directory alone, which is every 6net from before the
	// lock was a file and anything else that has the directory open.
	t.Run("held by what is not a current 6net", func(t *testing.T) {
		logoutOfAHeldDirectory(t, func(t *testing.T, dir string) io.Closer { return runningBefore(t, dir) }, "is locked while its lock file (.lock) is free")
	})
}

func logoutOfAHeldDirectory(t *testing.T, hold func(*testing.T, string) io.Closer, says string) {
	seen := &events{}
	accounts := (&account{seen: seen, removes: joinedNode}).server(t)
	dir, node, auth := signedIn(t, accounts.URL)
	daemon := hold(t, dir)

	m := noService
	m.root = true
	m.events = seen
	code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)
	if got := seen.all(); got != "" {
		t.Fatalf("logout of a directory that is in use did %q, want the account asked nothing: %s%s", got, out, stderr)
	}
	if code != 75 {
		t.Errorf("logout of a directory that is in use exited %d, want 75, the one answer for a directory that is held", code)
	}
	for _, want := range []string{says, "Nothing was removed, here or from your account"} {
		if !strings.Contains(stderr, want) {
			t.Errorf("logout did not say %q:\n%s", want, stderr)
		}
	}
	if !node.HoldsMachine() {
		t.Error("the identity was deleted in a directory something else holds")
	}
	if creds, err := auth.Load(); err != nil || creds.RemovedNodeID != "" || creds.Token == "" {
		t.Errorf("the login is %+v, %v: want it kept as it was, with nothing written down", creds, err)
	}

	mustDo(t, daemon.Close())
	code, out, stderr = run6net(t, m, "logout", "--state-dir", dir)
	if code != 0 || seen.all() != "DELETE /cli/v1/device" {
		t.Fatalf("logout run again = %d, did %q: %s%s", code, seen.all(), out, stderr)
	}
	if node.HoldsMachine() || loggedIn(auth) {
		t.Error("logout run again left the identity or the login")
	}
}

// The lock is the command's for as long as the account takes to answer: a
// program that starts on the directory in that time finds it held, and
// cannot be running a device the account is in the middle of removing. It
// is the command's still when it deletes the key, and let go when it ends.
func TestLogoutHoldsTheDirectoryWhileTheAccountIsAsked(t *testing.T) {
	seen := &events{}
	a := &account{seen: seen, removes: joinedNode}
	accounts := a.server(t)
	dir, node, auth := signedIn(t, accounts.URL)
	held := false
	a.during = func() { held = isHeld(t, dir) }

	m := noService
	m.root = true
	m.events = seen
	code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)
	if code != 0 || seen.all() != "DELETE /cli/v1/device" {
		t.Fatalf("logout = %d, did %q: %s%s", code, seen.all(), out, stderr)
	}
	if !held {
		t.Error("the directory was not held while the account was asked")
	}
	if node.HoldsMachine() || loggedIn(auth) {
		t.Error("logout left the identity or the login")
	}
	if isHeld(t, dir) {
		t.Error("the directory is still held after logout ended")
	}
}

// A logout that an earlier one began, where the account had already removed
// the device, has nothing to ask the account. Beside something that holds
// the directory it is busy all the same, says what the account did and that
// nothing was removed here, and finishes once the directory is free.
func TestLogoutThatHasOnlyToFinishIsBusyOnAHeldDirectoryAndSaysWhatWasDone(t *testing.T) {
	seen := &events{}
	accounts := (&account{seen: seen, status: http.StatusUnauthorized}).server(t)
	dir, node, auth := signedIn(t, accounts.URL)
	creds, err := auth.Load()
	mustDo(t, err)
	creds.RemovedNodeID = joinedNode
	mustDo(t, auth.Save(creds))
	daemon := running(t, dir)

	m := noService
	m.root = true
	m.events = seen
	code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)
	if code != 75 || seen.all() != "" {
		t.Fatalf("logout = %d, did %q: %s%s", code, seen.all(), out, stderr)
	}
	for _, want := range []string{state.ErrBusy.Error(), "Your account removed this device when logout was last run", "nothing was removed on this machine"} {
		if !strings.Contains(stderr, want) {
			t.Errorf("logout did not say %q:\n%s", want, stderr)
		}
	}
	if strings.Contains(stderr, "or from your account") {
		t.Errorf("logout says nothing was removed from the account, which removed the device last time:\n%s", stderr)
	}
	if !node.HoldsMachine() || !loggedIn(auth) {
		t.Error("something was deleted in a directory something else holds")
	}

	mustDo(t, daemon.Close())
	code, out, stderr = run6net(t, m, "logout", "--state-dir", dir)
	if code != 0 || seen.all() != "" {
		t.Fatalf("logout run again = %d, did %q: %s%s", code, seen.all(), out, stderr)
	}
	if node.HoldsMachine() || loggedIn(auth) {
		t.Error("logout run again left the identity or the login")
	}
}

// A device that keeps its key at logout, because another organization may
// hold it, loses its login and nothing else, and that never needed the
// lock: the daemon that runs it for the other organization goes on running
// it. It still does not: the account is asked, the login is deleted, the
// key stays, and the daemon's hold is not disturbed.
func TestLogoutOfADeviceThatKeepsItsKeyDoesNotWantTheLock(t *testing.T) {
	seen := &events{}
	accounts := (&account{seen: seen, removes: joinedNode}).server(t)
	dir, node, auth := signedIn(t, accounts.URL)
	addClaim(t, node, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"})
	running(t, dir)

	m := noService
	m.events = seen
	code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)
	if code != 0 || seen.all() != "DELETE /cli/v1/device" {
		t.Fatalf("logout = %d, did %q: %s%s", code, seen.all(), out, stderr)
	}
	if !node.HoldsMachine() || loggedIn(auth) {
		t.Fatalf("identity there %t, login there %t: want the key kept and the login gone", node.HoldsMachine(), loggedIn(auth))
	}
	if !isHeld(t, dir) {
		t.Error("the daemon's hold on the directory was disturbed")
	}
}

// Where the installed service runs this directory, its daemon is what holds
// the lock, and it is stopped only after the account has answered. So that
// logout does not take the lock first, which it could never get: the
// account is asked, the service is removed, and then the directory is
// locked and emptied.
func TestLogoutOfTheServicesOwnDirectoryStillAsksTheAccountBeforeItStopsTheDaemon(t *testing.T) {
	seen := &events{}
	accounts := (&account{seen: seen, removes: joinedNode}).server(t)
	dir, node, auth := signedIn(t, accounts.URL)
	daemon := running(t, dir)

	m := thisDirectory
	m.events = seen
	// The service's daemon lets the directory go when the service is stopped.
	m.whileStopping = func() { mustDo(t, daemon.Close()) }
	code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)
	if code != 0 || seen.all() != "DELETE /cli/v1/device, uninstall" {
		t.Fatalf("logout = %d, did %q: %s%s", code, seen.all(), out, stderr)
	}
	if node.HoldsMachine() || loggedIn(auth) {
		t.Error("logout left the identity or the login")
	}
}

// What is left of the old order is a moment: the installed service ran the
// directory, the account was asked, the service was removed, and something
// else has the directory by the time this command comes to lock it. The key
// and the login are still deleted only under the lock, so that is busy,
// with the device gone from the account, which is written down, and nothing
// deleted. Run again once the directory is free, logout finishes without
// asking the account.
func TestLogoutThatFindsTheDirectoryHeldAfterTheServiceWasRemovedDeletesNothing(t *testing.T) {
	seen := &events{}
	accounts := (&account{seen: seen, removes: joinedNode}).server(t)
	dir, node, auth := signedIn(t, accounts.URL)
	// It holds the directory still when the service has been removed.
	other := running(t, dir)

	m := thisDirectory
	m.events = seen
	code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)
	if code != 75 || seen.all() != "DELETE /cli/v1/device, uninstall" {
		t.Fatalf("logout = %d, did %q: %s%s", code, seen.all(), out, stderr)
	}
	if !strings.Contains(stderr, state.ErrBusy.Error()) {
		t.Errorf("logout did not say the directory is in use:\n%s", stderr)
	}
	if !node.HoldsMachine() {
		t.Error("the identity was deleted in a directory something else holds")
	}
	if creds, err := auth.Load(); err != nil || creds.RemovedNodeID != joinedNode {
		t.Errorf("the login is %+v, %v: want it kept, with the account's answer written down", creds, err)
	}

	mustDo(t, other.Close())
	seen.list = nil
	// The service is gone: the first run removed it.
	m.installed, m.supervises = false, false
	code, out, stderr = run6net(t, m, "logout", "--state-dir", dir)
	if code != 0 || seen.all() != "" {
		t.Fatalf("logout run again = %d, did %q: %s%s", code, seen.all(), out, stderr)
	}
	if node.HoldsMachine() || loggedIn(auth) {
		t.Error("logout run again left the identity or the login")
	}
}
