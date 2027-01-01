package tsnode

import (
	"encoding/json"
	"errors"
	"fmt"

	"tailscale.com/ipn"
)

// EngineStateFile is the engine's state file, in its directory.
const EngineStateFile = stateFile

// MaxEngineState is the most of an engine's state file that is read.
const MaxEngineState = maxEngineState

// KeptEngineState is the state file for a node that has run in userspace mode
// and is to start in interface mode with opts: what such a start keeps of raw
// (identityIn), with the prefs it starts with, so that the start has nothing to
// change in it before the engine reads it. The engine then writes the file in its
// own form. raw is the file as it is, and nil for none.
//
// Unlike what an install keeps of node.json, this is not held to the fields this
// program knows: the node's key block is kept with all that is in it, and a file
// that is already as such a start would have it is passed on with all that is in
// its entries.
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
	identity, err := identityIn(held, opts.AuthKey == "", interfacePrefs(opts))
	if err != nil {
		return nil, refused(err)
	}
	if len(identity) == 0 {
		return nil, nil
	}
	return json.MarshalIndent(identity, "", "  ")
}
