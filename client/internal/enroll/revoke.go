package enroll

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/sho/6net/client/internal/origin"
	"github.com/sho/6net/client/internal/state"
)

// withdrawal is what RevokeNode sends, where to, and the node it is for.
type withdrawal struct {
	base    string
	payload []byte
	nodeID  string
}

// identity is what a withdrawal is worked out from: the node a state
// directory holds, and whether it holds anything by a name. A state.Store is
// one.
type identity interface {
	LoadNode() (state.Node, error)
	Has(name string) (bool, error)
}

// withdrawalOf works out, from the state directory alone, what RevokeNode
// would send. Nil and no error is a directory with no identity in it, which
// has nothing to withdraw. An error is an identity that cannot be withdrawn
// as it stands: one that cannot be read, has no node or no control origin in
// it, or names an origin that is no address. Nothing is sent and nothing is
// changed.
func withdrawalOf(store identity) (*withdrawal, error) {
	node, err := store.LoadNode()
	if state.IsNotEnrolled(err) {
		for _, name := range []string{"node.json", state.TSNetDir} {
			// Asked of the store, which for a leave is the directory that
			// was opened and not whatever its name leads to by now.
			// What cannot be looked at is not known to be absent: it is
			// asked first, and is never taken for nothing there.
			has, statErr := store.Has(name)
			if statErr != nil {
				return nil, errors.New("Couldn't inspect this machine's saved connection details. Nothing was removed. Check file permissions and run leave again.")
			}
			if has {
				return nil, errors.New("This machine's saved connection details are missing. Nothing was removed. Restore its original connection details, then run leave again. If they cannot be restored, ask an admin to remove this machine in control.")
			}
		}
		return nil, nil
	}
	if err != nil {
		return nil, errors.New("Couldn't read this machine's saved connection details. Nothing was removed. Check file permissions and run leave again.")
	}
	if node.NodeID == "" {
		return nil, errors.New("This machine's saved connection details are incomplete. Nothing was removed. Restore its original connection details, then run leave again. If they cannot be restored, ask an admin to remove this machine in control.")
	}
	if node.Origin == "" {
		// The daemon takes one from its first configuration (state.Store.RecordOrigin).
		return nil, errors.New("This machine has not been told yet where to leave. It is told with its first configuration. Nothing was removed. Start the 6net service if it is not running, and run leave again in a minute. If it says this again, ask an admin to remove this machine in control.")
	}
	base, err := origin.Normalize(node.Origin)
	if err != nil {
		return nil, errors.New("This machine's saved control address is invalid. Nothing was removed. Restore its original connection details, then run leave again.")
	}
	payload, err := json.Marshal(map[string]string{"node_id": node.NodeID, "credential": node.NodeCredential})
	if err != nil {
		return nil, errors.New("Couldn't prepare this machine to leave the network. Nothing was removed. Check its saved connection details and run leave again.")
	}
	return &withdrawal{base: base, payload: payload, nodeID: node.NodeID}, nil
}

// Withdrawable is the error RevokeNode would refuse this state directory
// with before it sent anything, found without sending anything. A command
// that undoes something else before it withdraws the device asks first:
// found afterwards, running the command again would not get past it.
func Withdrawable(store *state.Store) error {
	_, err := withdrawalOf(store)
	return err
}

// RevokeNode confirms withdrawal at the origin that issued this identity.
// It never changes local state and never follows a redirect with the credential.
func RevokeNode(ctx context.Context, store *state.Store) error {
	return RevokeChecked(ctx, store, nil)
}

// RevokeChecked is RevokeNode for a caller that has looked at the identity
// before, and means that one: a person was asked about it, or a service was
// stopped for it. The identity is read once here, and checked is asked about
// the node that was read, which is the node the withdrawal is then sent for.
// Its error ends the withdrawal with nothing sent. So the node that is
// checked and the node that is withdrawn are one reading of node.json, and a
// file written between two readings cannot make them differ. A nil checked
// agrees to any node.
func RevokeChecked(ctx context.Context, store *state.Store, checked func(nodeID string) error) error {
	w, err := withdrawalOf(store)
	if err != nil || w == nil {
		return err
	}
	if checked != nil {
		if err := checked(w.nodeID); err != nil {
			return err
		}
	}
	base, payload := w.base, w.payload
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, base+"/overlay/self/revoke", bytes.NewReader(payload))
	if err != nil {
		return errors.New("Couldn't prepare this machine to leave the network. Nothing was removed. Check its saved connection details and run leave again.")
	}
	request.Header.Set("Content-Type", "application/json")
	client := &http.Client{Timeout: 5 * time.Second, CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}
	response, err := client.Do(request)
	if err != nil {
		return errors.New("Couldn't confirm with the control service that this machine left the network. Nothing was removed from this machine. Check the connection and run leave again.")
	}
	defer response.Body.Close()
	// Withdrawals are counted by the address they come from, and a 429 is that
	// count. Two services send one, and what is said has to be so for both.
	// The accounts service counts every request, so a machine with a good
	// credential is refused when others at its address have been asking. The
	// control plane counts only requests whose credential failed, so there it
	// is this machine's credential, or somebody else's, that has been failing.
	// Either way the connection is fine: checking it would help nobody.
	if response.StatusCode == http.StatusTooManyRequests {
		return errors.New("Requests to leave from this network address are being refused for now, and this one was not taken. Nothing was removed from this machine. Run leave again in " + waitFor(response.Header.Get("Retry-After")) + ". If it is refused again after that, this machine's credential may no longer be accepted: ask an admin to remove this machine in control.")
	}
	if response.StatusCode != http.StatusOK {
		return errors.New("the control service did not confirm that this machine left the network. Nothing was removed from this machine. Check the connection and run leave again.")
	}
	var answer struct {
		Status string `json:"status"`
	}
	raw, err := io.ReadAll(io.LimitReader(response.Body, 4097))
	if err != nil || len(raw) > 4096 || json.Unmarshal(raw, &answer) != nil || answer.Status != "revoked" {
		return errors.New("the control service did not confirm that this machine left the network. Nothing was removed from this machine. Check the connection and run leave again.")
	}
	return nil
}

// waitFor is how long a refusal said to wait, in words: a minute, unless it
// named a longer time in whole seconds, and never more than an hour, which is
// longer than any count of withdrawals is kept.
func waitFor(retryAfter string) string {
	seconds, err := strconv.Atoi(strings.TrimSpace(retryAfter))
	if err != nil || seconds <= 60 {
		return "a minute"
	}
	minutes := (min(seconds, 3600) + 59) / 60
	return strconv.Itoa(minutes) + " minutes"
}
