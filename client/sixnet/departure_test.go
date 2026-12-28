package sixnet

import (
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

// A departure holds the directory from its first look. What happens to the
// directory's name, or to the identity in it, between that look and the
// leave is found before anything is sent or removed.
func TestADepartureLeavesOnlyWhatItFirstLookedAt(t *testing.T) {
	type machine struct {
		origin            string
		dir, other, aside string
		asked             []string
	}
	setup := func(t *testing.T) *machine {
		t.Helper()
		m := &machine{}
		s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			body, _ := io.ReadAll(r.Body)
			for _, id := range []string{"device-first", "device-other"} {
				if strings.Contains(string(body), id) {
					m.asked = append(m.asked, id)
				}
			}
			w.Write([]byte(`{"status":"revoked"}`))
		}))
		t.Cleanup(s.Close)
		base := t.TempDir()
		m.origin, m.dir, m.other, m.aside = s.URL, filepath.Join(base, "state"), filepath.Join(base, "other"), filepath.Join(base, "aside")
		return m
	}
	device := func(t *testing.T, m *machine, dir, id string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Join(dir, state.TSNetDir), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := (&state.Store{Dir: dir}).SaveNode(state.Node{Origin: m.origin, NodeID: id, NodeCredential: "secret-" + id}); err != nil {
			t.Fatal(err)
		}
	}
	holds := func(t *testing.T, dir, id string) {
		t.Helper()
		store := &state.Store{Dir: dir}
		if node, err := store.LoadNode(); err != nil || node.NodeID != id || !store.HoldsMachine() {
			t.Errorf("%s no longer holds %s whole: %+v, %v", dir, id, node, err)
		}
	}
	untouched := func(t *testing.T, m *machine, err error, says ...string) {
		t.Helper()
		if err == nil {
			t.Fatal("Leave = nil")
		}
		for _, piece := range append(says, "Nothing was withdrawn, and nothing was removed") {
			if !strings.Contains(err.Error(), piece) {
				t.Errorf("the error has no %q:\n%v", piece, err)
			}
		}
		if len(m.asked) != 0 {
			t.Errorf("the control service was asked to withdraw %v", m.asked)
		}
	}

	t.Run("the directory renamed away and another put there, before the leave", func(t *testing.T) {
		m := setup(t)
		device(t, m, m.dir, "device-first")
		device(t, m, m.other, "device-other")
		d := Client{Dir: m.dir}.Depart()
		defer d.Close()
		if err := os.Rename(m.dir, m.aside); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(m.other, m.dir); err != nil {
			t.Fatal(err)
		}
		// What a command reads before the leave is still the first one.
		if node, err := d.Store().LoadNode(); err != nil || node.NodeID != "device-first" {
			t.Fatalf("the departure's store reads %+v, %v", node, err)
		}
		err := d.Leave(t.Context())
		if !errors.Is(err, state.ErrReplaced) {
			t.Fatalf("Leave = %v", err)
		}
		untouched(t, m, err, m.dir)
		holds(t, m.dir, "device-other")
		holds(t, m.aside, "device-first")
	})

	t.Run("another device written into the directory", func(t *testing.T) {
		m := setup(t)
		device(t, m, m.dir, "device-first")
		d := Client{Dir: m.dir}.Depart()
		defer d.Close()
		device(t, m, m.dir, "device-other")
		untouched(t, m, d.Leave(t.Context()), "is not the one that was there when this command began", "it was device-first, and is now device-other", "Run leave again")
		holds(t, m.dir, "device-other")
	})

	t.Run("a device where there was none at the first look", func(t *testing.T) {
		m := setup(t)
		if err := os.Mkdir(m.dir, 0o700); err != nil {
			t.Fatal(err)
		}
		d := Client{Dir: m.dir}.Depart()
		defer d.Close()
		device(t, m, m.dir, "device-other")
		untouched(t, m, d.Leave(t.Context()), "it was none that could be read, and is now device-other")
		holds(t, m.dir, "device-other")
	})

	t.Run("a directory that was not there at the first look", func(t *testing.T) {
		m := setup(t)
		d := Client{Dir: m.dir}.Depart()
		defer d.Close()
		device(t, m, m.dir, "device-other")
		untouched(t, m, d.Leave(t.Context()), "was not there when this command began, and is there now", "Run leave again")
		holds(t, m.dir, "device-other")
	})

	t.Run("a directory something else has", func(t *testing.T) {
		m := setup(t)
		device(t, m, m.dir, "device-first")
		d := Client{Dir: m.dir}.Depart()
		defer d.Close()
		if err := state.Exclusive(m.dir, func(*state.Store) error {
			if err := d.Leave(t.Context()); !errors.Is(err, state.ErrBusy) {
				t.Errorf("Leave of a directory a daemon holds = %v", err)
			}
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		if len(m.asked) != 0 {
			t.Errorf("the control service was asked to withdraw %v", m.asked)
		}
		holds(t, m.dir, "device-first")
	})

	t.Run("and one nothing happened to is left, and let go", func(t *testing.T) {
		m := setup(t)
		device(t, m, m.dir, "device-first")
		d := Client{Dir: m.dir}.Depart()
		if err := d.Leave(t.Context()); err != nil {
			t.Fatalf("Leave = %v", err)
		}
		if len(m.asked) != 1 || m.asked[0] != "device-first" || (&state.Store{Dir: m.dir}).HoldsMachine() {
			t.Errorf("asked %v, and the directory still holds a machine: %t", m.asked, (&state.Store{Dir: m.dir}).HoldsMachine())
		}
		if err := state.Exclusive(m.dir, func(*state.Store) error { return nil }); !errors.Is(err, state.ErrBusy) {
			t.Errorf("the directory is not held until the departure is closed: %v", err)
		}
		if err := d.Close(); err != nil {
			t.Fatal(err)
		}
		if err := state.Exclusive(m.dir, func(*state.Store) error { return nil }); err != nil {
			t.Errorf("the directory was not let go: %v", err)
		}
	})
}
