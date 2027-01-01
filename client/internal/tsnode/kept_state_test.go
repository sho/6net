package tsnode

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"maps"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"tailscale.com/ipn"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
	"tailscale.com/types/persist"
)

// What an install keeps of the engine's state is the identity with the prefs of
// the start, so what the start that follows does before the engine reads the file
// leaves it as it is, and the engine comes up on it.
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
	lb := backendOn(t, opts.Dir)
	if got, want := lb.NodeKey(), keysOf(t, was).PrivateNodeKey.Public(); string(lb.CurrentProfile().ID()) != "0a9f" || got != want {
		t.Errorf("the engine is on profile %q with the node's key %v, want 0a9f and %v", lb.CurrentProfile().ID(), got, want)
	}
	lb.Shutdown()
}

// keysOf is the key block of the current profile, as the engine reads it.
func keysOf(t *testing.T, s engineKeys) persist.Persist {
	t.Helper()
	var profile struct{ Config persist.Persist }
	if err := json.Unmarshal(s["profile-0a9f"], &profile); err != nil {
		t.Fatal(err)
	}
	return profile.Config
}

// keptOf is what an install keeps of was.
func keptOf(t *testing.T, was engineKeys, opts Options) (kept engineKeys) {
	t.Helper()
	raw, err := KeptEngineState(asJSON(t, was), opts)
	if err == nil {
		err = json.Unmarshal(raw, &kept)
	}
	if err != nil {
		t.Fatal(err)
	}
	return kept
}

// Nothing is kept for having been there: not a field this program does not know,
// and not a value of one it does, whether the file was as the start would have it
// or not.
func TestNoOtherFieldOfTheEnginesStateIsKept(t *testing.T) {
	opts := Options{ControlURL: "http://127.0.0.1:1", Hostname: "device"}
	prefs := ipn.NewPrefs()
	prefs.ControlURL = "https://another.example"
	another := anIdentity(t, "0a9f", prefs)
	already := keptOf(t, another, opts)
	for file, was := range map[string]engineKeys{"with other settings": another, "as the start has it": already} {
		if same, err := holdsPrefs(was["profile-0a9f"], interfacePrefs(opts)); err != nil || same != (file == "as the start has it") {
			t.Fatalf("%s: its settings are the start's: %v, %v", file, same, err)
		}
		want := keptOf(t, was, opts)
		in := func(s engineKeys, name ipn.StateKey, how func(map[string]any)) {
			var value map[string]any
			if err := json.Unmarshal(s[name], &value); err != nil {
				t.Fatal(err)
			}
			how(value)
			s[name] = asJSON(t, value)
		}
		for where, put := range map[string]func(engineKeys){
			"the key block": func(s engineKeys) { inBlock(t, s, "Planted", `"planted"`) },
			"the settings":  func(s engineKeys) { in(s, "profile-0a9f", func(v map[string]any) { v["Planted"] = "planted" }) },
			"the list": func(s engineKeys) {
				in(s, ipn.KnownProfilesStateKey, func(v map[string]any) { v["0a9f"].(map[string]any)["Planted"] = "planted" })
			},
			"the name in the list": func(s engineKeys) {
				in(s, ipn.KnownProfilesStateKey, func(v map[string]any) { v["0a9f"].(map[string]any)["Name"] = "planted" })
			},
			"the machine's key in capitals": func(s engineKeys) {
				s[ipn.MachineKeyStateKey] = []byte("privkey:" + strings.ToUpper(strings.TrimPrefix(string(s[ipn.MachineKeyStateKey]), "privkey:")))
			},
			"another name":    func(s engineKeys) { s["_planted"] = []byte("planted") },
			"another profile": func(s engineKeys) { s["profile-ffff"] = []byte(`{"Planted": 1}`) },
			// Each of these is well formed, and the engine's.
			"OldPrivateNodeKey":     func(s engineKeys) { inBlock(t, s, "OldPrivateNodeKey", string(asJSON(t, key.NewNode()))) },
			"NetworkLockKey":        func(s engineKeys) { inBlock(t, s, "NetworkLockKey", string(asJSON(t, key.NewNLPrivate()))) },
			"UserProfile":           func(s engineKeys) { inBlock(t, s, "UserProfile", `{"ID": 7, "LoginName": "planted"}`) },
			"NodeID":                func(s engineKeys) { inBlock(t, s, "NodeID", `"planted"`) },
			"DisallowedTKAStateIDs": func(s engineKeys) { inBlock(t, s, "DisallowedTKAStateIDs", `["1:2"]`) },
			"AttestationKey":        func(s engineKeys) { inBlock(t, s, "AttestationKey", `{"planted": 1}`) },
		} {
			planted := maps.Clone(was)
			put(planted)
			if got := keptOf(t, planted, opts); !maps.EqualFunc(got, want, bytes.Equal) {
				t.Errorf("%s, %s: kept\n%s\nwant\n%s", file, where, asJSON(t, got), asJSON(t, want))
			}
		}
	}
}

// The one key that is kept is the node's, and only where it is one.
func TestTheNodesKeyIsKeptWhereItIsOne(t *testing.T) {
	opts := Options{ControlURL: "http://127.0.0.1:1", Hostname: "device"}
	was := anIdentity(t, "0a9f", ipn.NewPrefs())
	kept := keptOf(t, was, opts)
	var profile struct{ Config map[string]json.RawMessage }
	if err := json.Unmarshal(kept["profile-0a9f"], &profile); err != nil || len(profile.Config) != 1 {
		t.Errorf("the key block is %s (%v), want the node's key alone", kept["profile-0a9f"], err)
	}
	if got, want := keysOf(t, kept).PrivateNodeKey, keysOf(t, was).PrivateNodeKey; !got.Equal(want) {
		t.Error("the node's key is another")
	}
	node := string(asJSON(t, key.NewNode()))
	for name, value := range map[string]string{
		"none":                   `""`,
		"a key of another kind":  string(asJSON(t, key.NewNLPrivate())),
		"too short":              node[:len(node)-3] + `"`,
		"too long":               node[:len(node)-1] + `00"`,
		"no hexadecimal":         node[:len(node)-3] + `zz"`,
		"the key of nothing":     `"privkey:` + strings.Repeat("0", 64) + `"`,
		"not in quotation marks": `7`,
	} {
		bad := maps.Clone(was)
		inBlock(t, bad, "PrivateNodeKey", value)
		if got, err := KeptEngineState(asJSON(t, bad), opts); !errors.Is(err, ErrEngineState) || got != nil || !strings.Contains(err.Error(), "node's") {
			t.Errorf("%s: %d bytes, %v, want ErrEngineState naming the node's key", name, len(got), err)
		}
	}
}

// A node comes back as itself on what is kept: the control server has the one
// node it had, by the same key, and its engine is told again who it is.
func TestANodeIsItselfOnWhatAnInstallKept(t *testing.T) {
	quietLibrary()
	control := &testcontrol.Server{DERPMap: multiOrgDERP(t), Logf: logger.Discard}
	control.HTTPTestServer = httptest.NewServer(control)
	t.Cleanup(control.HTTPTestServer.Close)
	was := t.TempDir()
	srv := &tsnet.Server{Dir: was, Hostname: "device", ControlURL: control.HTTPTestServer.URL, AuthKey: "test", Logf: logger.Discard, UserLogf: logger.Discard}
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	if _, err := srv.Up(ctx); err != nil {
		t.Fatal(err)
	}
	srv.Close()
	before := control.AllNodes()
	raw, err := os.ReadFile(filepath.Join(was, stateFile))
	if err != nil || len(before) != 1 {
		t.Fatalf("the control server has %d nodes (%v)", len(before), err)
	}

	opts := Options{Dir: t.TempDir(), ControlURL: control.HTTPTestServer.URL, Hostname: "device", Warnf: t.Errorf}
	kept, err := KeptEngineState(raw, opts)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(opts.Dir, stateFile), kept, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := readyEngineState(opts); err != nil {
		t.Fatal(err)
	}
	lb := backendOn(t, opts.Dir)
	if err := startBackend(lb, opts); err != nil {
		t.Fatal(err)
	}
	for lb.NetMap() == nil {
		select {
		case <-ctx.Done():
			t.Fatalf("no network map: the engine is %v", lb.State())
		case <-time.After(20 * time.Millisecond):
		}
	}
	after := control.AllNodes()
	if len(after) != 1 || after[0].Key != before[0].Key || after[0].StableID != before[0].StableID || lb.NodeKey() != before[0].Key {
		t.Errorf("the control server has %v, want the one node it had, %v", after, before)
	}
	if got := lb.Prefs().Persist().NodeID(); got != before[0].StableID {
		t.Errorf("the engine calls the node %q, want %q", got, before[0].StableID)
	}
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
		"too large":        {raw: append([]byte("{}"), bytes.Repeat([]byte(" "), maxEngineState)...), whole: true},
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

// Of the list of profiles an install keeps which one the engine is to start on. The
// rest of the entry is as the service user left it, and the engine writes its own.
func TestAnInstallKeepsNothingElseOfTheListOfProfiles(t *testing.T) {
	opts := Options{Dir: t.TempDir(), ControlURL: "http://127.0.0.1:1", Hostname: "device", Warnf: t.Errorf}
	was := anIdentity(t, "0a9f", interfacePrefs(opts))
	was[ipn.KnownProfilesStateKey] = []byte(`{"0a9f": {"ID": "0a9f", "Key": "profile-0a9f", "Name": "a\u001b[2J", "ControlURL": "https://another.example", "NetworkProfile": {"DomainName": "another"}, "another": "field"}}`)
	kept, err := KeptEngineState(asJSON(t, was), opts)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(opts.Dir, stateFile)
	if err := os.WriteFile(path, kept, 0o600); err != nil {
		t.Fatal(err)
	}
	var got map[string]ipn.LoginProfile
	list := readState(t, opts.Dir)[ipn.KnownProfilesStateKey]
	if err := json.Unmarshal(list, &got); err != nil {
		t.Fatal(err)
	}
	if want := (ipn.LoginProfile{ID: "0a9f", Key: "profile-0a9f"}); len(got) != 1 || !reflect.DeepEqual(got["0a9f"], want) || bytes.Contains(list, []byte("another")) {
		t.Errorf("kept %s", list)
	}
	if err := readyEngineState(opts); err != nil {
		t.Fatal(err)
	}
	if now, err := os.ReadFile(path); err != nil || !bytes.Equal(now, kept) {
		t.Errorf("the start changed the state file: %v", err)
	}
	lb := backendOn(t, opts.Dir)
	defer lb.Shutdown()
	if got, want := lb.NodeKey(), keysOf(t, was).PrivateNodeKey.Public(); string(lb.CurrentProfile().ID()) != "0a9f" || got != want {
		t.Errorf("the engine is on profile %q with the node's key %v, want 0a9f and %v", lb.CurrentProfile().ID(), got, want)
	}
}
