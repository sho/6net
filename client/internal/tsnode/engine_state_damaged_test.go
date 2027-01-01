package tsnode

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"tailscale.com/ipn"
	"tailscale.com/ipn/store"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
	"tailscale.com/types/persist"
)

// What a link leads to is not the engine's directory: it is not emptied, and a
// node is not started there.
func TestAnInterfaceStartRefusesALinkInPlaceOfTheEnginesDirectory(t *testing.T) {
	for _, rejoin := range []bool{true, false} {
		target := t.TempDir()
		writeState(t, target, anIdentity(t, "0a9f", ipn.NewPrefs()))
		if err := os.WriteFile(filepath.Join(target, "theirs"), []byte("theirs"), 0o600); err != nil {
			t.Fatal(err)
		}
		before := everything(t, target)
		dir := filepath.Join(t.TempDir(), "tailscale")
		if err := os.Symlink(target, dir); err != nil {
			t.Fatal(err)
		}
		for _, named := range []string{dir, dir + "/"} {
			err := identityOnly(named, rejoin, ipn.NewPrefs(), t.Errorf)
			if !errors.Is(err, ErrEngineState) || !strings.Contains(err.Error(), "is a link") || !strings.Contains(err.Error(), "Nothing was changed") {
				t.Errorf("%s, rejoin %t: %v, want ErrEngineState saying it is a link", named, rejoin, err)
			}
		}
		if got := everything(t, target); !reflect.DeepEqual(got, before) {
			t.Errorf("rejoin %t: what the link leads to holds %q now", rejoin, got)
		}
	}
}

// inBlock sets a field of the current profile's key block.
func inBlock(t *testing.T, s engineKeys, field, value string) {
	t.Helper()
	var prefs, block map[string]json.RawMessage
	if err := errors.Join(json.Unmarshal(s["profile-0a9f"], &prefs), json.Unmarshal(prefs["Config"], &block)); err != nil {
		t.Fatal(err)
	}
	block[field] = json.RawMessage(value)
	prefs["Config"] = asJSON(t, block)
	s["profile-0a9f"] = asJSON(t, prefs)
}

// What the engine does not start on is refused before it is asked to, and for
// good: its own error would be taken for one that may pass.
func TestAnInterfaceStartRefusesKeysTheEngineCannotRead(t *testing.T) {
	zero, err := key.MachinePrivate{}.MarshalText()
	if err != nil {
		t.Fatal(err)
	}
	for name, tc := range map[string]struct {
		change func(s engineKeys)
		says   string
	}{
		"no machine key":        {func(s engineKeys) { delete(s, ipn.MachineKeyStateKey) }, "no machine's key"},
		"an empty machine key":  {func(s engineKeys) { s[ipn.MachineKeyStateKey] = []byte{} }, "the machine's key in it"},
		"a zero machine key":    {func(s engineKeys) { s[ipn.MachineKeyStateKey] = zero }, "the machine's key in it"},
		"not a machine key":     {func(s engineKeys) { s[ipn.MachineKeyStateKey] = []byte("x") }, "the machine's key in it"},
		"not an old node key":   {func(s engineKeys) { inBlock(t, s, "OldPrivateNodeKey", `"x"`) }, "key in its current profile"},
		"not a lock key":        {func(s engineKeys) { inBlock(t, s, "NetworkLockKey", `"x"`) }, "key in its current profile"},
		"not a node's ID":       {func(s engineKeys) { inBlock(t, s, "NodeID", `5`) }, "key in its current profile"},
		"not a user's":          {func(s engineKeys) { inBlock(t, s, "UserProfile", `5`) }, "key in its current profile"},
		"not a list of the IDs": {func(s engineKeys) { inBlock(t, s, "DisallowedTKAStateIDs", `5`) }, "key in its current profile"},
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			state := anIdentity(t, "0a9f", ipn.NewPrefs())
			tc.change(state)
			writeState(t, dir, state)
			if err := os.WriteFile(filepath.Join(dir, "beside"), nil, 0o600); err != nil {
				t.Fatal(err)
			}
			before := everything(t, dir)
			if err := identityOnly(dir, true, ipn.NewPrefs(), t.Errorf); !errors.Is(err, ErrEngineState) || !strings.Contains(err.Error(), tc.says) {
				t.Errorf("%v, want ErrEngineState saying %q", err, tc.says)
			}
			if got := everything(t, dir); !reflect.DeepEqual(got, before) {
				t.Errorf("the directory was changed to %q", got)
			}
		})
	}
}

// Prefs are not the identity: where the engine cannot read them they go, and the
// node comes back. The same is so of an attestation key, which it starts without.
func TestAnInterfaceStartDoesWithoutPrefsTheEngineCannotRead(t *testing.T) {
	for name, change := range map[string]func(s engineKeys){
		"a pref of another type": func(s engineKeys) {
			var prefs map[string]json.RawMessage
			if err := json.Unmarshal(s["profile-0a9f"], &prefs); err != nil {
				t.Fatal(err)
			}
			prefs["RouteAll"] = []byte(`"yes"`)
			s["profile-0a9f"] = asJSON(t, prefs)
		},
		"an attestation key": func(s engineKeys) { inBlock(t, s, "AttestationKey", `{"a":1}`) },
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			state := anIdentity(t, "0a9f", ipn.NewPrefs())
			change(state)
			writeState(t, dir, state)
			if err := identityOnly(dir, true, ipn.NewPrefs(), t.Errorf); err != nil {
				t.Fatal(err)
			}
			if err := startBackend(engineStartsOn(t, dir, "0a9f"), Options{ControlURL: "http://127.0.0.1:1", Hostname: "device"}); err != nil {
				t.Error(err)
			}
		})
	}
}

// A state file with nothing in it is as good as none, for the engine's store
// too.
func TestAFirstJoinGoesOnFromAnEmptyStateFile(t *testing.T) {
	for _, holds := range []string{"", "null", "{}"} {
		dir := t.TempDir()
		path := filepath.Join(dir, stateFile)
		if err := os.WriteFile(path, []byte(holds), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := identityOnly(dir, false, ipn.NewPrefs(), t.Errorf); err != nil {
			t.Fatalf("%q: %v", holds, err)
		}
		s, err := store.New(logger.Discard, path)
		if err != nil {
			t.Fatalf("%q: the engine's store: %v", holds, err)
		}
		if err := s.WriteState("a", []byte("b")); err != nil {
			t.Errorf("%q: the engine's store: %v", holds, err)
		}
	}
}

// No more of a state file is read than the engine could have written, and no
// more of a name is said than a line has room for.
func TestAnInterfaceStartReadsAndSaysNoMoreThanItsLimits(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, stateFile)
	writeState(t, dir, anIdentity(t, "0a9f", ipn.NewPrefs()))
	if err := os.Truncate(path, 1<<40); err != nil {
		t.Skipf("no sparse file here: %v", err)
	}
	if err := identityOnly(dir, true, ipn.NewPrefs(), t.Errorf); !errors.Is(err, ErrEngineState) || !strings.Contains(err.Error(), "larger than") {
		t.Errorf("%v, want ErrEngineState saying it is too large", err)
	}

	state := anIdentity(t, "0a9f", ipn.NewPrefs())
	state[ipn.StateKey(strings.Repeat("k", 100_000))] = []byte("1")
	writeState(t, dir, state)
	said := ""
	if err := identityOnly(dir, true, ipn.NewPrefs(), func(format string, args ...any) { said += fmt.Sprintf(format, args...) }); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(said, `kkk..." in `) || len(said) > 1000 {
		t.Errorf("said %d bytes: %.200s", len(said), said)
	}
}

// What is kept is kept as the engine wrote it, with no test of its own for what
// the engine does with each field. A field that the engine adds to one of these
// is looked at before it is added here.
func TestTheKeptPartsHaveOnlyTheFieldsThatWereLookedAt(t *testing.T) {
	fields := func(of reflect.Type) (names []string) {
		for _, field := range reflect.VisibleFields(of) {
			if field.Name != "_" {
				names = append(names, field.Name+" "+field.Type.String())
			}
		}
		slices.Sort(names)
		return names
	}
	block := fields(reflect.TypeFor[persist.Persist]())
	attestation := slices.Index(block, "AttestationKey key.HardwareAttestationKey")
	if attestation < 0 {
		t.Fatalf("persist.Persist has no AttestationKey: %q", block)
	}
	if got, want := slices.Delete(block, attestation, attestation+1), fields(reflect.TypeFor[keyBlock]()); !slices.Equal(got, want) {
		t.Errorf("the engine's key block has %q beside the AttestationKey, want %q", got, want)
	}
	// The start writes the rest of the entry anew from the prefs it sets and
	// from what the head answers; LocalUserID is used on Windows alone.
	if got, want := fields(reflect.TypeFor[ipn.LoginProfile]()), []string{
		"ControlURL string", "ID ipn.ProfileID", "Key ipn.StateKey", "LocalUserID ipn.WindowsUserID", "Name string",
		"NetworkProfile ipn.NetworkProfile", "NodeID tailcfg.StableNodeID", "UserProfile tailcfg.UserProfile",
	}; !slices.Equal(got, want) {
		t.Errorf("a profile's entry has %q, want %q", got, want)
	}
	if got, want := fields(reflect.TypeFor[ipn.NetworkProfile]()), []string{"DisplayName string", "DomainName string", "MagicDNSName string"}; !slices.Equal(got, want) {
		t.Errorf("a network's profile has %q, want %q", got, want)
	}
}

// Where a step fails the start does too, and is tried again: the engine is not
// started on what could not be removed or written.
func TestAnInterfaceStartFailsWhereItsDirectoryCannotBeCleaned(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root writes to any directory")
	}
	for name, shut := range map[string]func(dir string) string{
		"what is beside the state file": func(dir string) string {
			beside := filepath.Join(dir, "beside")
			if err := os.MkdirAll(filepath.Join(beside, "it"), 0o700); err != nil {
				t.Fatal(err)
			}
			return beside
		},
		"what is in the state file": func(dir string) string { return dir },
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			state := anIdentity(t, "0a9f", ipn.NewPrefs())
			state["_serve/0a9f"] = []byte(`{"TCP":{"8443":{"TCPForward":"127.0.0.1:1"}}}`)
			writeState(t, dir, state)
			closed := shut(dir)
			if err := os.Chmod(closed, 0o500); err != nil {
				t.Fatal(err)
			}
			defer os.Chmod(closed, 0o700)
			if err := identityOnly(dir, true, ipn.NewPrefs(), t.Errorf); err == nil || errors.Is(err, ErrEngineState) {
				t.Errorf("%v, want an error that is not ErrEngineState", err)
			}
			if got := readState(t, dir); !reflect.DeepEqual(got, state) {
				t.Errorf("the state file holds %d things, want the %d it held", len(got), len(state))
			}
		})
	}
}

// The state file is replaced and never written over, so that a start that stops
// halfway leaves the one that was there.
func TestTheStateFileIsReplacedAndNotWrittenOver(t *testing.T) {
	dir, was := t.TempDir(), filepath.Join(t.TempDir(), "was")
	state := anIdentity(t, "0a9f", ipn.NewPrefs())
	state["_x"] = []byte("1")
	writeState(t, dir, state)
	path := filepath.Join(dir, stateFile)
	before, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Link(path, was); err != nil {
		t.Skipf("no hard links here: %v", err)
	}
	if err := identityOnly(dir, true, ipn.NewPrefs(), func(string, ...any) {}); err != nil {
		t.Fatal(err)
	}
	if after, err := os.ReadFile(was); err != nil || string(after) != string(before) {
		t.Errorf("the file that was there was written over (%v)", err)
	}
	if got := readState(t, dir); len(got) != 4 {
		t.Errorf("the state holds %d things, want the identity's 4", len(got))
	}
}
