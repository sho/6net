package tsnode

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"tailscale.com/ipn"
	"tailscale.com/types/key"
)

// EngineStateFile is the engine's state file, in its directory.
const EngineStateFile = stateFile

// MaxEngineState is the most of an engine's state file that is read.
const MaxEngineState = maxEngineState

// keptKeys is what is kept of a node's key block (persist.Persist): the key the
// node is known by, which a node has one of.
//
// The engine fills in the rest again, and none of it is kept:
//
//   - OldPrivateNodeKey is the key before this one, for signing one with the
//     other where nodes are signed.
//   - NetworkLockKey is what this node would sign with there. The engine makes
//     one as it logs in where it has none.
//   - DisallowedTKAStateIDs are the signing authorities this node was told to
//     pass over.
//   - UserProfile and NodeID are what the control server calls the node and whose
//     it is. It says so again as the node logs in.
//   - AttestationKey is a key in this machine's hardware, which an engine has only
//     where it was built and told to. This one is not, and would take one out.
type keptKeys struct {
	PrivateNodeKey key.NodePrivate
}

// KeptEngineState is the state file for a node that has run in userspace mode
// and is to start in interface mode with opts: what such a start keeps of raw
// (identityIn), with the prefs it starts with, so that the start has nothing to
// change in it before the engine reads it. The engine then writes the file in its
// own form. raw is the file as it is, and nil for none.
//
// Everything in it is made here, whatever raw looks like: the machine's key and the
// node's (keptKeys) are read and written again, the profile keeps its ID, and its
// entry in the list has nothing else. No other field or value of raw is in it.
//
// Nothing is read or written here. What raw holds that is no identity the engine
// could have written is an ErrEngineState, and where there is none yet, and opts
// has a key to join with, the answer is nil.
func KeptEngineState(raw []byte, opts Options) ([]byte, error) {
	refused := func(err error) error { return fmt.Errorf("tsnode: %w: %w", ErrEngineState, err) }
	var held map[ipn.StateKey][]byte
	if len(raw) > maxEngineState {
		return nil, refused(fmt.Errorf("it is larger than %d bytes, and the engine writes none that is", maxEngineState))
	}
	if len(raw) > 0 {
		if err := json.Unmarshal(raw, &held); err != nil {
			return nil, refused(errors.New("it is not in the form the engine writes"))
		}
	}
	prefs := interfacePrefs(opts)
	identity, err := identityIn(held, opts.AuthKey == "", prefs)
	if err != nil {
		return nil, refused(err)
	}
	if len(identity) == 0 {
		return nil, nil
	}
	if identity, err = anew(identity, prefs); err != nil {
		return nil, refused(err)
	}
	return json.MarshalIndent(identity, "", "  ")
}

// anew is identity, which identityIn has answered with, with each value made from
// what is kept of it.
func anew(identity map[ipn.StateKey][]byte, prefs *ipn.Prefs) (map[ipn.StateKey][]byte, error) {
	made := map[ipn.StateKey][]byte{}
	var machine key.MachinePrivate
	err := machine.UnmarshalText(identity[ipn.MachineKeyStateKey])
	if err != nil {
		return nil, err
	}
	if made[ipn.MachineKeyStateKey], err = machine.MarshalText(); err != nil {
		return nil, err
	}
	current := string(identity[ipn.CurrentProfileStateKey])
	if current == "" {
		return made, nil
	}
	made[ipn.CurrentProfileStateKey] = []byte(current)
	id := ipn.ProfileID(strings.TrimPrefix(current, profilePrefix))
	if made[ipn.KnownProfilesStateKey], err = json.Marshal(map[ipn.ProfileID]*ipn.LoginProfile{id: {ID: id, Key: ipn.StateKey(current)}}); err != nil {
		return nil, err
	}
	var profile struct{ Config keptKeys }
	if err := json.Unmarshal(identity[ipn.StateKey(current)], &profile); err != nil {
		return nil, err
	}
	keys, err := json.Marshal(profile.Config)
	if err != nil {
		return nil, err
	}
	made[ipn.StateKey(current)], err = profileOf(prefs, keys)
	return made, err
}
