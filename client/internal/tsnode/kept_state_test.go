package tsnode

import (
	"bytes"
	"encoding/json"
	"errors"
	"maps"
	"net/netip"
	"os"
	"path/filepath"
	"testing"

	"tailscale.com/ipn"
)

// What an install keeps of the engine's state is the identity with the prefs of
// the start, and nothing else, so the start that follows finds nothing to write:
// it leaves the file as it is, and the engine comes up on it.
func TestAStartLeavesTheStateAnInstallKept(t *testing.T) {
	opts := Options{Dir: t.TempDir(), ControlURL: "http://127.0.0.1:1", Hostname: "device", Warnf: t.Errorf}
	prefs := ipn.NewPrefs()
	prefs.ControlURL, prefs.Hostname, prefs.RouteAll, prefs.ExitNodeIP = "https://another.example", "another", true, netip.MustParseAddr("100.64.0.9")
	was := anIdentity(t, "0a9f", prefs)
	identity := maps.Clone(was)
	was["_serve/0a9f"], was["profile-ffff"] = []byte("{}"), prefs.ToBytes()

	kept, err := KeptEngineState(asJSON(t, was), opts)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(opts.Dir, stateFile)
	if err := os.WriteFile(path, kept, 0o600); err != nil {
		t.Fatal(err)
	}
	got := readState(t, opts.Dir)
	if len(got) != len(identity) || !bytes.Equal(got[ipn.MachineKeyStateKey], was[ipn.MachineKeyStateKey]) {
		t.Errorf("kept %d names, want the identity's %d and the machine's key", len(got), len(identity))
	}
	before, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := readyEngineState(opts); err != nil {
		t.Fatal(err)
	}
	after, err := os.Stat(path)
	if err != nil || !os.SameFile(before, after) {
		t.Errorf("the start wrote the state file: %v", err)
	}
	if now, err := os.ReadFile(path); err != nil || !bytes.Equal(now, kept) {
		t.Errorf("the start changed the state file: %v", err)
	}
	lb := engineStartsOn(t, opts.Dir, "0a9f")
	lb.Shutdown()
}

// What holds no identity is an error for a node with no key to join with, and
// nothing to keep for one that has.
func TestAnInstallKeepsOnlyAStateWithAnIdentity(t *testing.T) {
	half := anIdentity(t, "0a9f", ipn.NewPrefs())
	delete(half, "profile-0a9f")
	for name, c := range map[string]struct {
		raw     []byte
		joining bool // with no identity there
		whole   bool // with a key to join with it is refused all the same
	}{
		"no file":          {joining: true},
		"an empty object":  {raw: []byte("{}"), joining: true},
		"not JSON":         {raw: []byte("{"), whole: true},
		"another shape":    {raw: []byte(`{"_machinekey": 7}`), whole: true},
		"half an identity": {raw: asJSON(t, half), whole: true},
		"too large":        {raw: bytes.Repeat([]byte(" "), maxEngineState+1), whole: true},
	} {
		if kept, err := KeptEngineState(c.raw, Options{}); !errors.Is(err, ErrEngineState) || kept != nil {
			t.Errorf("%s: with no key KeptEngineState = %d bytes, %v, want ErrEngineState", name, len(kept), err)
		}
		kept, err := KeptEngineState(c.raw, Options{AuthKey: "tskey"})
		if c.joining && (kept != nil || err != nil) || c.whole && !errors.Is(err, ErrEngineState) {
			t.Errorf("%s: with a key KeptEngineState = %d bytes, %v", name, len(kept), err)
		}
	}
	// A machine's key and no profile yet, as a daemon that was stopped while it
	// joined leaves it, is kept or is nothing, and is an identity to nobody.
	raw, err := KeptEngineState(asJSON(t, engineKeys{ipn.MachineKeyStateKey: half[ipn.MachineKeyStateKey]}), Options{AuthKey: "tskey"})
	if err != nil || raw != nil && !json.Valid(raw) {
		t.Errorf("a machine's key alone: %q, %v", raw, err)
	}
}
