package enroll

import (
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

// unlookable is a state directory with no identity in it, where something
// cannot be looked at.
type unlookable struct{ has map[string]bool }

func (unlookable) LoadNode() (state.Node, error) { return state.Node{}, state.ErrNotEnrolled }
func (u unlookable) Has(name string) (bool, error) {
	if has, known := u.has[name]; known {
		return has, nil
	}
	return false, errors.New("permission denied")
}

// A directory with no identity has nothing to withdraw only when it is known
// to have no node key either. What cannot be looked at is not that: it is
// refused, and is not taken for an empty directory, whose leave would go on
// to delete whatever was there.
func TestWhatCannotBeInspectedIsNotNothingToWithdraw(t *testing.T) {
	for name, c := range map[string]struct {
		has  map[string]bool
		want string
	}{
		"nothing can be looked at":       {nil, "Couldn't inspect"},
		"the node key cannot be":         {map[string]bool{"node.json": false}, "Couldn't inspect"},
		"a node key and no identity":     {map[string]bool{"node.json": false, state.TSNetDir: true}, "saved connection details are missing"},
		"neither is there":               {map[string]bool{"node.json": false, state.TSNetDir: false}, ""},
		"an identity that cannot be and": {map[string]bool{state.TSNetDir: false}, "Couldn't inspect"},
	} {
		w, err := withdrawalOf(unlookable{c.has})
		switch {
		case c.want == "" && (err != nil || w != nil):
			t.Errorf("%s: withdrawalOf = %v, %v, want nothing to withdraw", name, w, err)
		case c.want != "" && (err == nil || !strings.Contains(err.Error(), c.want)):
			t.Errorf("%s: withdrawalOf = %v, want a refusal that says %q", name, err, c.want)
		}
	}
}

// holds is a state directory with a node in it.
type holds struct{ node state.Node }

func (h holds) LoadNode() (state.Node, error) { return h.node, nil }
func (holds) Has(string) (bool, error)        { return true, nil }

// A device that has had no configuration may hold no origin yet, which is nothing
// wrong with what is saved: the daemon is told one. An identity that names no node is
// incomplete, whatever else it has.
func TestWhereToLeaveIsToldWithTheFirstConfiguration(t *testing.T) {
	const incomplete = "saved connection details are incomplete. Nothing was removed."
	for name, c := range map[string]struct {
		node state.Node
		says string
	}{
		"no origin": {state.Node{NodeID: "device"}, "This machine has not been told yet where to leave. It is told with its first configuration. Nothing was removed. " +
			"Start the 6net service if it is not running, and run leave again in a minute. If it says this again, ask an admin to remove this machine in control."},
		"no node":    {state.Node{Origin: "https://control.example"}, incomplete},
		"neither":    {state.Node{}, incomplete},
		"no address": {state.Node{NodeID: "device", Origin: "control"}, "saved control address is invalid. Nothing was removed."},
	} {
		if w, err := withdrawalOf(holds{c.node}); w != nil || err == nil || !strings.Contains(err.Error(), c.says) {
			t.Errorf("%s: withdrawalOf = %v, %v, want a refusal that says %q", name, w, err, c.says)
		}
	}
	if w, err := withdrawalOf(holds{state.Node{NodeID: "device", Origin: "https://control.example"}}); err != nil || w == nil {
		t.Errorf("both: withdrawalOf = %v, %v", w, err)
	}
}

// The node a caller checks is the node that is withdrawn: one reading of
// node.json serves both, and a refusal sends nothing.
func TestTheNodeThatIsCheckedIsTheNodeThatIsWithdrawn(t *testing.T) {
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
	withdrawn := func() []string {
		mu.Lock()
		defer mu.Unlock()
		was := sent
		sent = nil
		return was
	}

	dir := filepath.Join(t.TempDir(), "state")
	store := &state.Store{Dir: dir}
	node := func(id string) state.Node {
		return state.Node{NodeID: id, NodeCredential: "secret-" + id, Origin: control.URL}
	}
	if err := store.SaveNode(node("device-a")); err != nil {
		t.Fatal(err)
	}

	t.Run("the check is asked about the node that is read, and that one is sent", func(t *testing.T) {
		var asked []string
		err := RevokeChecked(t.Context(), store, func(id string) error { asked = append(asked, id); return nil })
		if got := withdrawn(); err != nil || len(asked) != 1 || asked[0] != "device-a" || len(got) != 1 || got[0] != "device-a" {
			t.Fatalf("RevokeChecked = %v, asked about %q, sent %q", err, asked, got)
		}
	})

	t.Run("a node the check refuses is not withdrawn", func(t *testing.T) {
		refused := errors.New("not the node that was agreed to")
		err := RevokeChecked(t.Context(), store, func(string) error { return refused })
		if got := withdrawn(); !errors.Is(err, refused) || len(got) != 0 {
			t.Fatalf("RevokeChecked = %v, and %q was sent", err, got)
		}
	})

	t.Run("with nothing to check, whichever node is there goes", func(t *testing.T) {
		if err := RevokeNode(t.Context(), store); err != nil {
			t.Fatal(err)
		}
		if got := withdrawn(); len(got) != 1 || got[0] != "device-a" {
			t.Fatalf("sent %q", got)
		}
	})

	// The identity file written over, again and again, by something else,
	// while withdrawals that agree only to the first device are made: none
	// is ever sent for the other.
	t.Run("node.json written over between the two", func(t *testing.T) {
		other, err := json.Marshal(node("device-b"))
		if err != nil {
			t.Fatal(err)
		}
		first, err := json.Marshal(node("device-a"))
		if err != nil {
			t.Fatal(err)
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
				text := first
				if i%2 == 1 {
					text = other
				}
				tmp := filepath.Join(dir, ".flip")
				if os.WriteFile(tmp, text, 0o600) == nil {
					os.Rename(tmp, filepath.Join(dir, "node.json"))
				}
			}
		}()
		onlyFirst := func(id string) error {
			if id != "device-a" {
				return errors.New("another device")
			}
			return nil
		}
		for i := 0; i < 400; i++ {
			RevokeChecked(t.Context(), store, onlyFirst)
		}
		close(stop)
		<-stopped
		got := withdrawn()
		for _, id := range got {
			if id != "device-a" {
				t.Fatalf("a withdrawal was sent for %q, which the check never agreed to (%d sent)", id, len(got))
			}
		}
		if len(got) == 0 || len(got) == 400 {
			t.Logf("%d of 400 withdrawals were sent: the file was not seen in both states", len(got))
		}
	})
}
