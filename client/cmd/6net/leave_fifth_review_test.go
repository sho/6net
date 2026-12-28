package main

import (
	"bytes"
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/sixnet"
)

// whenRead is a terminal whose person does something before they answer.
type whenRead struct {
	once   sync.Once
	before func()
	answer io.Reader
}

func (r *whenRead) Read(p []byte) (int, error) {
	r.once.Do(r.before)
	return r.answer.Read(p)
}

// claimed makes dir a state directory holding a device that was added to
// 6net claims times.
func claimed(t *testing.T, dir, origin, id string, claims int) {
	t.Helper()
	mustDo(t, os.MkdirAll(dir, 0o700))
	store := &state.Store{Dir: dir}
	mustDo(t, store.SaveNode(state.Node{NodeID: id, NodeCredential: "cred-" + id, Origin: origin}))
	mustDo(t, store.StartClaims(id, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-1"}))
	for i := 1; i < claims; i++ {
		claim := state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-" + string(rune('1'+i))}
		if _, err := store.RecordClaim(id, claim); err != nil {
			t.Fatal(err)
		}
		mustDo(t, store.ConfirmClaim(id, claim.EnrollmentID, claim.NetworkID))
	}
	mustDo(t, os.Mkdir(filepath.Join(dir, state.TSNetDir), 0o700))
	mustDo(t, os.WriteFile(filepath.Join(dir, state.TSNetDir, "tailscaled.state"), []byte("key of "+id), 0o600))
}

// withdrawals is a control service that withdraws whatever it is asked to,
// and says which.
func withdrawals(t *testing.T, ids ...string) (origin string, asked func() []string) {
	t.Helper()
	var mu sync.Mutex
	var got []string
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		body, _ := io.ReadAll(req.Body)
		mu.Lock()
		for _, id := range ids {
			if strings.Contains(string(body), id) {
				got = append(got, id)
			}
		}
		mu.Unlock()
		_, _ = io.WriteString(w, `{"status":"revoked"}`)
	}))
	t.Cleanup(s.Close)
	return s.URL, func() []string { mu.Lock(); defer mu.Unlock(); return append([]string(nil), got...) }
}

const fifthA, fifthB = "01950000-0000-7000-8000-0000000005aa", "01950000-0000-7000-8000-0000000005bb"

// What a person is asked about is the device in the directory that was
// opened. With that directory renamed away before the question is worked
// out and another device's put there, and put back while the person reads,
// the device they are asked about and the device that is withdrawn are one.
func TestLeaveAsksAboutTheDeviceInTheDirectoryItOpened(t *testing.T) {
	origin, asked := withdrawals(t, fifthA, fifthB)
	base := t.TempDir()
	dir, aside, other := filepath.Join(base, "6net"), filepath.Join(base, "aside"), filepath.Join(base, "other")
	claimed(t, dir, origin, fifthA, 2)
	claimed(t, other, origin, fifthB, 3)

	deps := accountDeps{
		IsTerminal:        func(io.Reader) bool { return true },
		ServiceInstalled:  func(sixnet.Service) bool { return false },
		ServiceSupervises: func(sixnet.Service) (bool, error) { return false, nil },
		Euid:              func() int { return 1000 },
		// Opened, and nothing read yet: the other device's directory takes
		// the name.
		Departing: func() {
			mustDo(t, os.Rename(dir, aside))
			mustDo(t, os.Rename(other, dir))
		},
	}
	// And while the person reads the question, the first is put back.
	in := &whenRead{answer: strings.NewReader("y\n"), before: func() {
		mustDo(t, os.Rename(dir, other))
		mustDo(t, os.Rename(aside, dir))
	}}
	var out, stderr bytes.Buffer
	code := runWithDeps(t.Context(), []string{"leave", "--state-dir", dir}, in, &out, &stderr, sixnet.Service.CheckOwner, deps)
	if !strings.Contains(stderr.String(), "was added to 6net 2 times") || strings.Contains(stderr.String(), "3 times") {
		t.Errorf("the person was not asked about the device in the directory that was opened:\n%s", stderr.String())
	}
	if got := asked(); code != 0 || len(got) != 1 || got[0] != fifthA {
		t.Errorf("leave = %d, withdrew %v, want the device that was asked about:\n%s", code, got, stderr.String())
	}
	if node, err := (&state.Store{Dir: other}).LoadNode(); err != nil || node.NodeID != fifthB {
		t.Errorf("the other device was touched: %v", err)
	}
}

// Whether the machine's service is the directory's is asked after the
// person has answered, and of the directory that was opened before they
// were asked. With it renamed away while they read, and a link to the
// service's own directory put in its place, the service is another
// device's: it is left as it is, and nothing is withdrawn.
func TestLeaveAsksTheServiceAboutTheDirectoryItOpened(t *testing.T) {
	origin, asked := withdrawals(t, fifthA, fifthB)
	base := t.TempDir()
	a, b := filepath.Join(base, "a", "6net"), filepath.Join(base, "b", "6net")
	claimed(t, a, origin, fifthA, 1)
	claimed(t, b, origin, fifthB, 2)
	serviceDir, err := os.Stat(a)
	mustDo(t, err)
	opened, err := os.Stat(b)
	mustDo(t, err)

	var byName, byHeld []bool
	var uninstalls int
	deps := accountDeps{
		IsTerminal:       func(io.Reader) bool { return true },
		ServiceInstalled: func(sixnet.Service) bool { return true },
		// The machine's service runs a. Asked by the name it was given,
		// and asked of the directory that is open.
		ServiceSupervises: func(svc sixnet.Service) (bool, error) {
			named, err := os.Stat(svc.Product.StateDir)
			byName = append(byName, err == nil && os.SameFile(named, serviceDir))
			held := svc.Held()
			if held == nil || !os.SameFile(held, opened) {
				t.Errorf("the service was not asked about the directory that was opened")
				return err == nil && os.SameFile(named, serviceDir), nil
			}
			byHeld = append(byHeld, os.SameFile(held, serviceDir))
			return os.SameFile(held, serviceDir), nil
		},
		Euid: func() int { return 0 },
		UninstallService: func(context.Context, sixnet.Service) error {
			uninstalls++
			return nil
		},
	}
	in := &whenRead{answer: strings.NewReader("y\n"), before: func() {
		mustDo(t, os.Rename(filepath.Join(base, "b"), filepath.Join(base, "moved")))
		mustDo(t, os.Symlink(filepath.Join(base, "a"), filepath.Join(base, "b")))
	}}
	var out, stderr bytes.Buffer
	code := runWithDeps(t.Context(), []string{"leave", "--state-dir", b}, in, &out, &stderr, sixnet.Service.CheckOwner, deps)

	if len(byName) != 1 || !byName[0] {
		t.Fatalf("by its name the directory is not the service's (%v): the test set up nothing", byName)
	}
	if len(byHeld) != 1 || byHeld[0] || uninstalls != 0 {
		t.Errorf("the service of another device was taken for this one's: %v, %d uninstall(s)", byHeld, uninstalls)
	}
	if got := asked(); code == 0 || len(got) != 0 {
		t.Errorf("leave = %d, withdrew %v", code, got)
	}
	for _, want := range []string{"was added to 6net 2 times", "leads to another directory now than the one this command opened. The installed service is left as it is", b, "was replaced by another directory while it was held", "Nothing was withdrawn, and nothing was removed"} {
		if !strings.Contains(stderr.String(), want) {
			t.Errorf("leave does not say %q:\n%s", want, stderr.String())
		}
	}
	for dir, id := range map[string]string{a: fifthA, filepath.Join(base, "moved", "6net"): fifthB} {
		store := &state.Store{Dir: dir}
		if node, err := store.LoadNode(); err != nil || node.NodeID != id || !store.HoldsMachine() {
			t.Errorf("%s no longer holds %s whole: %v", dir, id, err)
		}
	}
}

// A leave that removed the service, withdrew the device, and then found its
// directory replaced says so once, and does not go on to say the device is
// still on 6net.
func TestLeaveThatWithdrewAndThenFoundItsDirectoryReplacedSaysSoOnce(t *testing.T) {
	base := t.TempDir()
	dir, aside, other := filepath.Join(base, "6net"), filepath.Join(base, "aside"), filepath.Join(base, "other")
	var swap sync.Once
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		// As the control service is asked: the directory goes, and another
		// takes its name.
		swap.Do(func() {
			mustDo(t, os.Rename(dir, aside))
			mustDo(t, os.Rename(other, dir))
		})
		_, _ = io.WriteString(w, `{"status":"revoked"}`)
	}))
	defer origin.Close()
	claimed(t, dir, origin.URL, fifthA, 1)
	claimed(t, other, origin.URL, fifthB, 1)

	installed := true
	deps := accountDeps{
		IsTerminal:        func(io.Reader) bool { return true },
		ServiceInstalled:  func(sixnet.Service) bool { return installed },
		ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
		Euid:              func() int { return 0 },
		UninstallService:  func(context.Context, sixnet.Service) error { installed = false; return nil },
	}
	var out, stderr bytes.Buffer
	code := runWithDeps(t.Context(), []string{"leave", "--yes", "--state-dir", dir}, strings.NewReader(""), &out, &stderr, sixnet.Service.CheckOwner, deps)
	if code == 0 || installed {
		t.Fatalf("leave = %d, service installed %t:\n%s", code, installed, stderr.String())
	}
	said := stderr.String()
	for _, want := range []string{dir, "was replaced by another directory while it was held", "service had been stopped and removed by then", "has been withdrawn from 6net", "Its key and its record are still on this machine", "Run leave again on the directory that holds them"} {
		if !strings.Contains(said, want) {
			t.Errorf("leave does not say %q:\n%s", want, said)
		}
	}
	for _, untrue := range []string{"still on 6net", "othing was removed", "it withdraws the machine", "identity was kept"} {
		if strings.Contains(said, untrue) {
			t.Errorf("leave says %q, which is not so:\n%s", untrue, said)
		}
	}
	for at, id := range map[string]string{aside: fifthA, dir: fifthB} {
		store := &state.Store{Dir: at}
		if node, err := store.LoadNode(); err != nil || node.NodeID != id || !store.HoldsMachine() {
			t.Errorf("%s no longer holds %s whole: %v", at, id, err)
		}
	}
}
