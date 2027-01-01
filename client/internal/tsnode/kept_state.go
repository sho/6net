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
// (identityIn), with the prefs it starts with, so that the start finds nothing
// to write. raw is the file as it is, and nil for none.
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
