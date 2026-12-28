package sixnet

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

// Leave locks the state directory itself and reaches its files by the
// directory's name. A name that comes to lead to another directory, with
// another device in it, is not followed there: that device is not withdrawn
// and its key is not deleted, and the one that is held keeps its key too.
func TestLeaveDoesNothingToADirectoryPutInPlaceOfTheOneItHolds(t *testing.T) {
	type machine struct {
		base, held, other, aside string
		asked                    []string
	}
	// Two directories, each with a device of its own, and a control service
	// that says which device it was asked to withdraw.
	setup := func(t *testing.T, during func(m *machine)) (*machine, Client) {
		t.Helper()
		m := &machine{base: t.TempDir()}
		m.held, m.other, m.aside = filepath.Join(m.base, "state"), filepath.Join(m.base, "other"), filepath.Join(m.base, "aside")
		s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			body := make([]byte, 512)
			n, _ := r.Body.Read(body)
			for _, id := range []string{"device-held", "device-other"} {
				if strings.Contains(string(body[:n]), id) {
					m.asked = append(m.asked, id)
				}
			}
			if during != nil {
				during(m)
			}
			w.Write([]byte(`{"status":"revoked"}`))
		}))
		t.Cleanup(s.Close)
		for dir, id := range map[string]string{m.held: "device-held", m.other: "device-other"} {
			store := &state.Store{Dir: dir}
			if err := os.Mkdir(dir, 0o700); err != nil {
				t.Fatal(err)
			}
			if err := store.SaveNode(state.Node{Origin: s.URL, NodeID: id, NodeCredential: "secret-" + id, HeadURL: "https://head.example"}); err != nil {
				t.Fatal(err)
			}
			if err := os.Mkdir(filepath.Join(dir, state.TSNetDir), 0o700); err != nil {
				t.Fatal(err)
			}
		}
		return m, Client{Dir: m.held}
	}
	// swap puts the other directory where the held one is named.
	swap := func(t *testing.T, m *machine) {
		t.Helper()
		if err := os.Rename(m.held, m.aside); err != nil {
			t.Error(err)
		}
		if err := os.Rename(m.other, m.held); err != nil {
			t.Error(err)
		}
	}
	holds := func(t *testing.T, dir, id string) {
		t.Helper()
		store := &state.Store{Dir: dir}
		node, err := store.LoadNode()
		if err != nil || node.NodeID != id || node.NodeCredential != "secret-"+id || !store.HoldsMachine() {
			t.Errorf("%s no longer holds %s whole: %+v, %v", dir, id, node, err)
		}
	}

	t.Run("replaced before the device is withdrawn", func(t *testing.T) {
		m, c := setup(t, nil)
		c.taken = func() { swap(t, m) }
		err := c.Leave(t.Context())
		if !errors.Is(err, state.ErrReplaced) || !strings.Contains(err.Error(), m.held) || !strings.Contains(err.Error(), "Nothing was withdrawn, and nothing was removed") {
			t.Fatalf("Leave = %v", err)
		}
		if len(m.asked) != 0 {
			t.Errorf("the control service was asked to withdraw %v", m.asked)
		}
		holds(t, m.held, "device-other")
		holds(t, m.aside, "device-held")
	})

	t.Run("replaced while the control service is asked", func(t *testing.T) {
		m, c := setup(t, func(m *machine) { swap(t, m) })
		err := c.Leave(t.Context())
		if !errors.Is(err, state.ErrReplaced) || !strings.Contains(err.Error(), m.held) {
			t.Fatalf("Leave = %v", err)
		}
		for _, piece := range []string{"has been withdrawn from 6net", "nothing was removed on this machine", "Run leave again on the directory that holds the device"} {
			if !strings.Contains(err.Error(), piece) {
				t.Errorf("the error has no %q:\n%v", piece, err)
			}
		}
		if len(m.asked) != 1 || m.asked[0] != "device-held" {
			t.Errorf("the control service was asked to withdraw %v, want the held device once", m.asked)
		}
		holds(t, m.held, "device-other")
		holds(t, m.aside, "device-held")
	})

	t.Run("a link put in its place", func(t *testing.T) {
		m, c := setup(t, nil)
		c.taken = func() {
			if err := os.Rename(m.held, m.aside); err != nil {
				t.Error(err)
			}
			if err := os.Symlink(m.other, m.held); err != nil {
				t.Error(err)
			}
		}
		if err := c.Leave(t.Context()); !errors.Is(err, state.ErrReplaced) || len(m.asked) != 0 {
			t.Fatalf("Leave = %v, asked %v", err, m.asked)
		}
		holds(t, m.other, "device-other")
		holds(t, m.aside, "device-held")
	})

	t.Run("a staged first join is not discarded from another directory", func(t *testing.T) {
		m, c := setup(t, nil)
		// What is held is a first join that was staged and never exchanged.
		if err := os.RemoveAll(m.held); err != nil {
			t.Fatal(err)
		}
		if err := os.Mkdir(m.held, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := (&state.Store{Dir: m.held}).SaveEnrollment(state.Enrollment{PreauthKey: "staged", ExpiresAt: "2000-01-01T00:00:00Z"}); err != nil {
			t.Fatal(err)
		}
		c.taken = func() { swap(t, m) }
		err := c.Leave(t.Context())
		if !errors.Is(err, state.ErrReplaced) || !strings.HasSuffix(err.Error(), ". Nothing was removed") || len(m.asked) != 0 {
			t.Fatalf("Leave = %v, asked %v", err, m.asked)
		}
		holds(t, m.held, "device-other")
		if _, err := (&state.Store{Dir: m.aside}).LoadEnrollment(); err != nil {
			t.Errorf("the staged enrolment that was held is gone: %v", err)
		}
	})

	t.Run("and one that stays where it is leaves as ever", func(t *testing.T) {
		m, c := setup(t, nil)
		called := 0
		c.taken = func() { called++ }
		if err := c.Leave(t.Context()); err != nil || called != 1 {
			t.Fatalf("Leave = %v, told %d times", err, called)
		}
		if (&state.Store{Dir: m.held}).HoldsMachine() || len(m.asked) != 1 || m.asked[0] != "device-held" {
			t.Errorf("the held device was not withdrawn and forgotten: asked %v", m.asked)
		}
		holds(t, m.other, "device-other")
	})
}
