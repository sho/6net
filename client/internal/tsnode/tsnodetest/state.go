package tsnodetest

import (
	"encoding/json"
	"testing"

	"tailscale.com/ipn"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
	"tailscale.com/types/persist"
)

const profile = "profile-ab12"

// EngineState is the engine's state file for a node that has joined in userspace
// mode, on another control server and by another name than any test gives one: the
// machine's key, a profile with the node's, and what is served.
func EngineState(t *testing.T) []byte {
	t.Helper()
	machine, err := key.NewMachine().MarshalText()
	if err != nil {
		t.Fatal(err)
	}
	prefs := ipn.NewPrefs()
	prefs.ControlURL, prefs.Hostname = "https://elsewhere.example", "another"
	prefs.Persist = &persist.Persist{PrivateNodeKey: key.NewNode(), NodeID: "n1", UserProfile: tailcfg.UserProfile{LoginName: "node@example"}}
	profiles, err := json.Marshal(map[string]ipn.LoginProfile{"ab12": {ID: "ab12", Key: profile, Name: "node@example", NodeID: "n1", ControlURL: prefs.ControlURL, UserProfile: prefs.Persist.UserProfile}})
	if err != nil {
		t.Fatal(err)
	}
	raw, err := json.Marshal(map[ipn.StateKey][]byte{
		ipn.MachineKeyStateKey:     machine,
		ipn.CurrentProfileStateKey: []byte(profile),
		ipn.KnownProfilesStateKey:  profiles,
		profile:                    prefs.ToBytes(),
		"_serve/old":               []byte("{}"),
	})
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

// EngineStart is what the engine starts with on a state file.
type EngineStart struct {
	// MachineKey is the machine's key, and NodeKey the node's, each as text.
	MachineKey, NodeKey  string
	ControlURL, Hostname string
	Running              bool
}

// ReadEngineState reads raw, a state file with EngineState's profile in it.
func ReadEngineState(t *testing.T, raw []byte) EngineStart {
	t.Helper()
	var held map[ipn.StateKey][]byte
	if err := json.Unmarshal(raw, &held); err != nil {
		t.Fatal(err)
	}
	prefs := ipn.NewPrefs()
	if err := ipn.PrefsFromBytes(held[profile], prefs); err != nil {
		t.Fatal(err)
	}
	if prefs.Persist == nil {
		t.Fatal("the state file has no key of a node's")
	}
	node, err := prefs.Persist.PrivateNodeKey.MarshalText()
	if err != nil {
		t.Fatal(err)
	}
	return EngineStart{
		MachineKey: string(held[ipn.MachineKeyStateKey]), NodeKey: string(node),
		ControlURL: prefs.ControlURL, Hostname: prefs.Hostname, Running: prefs.WantRunning,
	}
}
