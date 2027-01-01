package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/sixnet"
)

// `leave --state-dir` for a directory that is not there: no device, so
// nothing to withdraw, which is said and is exit 0, and the directory is
// not made.
func TestLeaveOfAStateDirectoryThatIsNotThereMakesNoneAndIsNoFailure(t *testing.T) {
	for _, installed := range []bool{false, true} {
		base := t.TempDir()
		dir := filepath.Join(base, "mistyped", "6net")
		uninstalls := 0
		deps := accountDeps{
			IsTerminal:        func(io.Reader) bool { return false },
			ServiceInstalled:  func(sixnet.Service) bool { return installed },
			ServiceSupervises: func(sixnet.Service) (bool, error) { return false, nil },
			UninstallService:  func(context.Context, sixnet.Service) error { uninstalls++; return nil },
			Euid:              func() int { return 0 },
		}
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"leave", "--state-dir", dir}, strings.NewReader(""), &out, &stderr, sixnet.Service.CheckOwner, deps)
		if code != 0 {
			t.Errorf("installed=%v: leave of a directory that is not there = %d:\n%s%s", installed, code, out.String(), stderr.String())
		}
		if !strings.Contains(out.String(), "There is no state directory at "+dir) || strings.Contains(out.String(), "No local identity remains") {
			t.Errorf("installed=%v: leave said:\n%s", installed, out.String())
		}
		for _, path := range []string{dir, filepath.Dir(dir)} {
			if _, err := os.Lstat(path); !os.IsNotExist(err) {
				t.Errorf("installed=%v: the leave made %s (%v)", installed, path, err)
			}
		}
		if uninstalls != 0 {
			t.Errorf("installed=%v: a service that is not this directory's was uninstalled", installed)
		}
	}
}

// An uninstall that stopped and removed the service, and then could not put
// the system's resolver back, has left nothing of itself undone. A leave
// goes on to withdraw the device and a logout to delete the key and the
// login, and each then ends with that, and not with exit 0.
func TestLeaveAndLogoutFinishWhenOnlyTheResolverWasNotRestored(t *testing.T) {
	resolver := &sixnet.ResolverError{Product: "6net", Err: errors.New("`6net cleanup --interface`: exit status 3")}
	said := []string{"the installed service was stopped and removed", "resolver configuration was not restored", "exit status 3", "`sudo 6net cleanup --interface`"}

	t.Run("leave", func(t *testing.T) {
		seen := &events{}
		m := thisDirectory
		m.events, m.failing, m.removesUnit = seen, resolver, true
		origin := revokingOrigin(t, seen)
		dir := t.TempDir()
		store := &state.Store{Dir: dir}
		mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: origin.URL}))
		joinedOnce(t, store)

		code, out, stderr := run6net(t, m, "leave", "--state-dir", dir)

		if code != 1 {
			t.Errorf("leave = %d, want 1:\n%s%s", code, out, stderr)
		}
		if got := seen.all(); got != "uninstall, revoke /overlay/self/revoke" {
			t.Errorf("what happened, in order: %q", got)
		}
		if store.HoldsMachine() {
			t.Error("the device's key is still there: the leave stopped at the resolver")
		}
		for _, piece := range said {
			if !strings.Contains(stderr, piece) {
				t.Errorf("leave does not say %q:\n%s", piece, stderr)
			}
		}
		if strings.Contains(stderr, "still on 6net") {
			t.Errorf("leave says the device is still on 6net, and it was withdrawn:\n%s", stderr)
		}
	})

	// With the withdrawal failing as well, both are said.
	t.Run("leave, and the control service refuses", func(t *testing.T) {
		seen := &events{}
		m := thisDirectory
		m.events, m.failing, m.removesUnit = seen, resolver, true
		refusing := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			seen.add("revoke")
			http.Error(w, "no", http.StatusInternalServerError)
		}))
		t.Cleanup(refusing.Close)
		dir := t.TempDir()
		store := &state.Store{Dir: dir}
		mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: refusing.URL}))
		joinedOnce(t, store)

		code, out, stderr := run6net(t, m, "leave", "--state-dir", dir)

		if code == 0 || !store.HoldsMachine() {
			t.Errorf("leave = %d, identity there %t:\n%s%s", code, store.HoldsMachine(), out, stderr)
		}
		for _, piece := range append(said, "still on 6net", "Run leave again to finish") {
			if !strings.Contains(stderr, piece) {
				t.Errorf("leave does not say %q:\n%s", piece, stderr)
			}
		}
	})

	t.Run("logout", func(t *testing.T) {
		seen := &events{}
		m := thisDirectory
		m.events, m.failing, m.removesUnit = seen, resolver, true
		accounts := (&account{seen: seen, removes: joinedNode}).server(t)
		dir, node, auth := signedIn(t, accounts.URL)

		code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)

		if code != 1 {
			t.Errorf("logout = %d, want 1:\n%s%s", code, out, stderr)
		}
		if got := seen.all(); got != "DELETE /cli/v1/device, uninstall" {
			t.Errorf("what happened, in order: %q", got)
		}
		if node.HoldsMachine() || loggedIn(auth) {
			t.Errorf("the logout stopped at the resolver: identity there %t, login there %t", node.HoldsMachine(), loggedIn(auth))
		}
		if !strings.Contains(out, "Logged out. This device has been removed from all organizations") {
			t.Errorf("logout does not say what it did:\n%s", out)
		}
		for _, piece := range said {
			if !strings.Contains(stderr, piece) {
				t.Errorf("logout does not say %q:\n%s", piece, stderr)
			}
		}
		if strings.Contains(stderr, "uninstalling the system service failed") {
			t.Errorf("logout says the uninstall failed, and the service was removed:\n%s", stderr)
		}
	})

	// Any other failure of the uninstall still stops a logout where it was.
	t.Run("logout, and the uninstall fails otherwise", func(t *testing.T) {
		seen := &events{}
		m := thisDirectory
		m.events, m.failing = seen, errors.New("the supervisor would not stop it")
		accounts := (&account{seen: seen, removes: joinedNode}).server(t)
		dir, node, _ := signedIn(t, accounts.URL)
		code, _, stderr := run6net(t, m, "logout", "--state-dir", dir)
		if code == 0 || !node.HoldsMachine() || !strings.Contains(stderr, "uninstalling the system service failed") {
			t.Errorf("logout = %d, identity there %t:\n%s", code, node.HoldsMachine(), stderr)
		}
	})
}
