package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/accountscli"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/sixnet"
)

// A machine has one installed service and may hold more than one identity.
// These are about the service and an identity that is, or is not, the one it
// runs.

// machine is what `leave` and `logout` find installed: no service, one that
// runs the state directory in hand, one that runs another, or one whose unit
// cannot be read. It records whether the service was uninstalled, and fails
// the command's uninstall with failing when that is set.
type machine struct {
	installed, supervises bool
	unreadable            error
	root                  bool
	failing               error
	events                *events
}

type events struct {
	mu   sync.Mutex
	list []string
}

func (e *events) add(what string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.list = append(e.list, what)
}

func (e *events) all() string {
	e.mu.Lock()
	defer e.mu.Unlock()
	return strings.Join(e.list, ", ")
}

func (m *machine) deps() accountDeps {
	return accountDeps{
		IsTerminal:       func(io.Reader) bool { return false },
		ServiceInstalled: func(sixnet.Service) bool { return m.installed },
		ServiceSupervises: func(sixnet.Service) (bool, error) {
			return m.supervises, m.unreadable
		},
		Euid: func() int {
			if m.root {
				return 0
			}
			return 501
		},
		UninstallService: func(context.Context, sixnet.Service) error {
			m.events.add("uninstall")
			return m.failing
		},
	}
}

var (
	noService       = machine{}
	thisDirectory   = machine{installed: true, supervises: true, root: true}
	otherDirectory  = machine{installed: true}
	unreadableUnit  = machine{installed: true, unreadable: errors.New("the installed service's unit cannot be read: permission denied")}
	thisAndNotRoot  = machine{installed: true, supervises: true}
	otherAndNotRoot = machine{installed: true}
)

// origin answers `leave` as the control plane does, and says it was asked.
func revokingOrigin(t *testing.T, seen *events) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen.add("revoke " + r.URL.Path)
		_, _ = io.WriteString(w, `{"status":"revoked"}`)
	}))
	t.Cleanup(server.Close)
	return server
}

func run6net(t *testing.T, m machine, args ...string) (code int, out, stderr string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()
	var o, e bytes.Buffer
	code = runWithDeps(ctx, args, nil, &o, &e, sixnet.Service.CheckOwner, m.deps())
	return code, o.String(), e.String()
}

func TestLeaveUninstallsOnlyTheServiceThatRunsTheDirectoryItLeaves(t *testing.T) {
	for name, tc := range map[string]struct {
		machine machine
		want    string
		leaves  bool
		says    string
	}{
		"no service installed":                           {noService, "revoke /overlay/self/revoke", true, ""},
		"the service runs this directory":                {thisDirectory, "uninstall, revoke /overlay/self/revoke", true, ""},
		"the service runs another directory":             {otherDirectory, "revoke /overlay/self/revoke", true, "another state directory"},
		"the service runs another, and this is not root": {otherAndNotRoot, "revoke /overlay/self/revoke", true, "another state directory"},
		"the unit cannot be read":                        {unreadableUnit, "", false, "Nothing was removed"},
	} {
		t.Run(name, func(t *testing.T) {
			seen := &events{}
			m := tc.machine
			m.events = seen
			origin := revokingOrigin(t, seen)
			dir := t.TempDir()
			store := &state.Store{Dir: dir}
			mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: origin.URL}))
			mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-1"}))

			code, _, stderr := run6net(t, m, "leave", "--state-dir", dir)

			if got := seen.all(); got != tc.want {
				t.Fatalf("what happened, in order: %q, want %q", got, tc.want)
			}
			if (code == 0) != tc.leaves || store.HoldsMachine() == tc.leaves {
				t.Fatalf("leave = %d, identity still there %t: %s", code, store.HoldsMachine(), stderr)
			}
			if !strings.Contains(stderr, tc.says) || (tc.says == "" && strings.Contains(stderr, "state directory")) {
				t.Fatalf("it said %q, want %q", stderr, tc.says)
			}
		})
	}
}

// The service's own directory, and not root: leave stops before it has
// revoked anything, as it always has.
func TestLeaveOfTheServicesOwnDirectoryStopsWhenTheServiceCannotBeRemoved(t *testing.T) {
	seen := &events{}
	m := thisDirectory
	m.events = seen
	m.failing = errors.New("uninstall requires root")
	origin := revokingOrigin(t, seen)
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: origin.URL}))

	code, _, stderr := run6net(t, m, "leave", "--state-dir", dir)

	if code == 0 || !strings.Contains(stderr, "requires root") {
		t.Fatalf("leave = %d: %s", code, stderr)
	}
	if got := seen.all(); got != "uninstall" || !store.HoldsMachine() {
		t.Fatalf("after a failed uninstall: %q, identity there %t", got, store.HoldsMachine())
	}
}

// account answers `logout` as the accounts service does. during, when set,
// is run while the command waits for its answer.
type account struct {
	seen    *events
	removes string
	status  int
	during  func()
}

func (a *account) server(t *testing.T) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		a.seen.add(r.Method + " " + r.URL.Path)
		if a.during != nil {
			a.during()
		}
		w.Header().Set("Content-Type", "application/json")
		if a.status != 0 {
			w.WriteHeader(a.status)
			_ = json.NewEncoder(w).Encode(map[string]any{"error": "unauthorized"})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"removed": a.removes, "in_force": true})
	}))
	t.Cleanup(server.Close)
	return server
}

// signedIn is a state directory holding a device that `6net login` joined,
// and its login.
func signedIn(t *testing.T, origin string) (dir string, node *state.Store, auth *accountscli.AuthStore) {
	t.Helper()
	dir = t.TempDir()
	node = &state.Store{Dir: dir}
	auth = &accountscli.AuthStore{Dir: dir}
	mustDo(t, node.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: origin}))
	mustDo(t, node.StartClaims(joinedNode, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-1"}))
	mustDo(t, auth.Save(accountscli.Credentials{Origin: origin, Token: "6nc_token", NodeID: joinedNode}))
	return dir, node, auth
}

func loggedIn(auth *accountscli.AuthStore) bool {
	_, err := auth.Load()
	return !errors.Is(err, accountscli.ErrNotLoggedIn)
}

func TestLogoutSettlesTheServiceBeforeItAsksTheAccount(t *testing.T) {
	const asked = "DELETE /cli/v1/device"
	for name, tc := range map[string]struct {
		machine machine
		want    string
		done    bool
		says    string
	}{
		"no service installed":                           {noService, asked, true, ""},
		"the service runs this directory":                {thisDirectory, asked + ", uninstall", true, ""},
		"the service runs another directory":             {otherDirectory, asked, true, "another state directory"},
		"the service runs another, and this is not root": {otherAndNotRoot, asked, true, "another state directory"},
		// Both of these used to be found out after the account had removed
		// the device, which could not be taken back.
		"the unit cannot be read":                     {unreadableUnit, "", false, "Nothing was removed, here or from your account"},
		"the service runs this, and this is not root": {thisAndNotRoot, "", false, "sudo 6net logout"},
	} {
		t.Run(name, func(t *testing.T) {
			seen := &events{}
			m := tc.machine
			m.events = seen
			accounts := (&account{seen: seen, removes: joinedNode}).server(t)
			dir, node, auth := signedIn(t, accounts.URL)

			code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)

			if got := seen.all(); got != tc.want {
				t.Fatalf("what happened, in order: %q, want %q", got, tc.want)
			}
			if (code == 0) != tc.done {
				t.Fatalf("logout = %d: %s%s", code, out, stderr)
			}
			if node.HoldsMachine() == tc.done || loggedIn(auth) == tc.done {
				t.Fatalf("after logout = %d: identity there %t, login there %t", code, node.HoldsMachine(), loggedIn(auth))
			}
			if !strings.Contains(stderr, tc.says) || (tc.says == "" && strings.Contains(stderr, "state directory")) {
				t.Fatalf("it said %q, want %q", stderr, tc.says)
			}
		})
	}
}

// A device another tenant may hold keeps its key and its service at logout
// (the claims record decides), so logging out of it needs no root even where
// the service runs its directory.
func TestLogoutOfADeviceThatKeepsItsKeyNeedsNoRoot(t *testing.T) {
	seen := &events{}
	m := thisAndNotRoot
	m.events = seen
	accounts := (&account{seen: seen, removes: joinedNode}).server(t)
	dir, node, auth := signedIn(t, accounts.URL)
	addClaim(t, node, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"})

	code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)

	if code != 0 || seen.all() != "DELETE /cli/v1/device" {
		t.Fatalf("logout = %d, %q: %s%s", code, seen.all(), out, stderr)
	}
	if !node.HoldsMachine() || loggedIn(auth) {
		t.Fatalf("identity there %t, login there %t", node.HoldsMachine(), loggedIn(auth))
	}
}

// The account removes the device and ends the login in one answer. A logout
// that is stopped after that answer has a login the account no longer knows,
// and run again it must finish here and not ask.
func TestLogoutRunAgainFinishesWhatTheAccountAlreadyDid(t *testing.T) {
	seen := &events{}
	a := &account{seen: seen, removes: joinedNode}
	accounts := a.server(t)
	dir, node, auth := signedIn(t, accounts.URL)

	m := thisDirectory
	m.events = seen
	m.failing = errors.New("systemctl: connection timed out")
	code, _, stderr := run6net(t, m, "logout", "--state-dir", dir)
	if code == 0 || !strings.Contains(stderr, "Run `6net logout` again") {
		t.Fatalf("the first logout = %d: %s", code, stderr)
	}
	if !node.HoldsMachine() || !loggedIn(auth) {
		t.Fatal("the first logout removed something it had not finished with")
	}

	// The login ended with the device, as the accounts service ends it.
	a.status = http.StatusUnauthorized
	m.failing = nil
	seen.list = nil
	code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)

	if code != 0 {
		t.Fatalf("logout run again = %d: %s%s", code, out, stderr)
	}
	if got := seen.all(); got != "uninstall" {
		t.Fatalf("run again: %q, want only the uninstall", got)
	}
	if node.HoldsMachine() || loggedIn(auth) {
		t.Fatalf("run again left something: identity there %t, login there %t", node.HoldsMachine(), loggedIn(auth))
	}
	if !strings.Contains(out, "removed this device when logout was last run") {
		t.Fatalf("it does not say why the account was not asked: %s", out)
	}
}

// What an earlier logout wrote down is about one device. It says nothing of
// the identity a later join put in the same directory.
func TestWhatLogoutWroteDownIsAboutOneDevice(t *testing.T) {
	seen := &events{}
	m := noService
	m.events = seen
	accounts := (&account{seen: seen, removes: joinedNode}).server(t)
	dir, node, auth := signedIn(t, accounts.URL)
	mustDo(t, auth.Save(accountscli.Credentials{Origin: accounts.URL, Token: "6nc_token", NodeID: joinedNode, RemovedNodeID: "some-earlier-node"}))

	code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)

	if code != 0 || seen.all() != "DELETE /cli/v1/device" {
		t.Fatalf("logout = %d, %q: %s%s", code, seen.all(), out, stderr)
	}
	if node.HoldsMachine() || loggedIn(auth) {
		t.Fatal("the device the account removed is still here")
	}
}

// A login the account no longer knows, with nothing written down. The device
// was removed some other way, or the login only ended with the device still
// the account's, and which it is cannot be asked.
func TestLogoutWithALoginThatHasEnded(t *testing.T) {
	t.Run("the device is known to be revoked: finished here", func(t *testing.T) {
		seen := &events{}
		m := thisDirectory
		m.events = seen
		accounts := (&account{seen: seen, status: http.StatusUnauthorized}).server(t)
		dir, node, auth := signedIn(t, accounts.URL)
		mustDo(t, node.SaveStatus(state.Status{WrittenAt: time.Now(), State: state.StateRevoked}))

		code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)

		if code != 0 || seen.all() != "DELETE /cli/v1/device, uninstall" {
			t.Fatalf("logout = %d, %q: %s%s", code, seen.all(), out, stderr)
		}
		if node.HoldsMachine() || loggedIn(auth) {
			t.Fatalf("identity there %t, login there %t", node.HoldsMachine(), loggedIn(auth))
		}
	})

	t.Run("the device may be live: nothing is removed, and both ways on are named", func(t *testing.T) {
		seen := &events{}
		m := thisDirectory
		m.events = seen
		accounts := (&account{seen: seen, status: http.StatusUnauthorized}).server(t)
		dir, node, auth := signedIn(t, accounts.URL)

		code, _, stderr := run6net(t, m, "logout", "--state-dir", dir)

		if code == 0 || seen.all() != "DELETE /cli/v1/device" {
			t.Fatalf("logout = %d, %q: %s", code, seen.all(), stderr)
		}
		if !node.HoldsMachine() || !loggedIn(auth) {
			t.Fatalf("something was removed: identity there %t, login there %t", node.HoldsMachine(), loggedIn(auth))
		}
		for _, want := range []string{"Nothing was removed", "6net login", "sudo 6net leave"} {
			if !strings.Contains(stderr, want) {
				t.Fatalf("it does not say %q: %s", want, stderr)
			}
		}
	})

	t.Run("no device here, as after leave: the login is deleted", func(t *testing.T) {
		seen := &events{}
		m := otherDirectory
		m.events = seen
		accounts := (&account{seen: seen, status: http.StatusUnauthorized}).server(t)
		dir := t.TempDir()
		auth := &accountscli.AuthStore{Dir: dir}
		mustDo(t, auth.Save(accountscli.Credentials{Origin: accounts.URL, Token: "6nc_token", NodeID: joinedNode}))

		code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)

		if code != 0 || seen.all() != "DELETE /cli/v1/device" || loggedIn(auth) {
			t.Fatalf("logout = %d, %q, login there %t: %s%s", code, seen.all(), loggedIn(auth), out, stderr)
		}
	})

	t.Run("an answer that is not about the login changes nothing", func(t *testing.T) {
		seen := &events{}
		m := thisDirectory
		m.events = seen
		accounts := (&account{seen: seen, status: http.StatusServiceUnavailable}).server(t)
		dir, node, auth := signedIn(t, accounts.URL)
		mustDo(t, node.SaveStatus(state.Status{WrittenAt: time.Now(), State: state.StateRevoked}))

		code, _, stderr := run6net(t, m, "logout", "--state-dir", dir)

		if code == 0 || seen.all() != "DELETE /cli/v1/device" || !node.HoldsMachine() || !loggedIn(auth) {
			t.Fatalf("logout = %d, %q: %s", code, seen.all(), stderr)
		}
	})
}

// Nothing is written through a state directory that is a symbolic link, by
// leave or by logout. Found out after the service was removed or the account
// had taken the device, that would leave the machine half withdrawn, so it is
// found out first: the service is not touched and nobody is asked. The
// directory the link leads to, named as itself, leaves as it always did.
func TestLeaveAndLogoutRefuseALinkedDirectoryBeforeAnythingIsDone(t *testing.T) {
	for _, m := range []machine{thisDirectory, otherDirectory, noService} {
		seen := &events{}
		m.events = seen
		origin := revokingOrigin(t, seen)
		dir := t.TempDir()
		store := &state.Store{Dir: dir}
		mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: origin.URL}))
		mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-1"}))
		link := filepath.Join(t.TempDir(), "link")
		mustDo(t, os.Symlink(dir, link))

		code, _, stderr := run6net(t, m, "leave", "--state-dir", link)

		if code == 0 || seen.all() != "" || !store.HoldsMachine() {
			t.Fatalf("leave by a link = %d, did %q, identity there %t: %s", code, seen.all(), store.HoldsMachine(), stderr)
		}
		if !strings.Contains(stderr, "symbolic link") || !strings.Contains(stderr, "Nothing was removed") {
			t.Fatalf("leave by a link said %q", stderr)
		}
	}

	for _, m := range []machine{thisDirectory, otherDirectory, noService} {
		seen := &events{}
		m.events = seen
		accounts := (&account{seen: seen, removes: joinedNode}).server(t)
		dir, node, auth := signedIn(t, accounts.URL)
		link := filepath.Join(t.TempDir(), "link")
		mustDo(t, os.Symlink(dir, link))

		code, _, stderr := run6net(t, m, "logout", "--state-dir", link)

		if code == 0 || seen.all() != "" || !node.HoldsMachine() || !loggedIn(auth) {
			t.Fatalf("logout by a link = %d, did %q, identity there %t, login there %t: %s", code, seen.all(), node.HoldsMachine(), loggedIn(auth), stderr)
		}
		if !strings.Contains(stderr, "symbolic link") || !strings.Contains(stderr, "Nothing was removed") {
			t.Fatalf("logout by a link said %q", stderr)
		}
	}
}

// unfit makes a state directory that leave and logout could not take: one
// that others may write in, or one that is another account's. The second is
// made by running the command as another account than the one that made the
// directory, which is what root is to a person's directory.
var unfit = map[string]func(t *testing.T, dir string){
	"writable by its group": func(t *testing.T, dir string) { mustDo(t, os.Chmod(dir, 0o775)) },
	"writable by everybody": func(t *testing.T, dir string) { mustDo(t, os.Chmod(dir, 0o777)) },
	"another account's, and the command is root": func(t *testing.T, dir string) {
		t.Cleanup(state.As(0))
		if os.Geteuid() == 0 {
			t.Skip("root made the directory")
		}
	},
}

// Leave withdraws the device by taking its state directory. A directory it
// would not be given is found before the service is touched, and not after
// the service is gone and the device still on 6net.
func TestLeaveRefusesADirectoryItCouldNotTakeBeforeTheServiceIsTouched(t *testing.T) {
	for name, spoil := range unfit {
		for _, m := range []machine{thisDirectory, otherDirectory, noService} {
			t.Run(name, func(t *testing.T) {
				seen := &events{}
				m.events = seen
				origin := revokingOrigin(t, seen)
				dir := t.TempDir()
				store := &state.Store{Dir: dir}
				mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: origin.URL}))
				mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-1"}))
				spoil(t, dir)

				code, _, stderr := run6net(t, m, "leave", "--state-dir", dir)

				if code == 0 || seen.all() != "" || !store.HoldsMachine() {
					t.Fatalf("leave = %d, did %q, identity there %t: %s", code, seen.all(), store.HoldsMachine(), stderr)
				}
				if !strings.Contains(stderr, "owned by the running account and writable only by it") || !strings.Contains(stderr, "Nothing was removed") {
					t.Fatalf("leave said %q", stderr)
				}
			})
		}
	}
}

// The service is removed, and then the device cannot be withdrawn: the
// control plane does not answer, or says no. "Nothing was removed from this
// machine" is what a leave that touched no service says, and here it would
// be false.
func TestLeaveThatRemovedTheServiceAndCouldNotWithdrawSaysWhatIsLeft(t *testing.T) {
	refusing := func(t *testing.T, seen *events) string {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			seen.add("revoke " + r.URL.Path)
			w.WriteHeader(http.StatusServiceUnavailable)
		}))
		t.Cleanup(server.Close)
		return server.URL
	}
	unreachable := func(t *testing.T, _ *events) string {
		server := httptest.NewServer(http.NotFoundHandler())
		server.Close()
		return server.URL
	}
	for name, origin := range map[string]func(*testing.T, *events) string{"the control plane says no": refusing, "the control plane does not answer": unreachable} {
		t.Run(name, func(t *testing.T) {
			leave := func(m machine) (string, *events, *state.Store) {
				seen := &events{}
				m.events = seen
				dir := t.TempDir()
				store := &state.Store{Dir: dir}
				mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: origin(t, seen)}))
				code, _, stderr := run6net(t, m, "leave", "--state-dir", dir)
				if code == 0 || !store.HoldsMachine() {
					t.Fatalf("leave = %d, identity there %t: %s", code, store.HoldsMachine(), stderr)
				}
				return stderr, seen, store
			}

			said, seen, _ := leave(thisDirectory)
			if !strings.HasPrefix(seen.all(), "uninstall") {
				t.Fatalf("the service was not removed first: %q", seen.all())
			}
			if strings.Contains(said, "Nothing was removed") {
				t.Fatalf("the service was removed, and leave says that nothing was: %q", said)
			}
			for _, want := range []string{"service had been stopped and removed", "identity was kept", "Run leave again to finish", "confirm"} {
				if !strings.Contains(said, want) {
					t.Fatalf("leave does not say %q: %q", want, said)
				}
			}

			// With no service of this directory's, nothing was removed, and
			// it says so as it always has.
			for _, m := range []machine{noService, otherDirectory} {
				said, seen, _ := leave(m)
				if strings.Contains(seen.all(), "uninstall") {
					t.Fatalf("a service that is not this directory's was removed: %q", seen.all())
				}
				if !strings.Contains(said, "Nothing was removed from this machine") || strings.Contains(said, "stopped and removed") {
					t.Fatalf("leave with nothing removed said %q", said)
				}
			}
		})
	}
}

// Logout is refused a directory it could not take before the account is
// asked: the account's answer cannot be taken back. Root on a person's
// directory is the case that matters most. It used to have the account remove
// the device, write the login again as root in the person's directory, and
// then stop at the owner check.
func TestLogoutRefusesADirectoryItCouldNotTakeBeforeTheAccountIsAsked(t *testing.T) {
	for name, spoil := range unfit {
		for _, m := range []machine{thisDirectory, otherDirectory, noService} {
			t.Run(name, func(t *testing.T) {
				seen := &events{}
				m.events = seen
				accounts := (&account{seen: seen, removes: joinedNode}).server(t)
				dir, node, auth := signedIn(t, accounts.URL)
				login := filepath.Join(dir, "accounts", "auth.json")
				before, err := os.ReadFile(login)
				mustDo(t, err)
				was, err := os.Stat(login)
				mustDo(t, err)
				spoil(t, dir)

				code, _, stderr := run6net(t, m, "logout", "--state-dir", dir)

				if code == 0 || seen.all() != "" || !node.HoldsMachine() || !loggedIn(auth) {
					t.Fatalf("logout = %d, did %q, identity there %t, login there %t: %s", code, seen.all(), node.HoldsMachine(), loggedIn(auth), stderr)
				}
				if !strings.Contains(stderr, "owned by the running account and writable only by it") || !strings.Contains(stderr, "Nothing was removed, here or from your account") {
					t.Fatalf("logout said %q", stderr)
				}
				// Nothing was written: the login is the file it was.
				after, err := os.ReadFile(login)
				mustDo(t, err)
				now, err := os.Stat(login)
				mustDo(t, err)
				if string(after) != string(before) || !os.SameFile(was, now) {
					t.Fatal("logout was refused, and wrote the login again")
				}
			})
		}
	}
}

// The account can be a long time answering, and the directory's name can come
// to lead somewhere else meanwhile. What logout writes down of the answer
// goes into the directory it checked, by way of that directory, and nothing
// is done in the one the name now leads to.
func TestLogoutWritesTheAccountsAnswerInTheDirectoryItChecked(t *testing.T) {
	seen := &events{}
	a := &account{seen: seen, removes: joinedNode}
	accounts := a.server(t)
	dir, _, _ := signedIn(t, accounts.URL)
	moved := dir + ".moved"

	// Another identity, with a login of its own, as the machine's own
	// directory would be.
	decoy := t.TempDir()
	decoyNode := &state.Store{Dir: decoy}
	decoyAuth := &accountscli.AuthStore{Dir: decoy}
	mustDo(t, decoyNode.SaveNode(state.Node{NodeID: "01950000-0000-7000-8000-0000000000aa", NodeCredential: "other", Origin: accounts.URL}))
	mustDo(t, decoyAuth.Save(accountscli.Credentials{Origin: accounts.URL, Token: "6nc_other", NodeID: "01950000-0000-7000-8000-0000000000aa"}))
	decoyLogin, err := os.ReadFile(decoyAuth.Path())
	mustDo(t, err)

	a.during = func() {
		mustDo(t, os.Rename(dir, moved))
		mustDo(t, os.Symlink(decoy, dir))
	}
	m := thisDirectory
	m.events = seen
	code, out, stderr := run6net(t, m, "logout", "--state-dir", dir)

	if code == 0 || seen.all() != "DELETE /cli/v1/device" {
		t.Fatalf("logout = %d, did %q: %s%s", code, seen.all(), out, stderr)
	}
	if !strings.Contains(stderr, "was replaced by another") || !strings.Contains(stderr, joinedNode) || !strings.Contains(stderr, "nothing was removed on this machine") {
		t.Fatalf("logout said %q", stderr)
	}
	// The directory the name now leads to is as it was.
	if after, err := os.ReadFile(decoyAuth.Path()); err != nil || string(after) != string(decoyLogin) {
		t.Fatalf("the login in the directory the name now leads to was written over: %v", err)
	}
	if !decoyNode.HoldsMachine() {
		t.Fatal("the identity in the directory the name now leads to is gone")
	}
	// The directory that was checked holds what the account said.
	movedNode := &state.Store{Dir: moved}
	movedAuth := &accountscli.AuthStore{Dir: moved}
	creds, err := movedAuth.Load()
	if err != nil || creds.RemovedNodeID != joinedNode {
		t.Fatalf("the directory that was checked has %v, %v: want the account's answer written down", creds, err)
	}
	if !movedNode.HoldsMachine() {
		t.Fatal("the identity in the directory that was checked is gone")
	}

	// Put back, logout finishes there without asking the account again.
	mustDo(t, os.Remove(dir))
	mustDo(t, os.Rename(moved, dir))
	a.during, a.status = nil, http.StatusUnauthorized
	seen.list = nil
	code, out, stderr = run6net(t, m, "logout", "--state-dir", dir)
	if code != 0 || seen.all() != "uninstall" {
		t.Fatalf("logout run again = %d, did %q: %s%s", code, seen.all(), out, stderr)
	}
	if (&state.Store{Dir: dir}).HoldsMachine() || loggedIn(&accountscli.AuthStore{Dir: dir}) {
		t.Fatal("logout run again left the identity or the login")
	}
}
