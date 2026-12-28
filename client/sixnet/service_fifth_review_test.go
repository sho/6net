package sixnet

import (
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

	"github.com/sho/6net/client/internal/state"
)

// deviceIn makes dir a state directory that holds a device.
func deviceIn(t *testing.T, dir, origin, id string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Join(dir, state.TSNetDir), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := (&state.Store{Dir: dir}).SaveNode(state.Node{Origin: origin, NodeID: id, NodeCredential: "secret-" + id, HeadURL: "https://head.example"}); err != nil {
		t.Fatal(err)
	}
}

// A leave opens its directory, and may then wait on a person. Whether the
// machine's service is that directory's is asked afterwards, and is asked of
// the directory that was opened: with it renamed away in the meantime and a
// link to the service's own directory put in its place, the name says the
// service is this device's, and it is another's.
func TestTheServiceIsAskedAboutTheDirectoryThatWasOpened(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			root, base := t.TempDir(), t.TempDir()
			a, b := filepath.Join(base, "a", "6net"), filepath.Join(base, "b", "6net")
			deviceIn(t, a, "https://control.example", "device-a")
			deviceIn(t, b, "https://control.example", "device-b")
			unit := unitFor(t, goos, root, a)
			service := func() *onDisk {
				return &onDisk{Service: serviceOn(b).loaded(root), goos: goos, root: root}
			}

			// Opened as the command opens it, and then the swap, as while a
			// person is asked.
			d := (Client{Dir: b}).Depart()
			defer d.Close()
			if err := os.Rename(filepath.Join(base, "b"), filepath.Join(base, "moved")); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(filepath.Join(base, "a"), filepath.Join(base, "b")); err != nil {
				t.Fatal(err)
			}

			// By the name, the service is this directory's now.
			if got, err := service().supervises(goos, root); err != nil || !got {
				t.Fatalf("by the name: supervises = %t, %v (the test set up nothing)", got, err)
			}
			// Asked of what was opened, it is not, and nothing is removed.
			asked := service()
			asked.of(d)
			var out strings.Builder
			uninstalled, err := Release(t.Context(), d, asked, &out)
			if err != nil || uninstalled || asked.uninstalled != 0 {
				t.Fatalf("Release = %t, %v, with %d uninstall(s)", uninstalled, err, asked.uninstalled)
			}
			if !strings.Contains(out.String(), "leads to another directory now than the one this command opened. The installed service is left as it is") {
				t.Errorf("it does not say the service was left:\n%s", out.String())
			}
			if _, err := os.Stat(unit); err != nil {
				t.Errorf("the unit is gone: %v", err)
			}
			// And the service's own uninstall, asked the same way, refuses.
			runner := &ranCommands{}
			if err := asked.Service.uninstall(t.Context(), goos, root, 0, runner); err == nil || len(runner.ran) != 0 {
				t.Errorf("uninstall = %v, ran %v", err, runner.ran)
			}
			// The leave itself then finds its directory replaced.
			if err := d.Leave(t.Context()); !errors.Is(err, state.ErrReplaced) {
				t.Errorf("Leave = %v, want the directory found replaced", err)
			}
			for dir, id := range map[string]string{a: "device-a", filepath.Join(base, "moved", "6net"): "device-b"} {
				if node, err := (&state.Store{Dir: dir}).LoadNode(); err != nil || node.NodeID != id {
					t.Errorf("%s no longer holds %s: %v", dir, id, err)
				}
			}
		})
	}

	// The other way about: the directory that is held is the service's, and
	// its name is made to lead to another device's. The service is still
	// the held directory's, and is what a leave of it removes.
	t.Run("the service's own directory, renamed away", func(t *testing.T) {
		root, base := t.TempDir(), t.TempDir()
		a, b := filepath.Join(base, "a"), filepath.Join(base, "b")
		deviceIn(t, a, "https://control.example", "device-a")
		deviceIn(t, b, "https://control.example", "device-b")
		// The unit names the directory by a second name that goes on
		// leading to it.
		named := filepath.Join(base, "named")
		if err := os.Symlink(filepath.Join(base, "kept"), named); err != nil {
			t.Fatal(err)
		}
		unitFor(t, "linux", root, named)
		d := (Client{Dir: a}).Depart()
		defer d.Close()
		if err := os.Rename(a, filepath.Join(base, "kept")); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(b, a); err != nil {
			t.Fatal(err)
		}
		asked := &onDisk{Service: serviceOn(a).loaded(root), goos: "linux", root: root}
		if got, err := asked.supervises("linux", root); err != nil || got {
			t.Fatalf("by the name, which leads to the other device now: supervises = %t, %v", got, err)
		}
		asked.of(d)
		if uninstalled, err := Release(t.Context(), d, asked, nil); err != nil || !uninstalled || asked.uninstalled != 1 {
			t.Fatalf("Release = %t, %v, with %d uninstall(s)", uninstalled, err, asked.uninstalled)
		}
	})
}

// What Release reads of the identity is read from the directory that was
// opened, and a directory that could not be opened is refused as it was
// found, not as its name reads later.
func TestReleaseReadsTheDirectoryThatWasOpened(t *testing.T) {
	t.Run("an identity that cannot be withdrawn, put where a good one was", func(t *testing.T) {
		base := t.TempDir()
		good, bad := filepath.Join(base, "good"), filepath.Join(base, "bad")
		deviceIn(t, good, "https://control.example", "device-good")
		deviceIn(t, bad, "", "device-with-no-origin")
		d := (Client{Dir: good}).Depart()
		defer d.Close()
		if err := os.Rename(good, filepath.Join(base, "aside")); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(bad, good); err != nil {
			t.Fatal(err)
		}
		service := &askedService{installed: true, supervises: true}
		if uninstalled, err := Release(t.Context(), d, service, nil); err != nil || !uninstalled {
			t.Fatalf("Release = %t, %v: the device that was opened can be withdrawn", uninstalled, err)
		}
	})

	t.Run("a good identity put where one that cannot be withdrawn was", func(t *testing.T) {
		base := t.TempDir()
		good, bad := filepath.Join(base, "good"), filepath.Join(base, "bad")
		deviceIn(t, good, "https://control.example", "device-good")
		deviceIn(t, bad, "", "device-with-no-origin")
		d := (Client{Dir: bad}).Depart()
		defer d.Close()
		if err := os.Rename(bad, filepath.Join(base, "aside")); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(good, bad); err != nil {
			t.Fatal(err)
		}
		service := &askedService{installed: true, supervises: true}
		if uninstalled, err := Release(t.Context(), d, service, nil); err == nil || uninstalled || service.uninstalled != 0 {
			t.Fatalf("Release = %t, %v: the device that was opened cannot be withdrawn", uninstalled, err)
		}
	})

	t.Run("a directory that was not there, and is by the time the service is asked", func(t *testing.T) {
		base := t.TempDir()
		dir, other := filepath.Join(base, "absent"), filepath.Join(base, "other")
		deviceIn(t, other, "https://control.example", "device-other")
		d := (Client{Dir: dir}).Depart()
		defer d.Close()
		if held, absent := d.Directory(); held != nil || !absent {
			t.Fatalf("Directory = %v, %t for one that is not there", held, absent)
		}
		// With nothing there still, the service is asked, by the name.
		service := &askedService{installed: true}
		if uninstalled, err := Release(t.Context(), d, service, nil); err != nil || uninstalled {
			t.Fatalf("with nothing there: Release = %t, %v", uninstalled, err)
		}
		if err := os.Symlink(other, dir); err != nil {
			t.Fatal(err)
		}
		service = &askedService{installed: true, supervises: true}
		uninstalled, err := Release(t.Context(), d, service, nil)
		if err == nil || uninstalled || service.uninstalled != 0 || service.asked != 0 {
			t.Fatalf("Release = %t, %v, asked %d time(s), with %d uninstall(s)", uninstalled, err, service.asked, service.uninstalled)
		}
		for _, piece := range []string{dir, "was not there when this command began", "Nothing was withdrawn, and nothing was removed", "Run leave again"} {
			if !strings.Contains(err.Error(), piece) {
				t.Errorf("the refusal has no %q:\n%v", piece, err)
			}
		}
	})

	t.Run("a directory that could not be taken, and can be by then", func(t *testing.T) {
		base := t.TempDir()
		dir := filepath.Join(base, "state")
		deviceIn(t, dir, "https://control.example", "device")
		if err := os.Chmod(dir, 0o770); err != nil {
			t.Fatal(err)
		}
		d := (Client{Dir: dir}).Depart()
		defer d.Close()
		if held, absent := d.Directory(); held != nil || absent {
			t.Fatalf("Directory = %v, %t for one others may write in", held, absent)
		}
		if err := os.Chmod(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		service := &askedService{installed: true, supervises: true}
		uninstalled, err := Release(t.Context(), d, service, nil)
		if !errors.Is(err, state.ErrOpenDir) || uninstalled || service.asked != 0 || !strings.HasSuffix(err.Error(), ". Nothing was removed") {
			t.Fatalf("Release = %t, %v, asked %d time(s)", uninstalled, err, service.asked)
		}
	})
}

// askedService is a machine's service that answers as it is told, and
// counts what it is asked.
type askedService struct {
	installed, supervises bool
	asked, uninstalled    int
}

func (s *askedService) Installed() bool           { return s.installed }
func (s *askedService) Supervises() (bool, error) { s.asked++; return s.supervises, nil }
func (s *askedService) Uninstall(context.Context) error {
	s.uninstalled++
	s.installed = false
	return nil
}

// A leave whose directory was replaced while the control service was being
// asked has withdrawn the device and deleted nothing. With the service
// removed before that, what is said is all of it and none of it twice: the
// device is not said to be on 6net still, and nothing is said not to have
// been removed.
func TestALeaveThatWithdrewAndDeletedNothingIsSaidAsItStands(t *testing.T) {
	base := t.TempDir()
	dir, aside, other := filepath.Join(base, "state"), filepath.Join(base, "aside"), filepath.Join(base, "other")
	var swap func()
	control := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		swap()
		io.WriteString(w, `{"status":"revoked"}`)
	}))
	defer control.Close()
	deviceIn(t, dir, control.URL, "device-first")
	deviceIn(t, other, control.URL, "device-other")
	swap = func() {
		if err := os.Rename(dir, aside); err != nil {
			t.Error(err)
		}
		if err := os.Rename(other, dir); err != nil {
			t.Error(err)
		}
	}

	d := (Client{Dir: dir}).Depart()
	defer d.Close()
	err := d.Leave(t.Context())
	if !errors.Is(err, state.ErrReplaced) {
		t.Fatalf("Leave = %v", err)
	}
	// With no service removed, it says what it always has.
	for _, piece := range []string{"as the control service was being asked", "has been withdrawn from 6net", "nothing was removed on this machine", "Run leave again on the directory that holds the device"} {
		if !strings.Contains(err.Error(), piece) {
			t.Errorf("the error has no %q:\n%v", piece, err)
		}
	}

	said := Unfinished(err)
	if !errors.Is(said, state.ErrReplaced) {
		t.Errorf("what is said has lost why: %v", said)
	}
	for _, piece := range []string{dir, "was replaced by another directory while it was held, as the control service was being asked", "service had been stopped and removed by then", "has been withdrawn from 6net", "no service runs it", "Its key and its record are still on this machine", "Run leave again on the directory that holds them: that deletes them"} {
		if !strings.Contains(said.Error(), piece) {
			t.Errorf("what is said has no %q:\n%v", piece, said)
		}
	}
	for _, untrue := range []string{"still on 6net", "nothing was removed", "Nothing was removed", "it withdraws the machine", "6net install", "identity was kept"} {
		if strings.Contains(said.Error(), untrue) {
			t.Errorf("what is said has %q, which is not so:\n%v", untrue, said)
		}
	}
	// The directory that was held has everything still, and so has the one
	// put in its place.
	for at, id := range map[string]string{aside: "device-first", dir: "device-other"} {
		store := &state.Store{Dir: at}
		if node, err := store.LoadNode(); err != nil || node.NodeID != id || !store.HoldsMachine() {
			t.Errorf("%s no longer holds %s whole: %v", at, id, err)
		}
	}

	// Any other leave that fails after the service went is said as before.
	plain := Unfinished(errors.New("the control service did not confirm that this machine left the network. Nothing was removed from this machine. Check the connection and run leave again."))
	for _, piece := range []string{"it is still on 6net, with no service running it", "Run leave again to finish"} {
		if !strings.Contains(plain.Error(), piece) {
			t.Errorf("an ordinary unfinished leave has no %q:\n%v", piece, plain)
		}
	}
}

// The device a departure looked at is the one it withdraws, with node.json
// written over, again and again, while it leaves: whatever is sent is for
// the node that was there at the first look.
func TestADepartureWithdrawsTheNodeItLookedAtWhileTheFileIsWrittenOver(t *testing.T) {
	var mu sync.Mutex
	var sent []string
	control := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var payload map[string]string
		json.NewDecoder(r.Body).Decode(&payload)
		mu.Lock()
		sent = append(sent, payload["node_id"])
		mu.Unlock()
		io.WriteString(w, `{"status":"revoked"}`)
	}))
	defer control.Close()
	dir := filepath.Join(t.TempDir(), "state")
	deviceIn(t, dir, control.URL, "device-a")
	texts := map[string][]byte{}
	for _, id := range []string{"device-a", "device-b"} {
		text, err := json.Marshal(state.Node{Origin: control.URL, NodeID: id, NodeCredential: "secret-" + id})
		if err != nil {
			t.Fatal(err)
		}
		texts[id] = text
	}
	put := func(id string) {
		tmp := filepath.Join(filepath.Dir(dir), "flip")
		if os.WriteFile(tmp, texts[id], 0o600) == nil {
			os.Rename(tmp, filepath.Join(dir, "node.json"))
		}
	}

	stop, stopped := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(stopped)
		for i := 0; ; i++ {
			select {
			case <-stop:
				return
			default:
			}
			put([]string{"device-a", "device-b"}[i%2])
		}
	}()
	wrong, withdrew := 0, 0
	for i := 0; i < 400; i++ {
		d := (Client{Dir: dir}).Depart()
		looked := d.node
		d.Leave(t.Context())
		d.Close()
		mu.Lock()
		for _, id := range sent {
			withdrew++
			if id != looked {
				wrong++
			}
		}
		sent = nil
		mu.Unlock()
		// A leave that went through took the key directory with it.
		os.MkdirAll(filepath.Join(dir, state.TSNetDir), 0o700)
	}
	close(stop)
	<-stopped
	if wrong != 0 {
		t.Errorf("%d of %d withdrawals were sent for a node other than the one the leave looked at", wrong, withdrew)
	}
	t.Logf("%d of 400 leaves withdrew a device", withdrew)
}
