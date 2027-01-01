package tsnode

import (
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net/netip"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"tailscale.com/control/controlclient"
	"tailscale.com/drive"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnlocal"
	"tailscale.com/ipn/store"
	"tailscale.com/tailcfg"
	"tailscale.com/tsd"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
	"tailscale.com/types/logid"
	"tailscale.com/types/opt"
	"tailscale.com/types/persist"
	"tailscale.com/wgengine"
)

type engineKeys = map[ipn.StateKey][]byte

func asJSON(t *testing.T, v any) []byte {
	t.Helper()
	raw, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

// anIdentity is the engine's state for a node that has joined, with prefs, the
// node's key put in, as its current profile.
func anIdentity(t *testing.T, id string, prefs *ipn.Prefs) engineKeys {
	t.Helper()
	machine, err := key.NewMachine().MarshalText()
	if err != nil {
		t.Fatal(err)
	}
	prefs = prefs.Clone()
	prefs.Persist = &persist.Persist{PrivateNodeKey: key.NewNode(), NodeID: "n1", UserProfile: tailcfg.UserProfile{LoginName: "node@example"}}
	return engineKeys{
		ipn.MachineKeyStateKey:     machine,
		ipn.CurrentProfileStateKey: []byte("profile-" + id),
		ipn.KnownProfilesStateKey: asJSON(t, map[string]ipn.LoginProfile{
			id: {ID: ipn.ProfileID(id), Key: ipn.StateKey("profile-" + id), Name: "node@example", NodeID: "n1"}}),
		ipn.StateKey("profile-" + id): prefs.ToBytes(),
	}
}

func writeState(t *testing.T, dir string, state engineKeys) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, stateFile), asJSON(t, state), 0o600); err != nil {
		t.Fatal(err)
	}
}

func readState(t *testing.T, dir string) (state engineKeys) {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(dir, stateFile))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, &state); err != nil {
		t.Fatal(err)
	}
	return state
}

// everything is what is under dir: each file with what is in it, and each link
// with where it leads.
func everything(t *testing.T, dir string) map[string]string {
	t.Helper()
	all := map[string]string{}
	err := filepath.WalkDir(dir, func(path string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		name, _ := filepath.Rel(dir, path)
		if d.Type()&os.ModeSymlink != 0 {
			to, err := os.Readlink(path)
			all[name] = "-> " + to
			return err
		}
		raw, err := os.ReadFile(path)
		all[name] = string(raw)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	return all
}

// The engine starts in interface mode on the machine's key, the current
// profile, its entry and its keys. All else in the engine's directory is
// removed, and named where it is not the engine's own leavings.
func TestAnInterfaceStartKeepsTheIdentityAndNothingElse(t *testing.T) {
	dir, outside := t.TempDir(), t.TempDir()
	if err := os.WriteFile(filepath.Join(outside, "theirs"), []byte("theirs"), 0o600); err != nil {
		t.Fatal(err)
	}
	prefs := ipn.NewPrefs()
	prefs.Hostname = "stored"
	identity := anIdentity(t, "0a9f", prefs)
	state := maps.Clone(identity)
	maps.Copy(state, engineKeys{
		"_serve/0a9f":                     []byte(`{"TCP":{"8443":{"TCPForward":"127.0.0.1:1"}}}`),
		"_serve/beef":                     []byte("{}"),
		"_daemon":                         prefs.ToBytes(),
		"_debug_magicsock_until":          []byte("99999999999"),
		"acme-account.key.pem":            []byte("key"),
		"profile-beef":                    prefs.ToBytes(),
		"node.example.ts.net\n.crt":       []byte("cert"),
		ipn.StateKey("profile-../../..."): nil,
	})
	profiles := map[string]ipn.LoginProfile{}
	if err := json.Unmarshal(state[ipn.KnownProfilesStateKey], &profiles); err != nil {
		t.Fatal(err)
	}
	profiles["beef"] = ipn.LoginProfile{ID: "beef", Key: "profile-beef"}
	// Another entry by the current one's key, which is what the engine looks for.
	profiles["cafe"] = ipn.LoginProfile{ID: "../../cafe", Key: "profile-0a9f"}
	state[ipn.KnownProfilesStateKey] = asJSON(t, profiles)
	writeState(t, dir, state)
	for _, name := range []string{
		"profile-data/0a9f/netmap-cache/73656c66", "profile-data/beef/files/kept", "tailscaled.log.conf", "tailscaled.log1.txt",
		"sockstats.log1.txt", "tailscaled.state.tmp123", "tailscaled.state.tmp", "certs/node.crt", "tka-profiles/0a9f/x", "theirs.txt",
	} {
		path := filepath.Join(dir, name)
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(name), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	for link, to := range map[string]string{"linked-dir": outside, "linked-file": filepath.Join(outside, "theirs"), "certs/out": outside} {
		if err := os.Symlink(to, filepath.Join(dir, link)); err != nil {
			t.Fatal(err)
		}
	}

	var said []string
	warnf := func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }
	starts := interfacePrefs(Options{ControlURL: "http://127.0.0.1:1", Hostname: "device"})
	if err := identityOnly(dir, true, starts, warnf); err != nil {
		t.Fatal(err)
	}

	if got := slices.Collect(maps.Keys(everything(t, dir))); !slices.Equal(got, []string{stateFile}) {
		t.Errorf("the directory holds %q, want the state file alone", got)
	}
	if got := everything(t, outside); !maps.Equal(got, map[string]string{"theirs": "theirs"}) {
		t.Errorf("what the links lead to was touched: %q", got)
	}
	if info, err := os.Lstat(filepath.Join(dir, stateFile)); err != nil || info.Mode() != 0o600 {
		t.Errorf("the state file: %v, %v, want a regular file of mode 0600", info.Mode(), err)
	}
	kept := readState(t, dir)
	if got, want := slices.Sorted(maps.Keys(kept)), slices.Sorted(maps.Keys(identity)); !slices.Equal(got, want) {
		t.Errorf("the state holds %q, want %q", got, want)
	}
	for _, name := range []ipn.StateKey{ipn.MachineKeyStateKey, ipn.CurrentProfileStateKey} {
		if string(kept[name]) != string(identity[name]) {
			t.Errorf("%s was changed", name)
		}
	}
	var entries map[string]ipn.LoginProfile
	if err := json.Unmarshal(kept[ipn.KnownProfilesStateKey], &entries); err != nil || len(entries) != 1 || entries["0a9f"].Name != "node@example" {
		t.Errorf("the profiles are %+v (%v), want the current one as it was", entries, err)
	}
	var block, was map[string]json.RawMessage
	if err := errors.Join(json.Unmarshal(kept["profile-0a9f"], &block), json.Unmarshal(identity["profile-0a9f"], &was)); err != nil {
		t.Fatal(err)
	}
	if string(asJSON(t, block["Config"])) != string(asJSON(t, was["Config"])) {
		t.Error("the profile's keys are not as they were")
	}
	block["Config"] = []byte("null")
	if got, want := string(asJSON(t, block)), asJSON(t, starts); !sameJSON(t, got, string(want)) {
		t.Errorf("the profile's prefs are %s, want %s", got, want)
	}

	// What is said names what nobody expects there, each on the one line.
	if len(said) != 1 {
		t.Fatalf("said %d things: %q", len(said), said)
	}
	for _, want := range []string{
		`"certs"`, `"linked-dir"`, `"linked-file"`, `"theirs.txt"`, `"tka-profiles"`, `"_serve/0a9f" in tailscaled.state`, `"_daemon" in`,
		`"acme-account.key.pem" in`, `"profile-beef" in`, `"node.example.ts.net\n.crt" in`, dir, "what an interface-mode start does not use",
	} {
		if !strings.Contains(said[0], want) {
			t.Errorf("what was removed is said without %s: %s", want, said[0])
		}
	}
	for _, usual := range []string{"profile-data", "tailscaled.log", "sockstats", "state.tmp", "_serve/beef", "\n"} {
		if strings.Contains(said[0], usual) {
			t.Errorf("what is always left there is said too (%q): %s", usual, said[0])
		}
	}

	// The next start finds nothing to do, and does nothing.
	before, err := os.Stat(filepath.Join(dir, stateFile))
	if err != nil {
		t.Fatal(err)
	}
	said = nil
	if err := identityOnly(dir, true, starts, warnf); err != nil || said != nil {
		t.Errorf("the next start: %v, and says %q", err, said)
	}
	if after, err := os.Stat(filepath.Join(dir, stateFile)); err != nil || !os.SameFile(before, after) {
		t.Errorf("the next start wrote the state file again (%v)", err)
	}
	engineStartsOn(t, dir, "0a9f")
}

// A second profile goes where the list of profiles is all there is of it.
func TestAnInterfaceStartListsTheCurrentProfileAlone(t *testing.T) {
	dir := t.TempDir()
	state := anIdentity(t, "0a9f", ipn.NewPrefs())
	var profiles map[string]ipn.LoginProfile
	if err := json.Unmarshal(state[ipn.KnownProfilesStateKey], &profiles); err != nil {
		t.Fatal(err)
	}
	profiles["beef"] = ipn.LoginProfile{ID: "beef", Key: "profile-beef"}
	state[ipn.KnownProfilesStateKey] = asJSON(t, profiles)
	writeState(t, dir, state)
	if err := identityOnly(dir, true, ipn.NewPrefs(), t.Logf); err != nil {
		t.Fatal(err)
	}
	profiles = nil
	if err := json.Unmarshal(readState(t, dir)[ipn.KnownProfilesStateKey], &profiles); err != nil || len(profiles) != 1 || profiles["0a9f"].ID != "0a9f" {
		t.Errorf("the profiles are %+v (%v), want the current one alone", profiles, err)
	}
	engineStartsOn(t, dir, "0a9f")
}

// A profile's entry names no user of this machine, and the rest of it is as it
// was. The engine writes that user's current profile beside the node's at every
// start, so with one named each start would find something to take out.
func TestAnInterfaceStartTakesTheUserOutOfTheProfilesEntry(t *testing.T) {
	entry := func(state engineKeys) ipn.LoginProfile {
		t.Helper()
		var profiles map[string]ipn.LoginProfile
		if err := json.Unmarshal(state[ipn.KnownProfilesStateKey], &profiles); err != nil || len(profiles) != 1 {
			t.Fatalf("the profiles are %+v (%v)", profiles, err)
		}
		return profiles["0a9f"]
	}
	for name, others := range map[string]engineKeys{
		"the entry alone":                 nil,
		"and that user's current profile": {ipn.CurrentProfileKey("S-1-5-21"): []byte("profile-0a9f")},
	} {
		t.Run(name, func(t *testing.T) {
			dir, said := t.TempDir(), ""
			opts := Options{Dir: dir, ControlURL: "http://127.0.0.1:1", Hostname: "device",
				Warnf: func(format string, args ...any) { said += fmt.Sprintf(format, args...) }}
			state := anIdentity(t, "0a9f", interfacePrefs(Options{ControlURL: "http://127.0.0.1:1", Hostname: "device"}))
			was := entry(state)
			owned := was
			owned.LocalUserID = "S-1-5-21"
			state[ipn.KnownProfilesStateKey] = asJSON(t, map[string]ipn.LoginProfile{"0a9f": owned})
			maps.Copy(state, others)
			writeState(t, dir, state)

			path := filepath.Join(dir, stateFile)
			for start := range 3 {
				before, err := os.Stat(path)
				if err != nil {
					t.Fatal(err)
				}
				said = ""
				if err := readyEngineState(opts); err != nil {
					t.Fatal(err)
				}
				after, err := os.Stat(path)
				if err != nil {
					t.Fatal(err)
				}
				if wrote := !os.SameFile(before, after); wrote != (start == 0) || (said != "") != (start == 0 && others != nil) {
					t.Errorf("start %d wrote the state file: %t, and said %q", start, wrote, said)
				}
				if got := entry(readState(t, dir)); start == 0 && !reflect.DeepEqual(got, was) || got.LocalUserID != "" {
					t.Errorf("start %d left the entry %+v, want %+v", start, got, was)
				}
				lb := engineStartsOn(t, dir, "0a9f")
				if err := startBackend(lb, opts); err != nil {
					t.Fatal(err)
				}
				lb.Shutdown() // It writes to the file no more.
			}
		})
	}
}

// Nothing is said of more than the first few.
func TestWhatIsRemovedIsNamedUpToALimit(t *testing.T) {
	dir := t.TempDir()
	for i := range removedNamed + 3 {
		if err := os.Mkdir(filepath.Join(dir, fmt.Sprintf("dir-%02d", i)), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	said := ""
	if err := identityOnly(dir, false, ipn.NewPrefs(), func(format string, args ...any) { said += fmt.Sprintf(format, args...) }); err != nil {
		t.Fatal(err)
	}
	if strings.Count(said, "dir-") != removedNamed || !strings.HasSuffix(said, ", and 3 more") {
		t.Errorf("said: %s", said)
	}
	// Nothing was there to start on, and nothing was made.
	if got := everything(t, dir); len(got) != 0 {
		t.Errorf("the directory holds %v", got)
	}
}

// engineStartsOn has the engine's own store and profiles read dir, and the
// profile they come to be the one named id.
func engineStartsOn(t *testing.T, dir, id string) *ipnlocal.LocalBackend {
	t.Helper()
	lb := backendOn(t, dir)
	if got := lb.CurrentProfile(); string(got.ID()) != id {
		t.Fatalf("the engine starts on profile %q, want %q", got.ID(), id)
	}
	// The prefs it shows have the keys taken out, and whose they are left in.
	if persist := lb.Prefs().Persist(); !persist.Valid() || persist.NodeID() != "n1" {
		t.Fatal("the engine does not have the node's key block")
	}
	return lb
}

// backendOn is the engine's backend on the state in dir, as interface mode makes
// it, over an engine that reaches no network interface. It is not started.
func backendOn(t *testing.T, dir string) *ipnlocal.LocalBackend {
	t.Helper()
	t.Setenv("TS_LOGS_DIR", t.TempDir())
	logf := logger.Discard
	sys := tsd.NewSystem()
	t.Cleanup(sys.Bus.Get().Close)
	stateStore, err := store.New(logf, filepath.Join(dir, stateFile))
	if err != nil {
		t.Fatal(err)
	}
	sys.Set(stateStore)
	engine, err := wgengine.NewFakeUserspaceEngine(logf, sys.Set, sys.HealthTracker.Get(), sys.UserMetricsRegistry(), sys.Bus.Get())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(engine.Close)
	sys.Set(engine)
	lb, err := ipnlocal.NewLocalBackend(logf, logid.PublicID{}, sys, controlclient.LoginDefault|controlclient.LocalBackendStartKeyOSNeutral)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(lb.Shutdown)
	lb.SetVarRoot(dir)
	return lb
}

// A state file that holds no identity the engine could have written is not
// started on, and is left as it is with all that is beside it.
func TestAnInterfaceStartRefusesAnIdentityTheEngineDidNotWrite(t *testing.T) {
	const id = "0a9f"
	current := ipn.StateKey("profile-" + id)
	entry := func(p ipn.LoginProfile) func(t *testing.T, s engineKeys) {
		return func(t *testing.T, s engineKeys) {
			s[ipn.KnownProfilesStateKey] = asJSON(t, map[string]ipn.LoginProfile{id: p})
		}
	}
	// named is a state that is whole, but for how its profile is named.
	named := func(name string) func(*testing.T, engineKeys) {
		return func(t *testing.T, s engineKeys) {
			maps.DeleteFunc(s, func(ipn.StateKey, []byte) bool { return true })
			maps.Copy(s, anIdentity(t, name, ipn.NewPrefs()))
		}
	}
	for name, tc := range map[string]struct {
		change func(t *testing.T, s engineKeys)
		first  bool // refused for a first join too
		says   string
	}{
		"no current profile": {func(t *testing.T, s engineKeys) { delete(s, ipn.CurrentProfileStateKey) }, false, "names no current profile"},
		"nothing":            {func(t *testing.T, s engineKeys) { clear(s) }, false, "names no current profile"},
		"a sealed state": {func(t *testing.T, s engineKeys) {
			clear(s)
			s["key"], s["nonce"], s["data"] = []byte("k"), []byte("n"), []byte("d")
		}, false, "names no current profile"},
		"a path out":          {named("../../../outside"), true, `named "profile-../../../outside", and the engine names one "profile-" and four hexadecimal digits`},
		"a path in":           {named("a/b1"), true, "four hexadecimal digits"},
		"dots":                {named(".."), true, "four hexadecimal digits"},
		"upper case":          {named("0A9F"), true, "four hexadecimal digits"},
		"too short":           {named("0a9"), true, "four hexadecimal digits"},
		"too long":            {named("0a9f0"), true, "four hexadecimal digits"},
		"a newline":           {named("0a9\n"), true, `"profile-0a9\n"`},
		"a name without end":  {named(strings.Repeat("a", 5000)), true, strings.Repeat("a", 56) + `..."`},
		"another kind of key": {func(t *testing.T, s engineKeys) { s[ipn.CurrentProfileStateKey] = []byte("user-1000") }, true, `named "user-1000"`},
		"no profiles":         {func(t *testing.T, s engineKeys) { delete(s, ipn.KnownProfilesStateKey) }, true, "list of profiles is not in the form"},
		"profiles not a list": {func(t *testing.T, s engineKeys) { s[ipn.KnownProfilesStateKey] = []byte("[]") }, true, "list of profiles is not in the form"},
		"no such profile":     {func(t *testing.T, s engineKeys) { s[ipn.KnownProfilesStateKey] = []byte("{}") }, true, "no entry for the current one"},
		"an empty entry":      {func(t *testing.T, s engineKeys) { s[ipn.KnownProfilesStateKey] = []byte(`{"0a9f":null}`) }, true, "no entry for the current one"},
		"another's ID":        {entry(ipn.LoginProfile{ID: "../../../outside", Key: current}), true, "no entry for the current one"},
		"another's key":       {entry(ipn.LoginProfile{ID: id, Key: "profile-beef"}), true, "no entry for the current one"},
		"no prefs":            {func(t *testing.T, s engineKeys) { delete(s, current) }, true, "current profile, \"profile-0a9f\", is not in the form"},
		"no key block":        {func(t *testing.T, s engineKeys) { s[current] = []byte("{}") }, true, "holds no key"},
		"an empty key block":  {func(t *testing.T, s engineKeys) { s[current] = []byte(`{"Config":null}`) }, true, "holds no key"},
		"no node key":         {func(t *testing.T, s engineKeys) { s[current] = []byte(`{"Config":{}}`) }, true, "holds no key"},
		"not a node key":      {func(t *testing.T, s engineKeys) { s[current] = []byte(`{"Config":{"PrivateNodeKey":"x"}}`) }, true, "key in its current profile"},
	} {
		t.Run(name, func(t *testing.T) {
			for _, rejoin := range []bool{true, false} {
				dir := t.TempDir()
				state := anIdentity(t, id, ipn.NewPrefs())
				tc.change(t, state)
				writeState(t, dir, state)
				if err := os.WriteFile(filepath.Join(dir, "beside"), []byte("it"), 0o600); err != nil {
					t.Fatal(err)
				}
				before := everything(t, dir)
				err := identityOnly(dir, rejoin, ipn.NewPrefs(), func(string, ...any) {})
				if !rejoin && !tc.first {
					if err != nil {
						t.Errorf("a first join: %v, want it to go on", err)
					}
					// On nothing but the machine's key.
					if got := readState(t, dir); len(got) != len(anyOf(state, ipn.MachineKeyStateKey)) || len(everything(t, dir)) != 1 {
						t.Errorf("a first join goes on with %q", slices.Collect(maps.Keys(got)))
					}
					continue
				}
				if !errors.Is(err, ErrEngineState) || !strings.Contains(err.Error(), tc.says) {
					t.Fatalf("rejoin %t: %v, want ErrEngineState saying %q", rejoin, err, tc.says)
				}
				for _, want := range []string{dir, "Nothing was changed", "Re-enrol"} {
					if !strings.Contains(err.Error(), want) {
						t.Errorf("the refusal does not say %q: %v", want, err)
					}
				}
				if strings.Contains(err.Error(), "\n") {
					t.Errorf("the refusal is more than a line: %q", err)
				}
				if got := everything(t, dir); !maps.Equal(got, before) {
					t.Errorf("rejoin %t: the directory was changed to %q", rejoin, got)
				}
			}
		})
	}
}

func anyOf(state engineKeys, names ...ipn.StateKey) engineKeys {
	of := engineKeys{}
	for _, name := range names {
		if value, ok := state[name]; ok {
			of[name] = value
		}
	}
	return of
}

func TestAnInterfaceStartRefusesAStateFileThatIsNone(t *testing.T) {
	elsewhere := t.TempDir()
	writeState(t, elsewhere, anIdentity(t, "0a9f", ipn.NewPrefs()))
	for name, tc := range map[string]struct {
		make func(path string) error
		says string
	}{
		"a link":      {func(path string) error { return os.Symlink(filepath.Join(elsewhere, stateFile), path) }, "not a regular file"},
		"a directory": {func(path string) error { return os.Mkdir(path, 0o700) }, "not a regular file"},
		"not JSON":    {func(path string) error { return os.WriteFile(path, []byte("state"), 0o600) }, "not in the form"},
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			if err := tc.make(filepath.Join(dir, stateFile)); err != nil {
				t.Fatal(err)
			}
			if err := identityOnly(dir, true, ipn.NewPrefs(), t.Errorf); !errors.Is(err, ErrEngineState) || !strings.Contains(err.Error(), tc.says) {
				t.Errorf("%v, want ErrEngineState saying %q", err, tc.says)
			}
		})
	}
	// A file that cannot be read may be read the next time.
	t.Run("one that cannot be read", func(t *testing.T) {
		if os.Geteuid() == 0 {
			t.Skip("root reads any file")
		}
		dir := t.TempDir()
		writeState(t, dir, anIdentity(t, "0a9f", ipn.NewPrefs()))
		if err := os.Chmod(filepath.Join(dir, stateFile), 0); err != nil {
			t.Fatal(err)
		}
		if err := identityOnly(dir, true, ipn.NewPrefs(), t.Errorf); err == nil || errors.Is(err, ErrEngineState) {
			t.Errorf("%v, want an error that is not ErrEngineState", err)
		}
	})
}

// No pref that the state file holds is the engine's in interface mode: not once
// it has started, and not in the time before, when it has been made and not yet
// told what to start with. Each of the two is held by itself: the state file is
// put right before the engine reads it, and the start sets every pref.
//
// Each field of the engine's prefs is stored as something the start does not
// set, whatever fields the engine has: all of them at once, and then one at a
// time those the engine did not take up beside the others. One of a type that is
// not known here fails the test until it is said how to fill it, and so does one
// the engine never takes up.
func TestNoStoredPrefSurvivesAnInterfaceStart(t *testing.T) {
	// The node's keys, which are what is kept, and a field with nothing in it.
	notPrefs := map[string]bool{"Persist": true, "AllowSingleHosts": true}
	prefs := reflect.TypeFor[ipn.Prefs]()
	if field, ok := prefs.FieldByName("AllowSingleHosts"); ok && field.Type.Size() != 0 {
		t.Error("AllowSingleHosts has something in it now: take it out of the exceptions")
	}
	var all []string
	for _, field := range reflect.VisibleFields(prefs) {
		if !field.IsExported() {
			t.Fatalf("ipn.Prefs has a field that is not exported, %s: say here how it is held", field.Name)
		}
		if !notPrefs[field.Name] {
			all = append(all, field.Name)
		}
	}
	for _, name := range startsWithout(t, all, all) {
		if left := startsWithout(t, all, []string{name}); len(left) > 0 {
			t.Errorf("the engine does not take up a stored %s: say here how it is held", name)
		}
	}
}

// startsWithout has a state file with something else stored in it than the start
// sets for each of the fields named. It starts an engine on the file as it is,
// and looks at one on the file that identityOnly leaves, and fails the test
// where, of all of them, one is not what the start sets: after the start, and
// before it. It answers those stored that an engine on the file as it is did
// not have, of which the test says nothing.
func startsWithout(t *testing.T, all, stored []string) (notTaken []string) {
	t.Helper()
	opts := Options{ControlURL: "http://127.0.0.1:1", Hostname: "device"}
	sets := reflect.ValueOf(interfacePrefs(opts)).Elem()
	prefs := ipn.NewPrefs()
	planted := reflect.ValueOf(prefs).Elem()
	for _, name := range stored {
		fillOtherThan(t, name, planted.FieldByName(name), sets.FieldByName(name))
	}
	identity := anIdentity(t, "0a9f", prefs)
	onDisk := func(dir string) *ipn.Prefs {
		t.Helper()
		prefs := new(ipn.Prefs)
		if err := ipn.PrefsFromBytes(readState(t, dir)["profile-0a9f"], prefs); err != nil || prefs.Persist == nil {
			t.Fatalf("the profile on disk has no key block (%v)", err)
		}
		return prefs
	}
	asTheStartSets := func(when, where string, got *ipn.Prefs) {
		t.Helper()
		for _, name := range all {
			value, want := reflect.ValueOf(got).Elem().FieldByName(name), sets.FieldByName(name)
			if string(asJSON(t, value.Interface())) != string(asJSON(t, want.Interface())) {
				t.Errorf("%s the start %s %s %v, want %v, which the start sets", when, where, name, value, want)
			}
		}
	}

	dir := t.TempDir()
	writeState(t, dir, identity)
	nodeKey := onDisk(dir).Persist.PrivateNodeKey
	lb := engineStartsOn(t, dir, "0a9f")
	before := reflect.ValueOf(lb.Prefs().AsStruct()).Elem()
	for _, name := range stored {
		if !reflect.DeepEqual(before.FieldByName(name).Interface(), planted.FieldByName(name).Interface()) {
			notTaken = append(notTaken, name)
		}
	}
	if err := startBackend(lb, opts); err != nil {
		t.Fatal(err)
	}
	asTheStartSets("after", "the engine has", lb.Prefs().AsStruct())
	asTheStartSets("after", "the state file has", onDisk(dir))

	clean := t.TempDir()
	writeState(t, clean, identity)
	if err := identityOnly(clean, true, interfacePrefs(opts), t.Errorf); err != nil {
		t.Fatal(err)
	}
	asTheStartSets("before", "the engine has", engineStartsOn(t, clean, "0a9f").Prefs().AsStruct())
	asTheStartSets("before", "the state file has", onDisk(clean))

	for _, dir := range []string{dir, clean} {
		if nodeKey.IsZero() || !onDisk(dir).Persist.PrivateNodeKey.Equal(nodeKey) {
			t.Error("the node's key was not kept")
		}
	}
	return notTaken
}

// A start on what the one before it left writes nothing: the engine stores the
// prefs it was started with, in its own form. Another name for the device is
// other prefs.
func TestAnInterfaceStartWritesThePrefsOnlyWhereTheyAreOthers(t *testing.T) {
	dir := t.TempDir()
	opts := Options{Dir: dir, ControlURL: "http://127.0.0.1:1", Hostname: "device", Warnf: t.Errorf}
	writeState(t, dir, anIdentity(t, "0a9f", ipn.NewPrefs()))
	path := filepath.Join(dir, stateFile)
	start := func(opts Options) (wrote bool) {
		t.Helper()
		before, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		if err := readyEngineState(opts); err != nil {
			t.Fatal(err)
		}
		after, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		wrote = !os.SameFile(before, after)
		lb := engineStartsOn(t, dir, "0a9f")
		if err := startBackend(lb, opts); err != nil {
			t.Fatal(err)
		}
		lb.Shutdown() // It writes to the file no more.
		return wrote
	}
	if !start(opts) {
		t.Error("a first start in interface mode left the prefs of another mode")
	}
	for range 2 {
		if start(opts) {
			t.Error("a start on the prefs of the one before wrote the state file")
		}
	}
	opts.Hostname = "renamed"
	if !start(opts) || start(opts) {
		t.Error("a start by another name writes the state file, and the next by that name does not")
	}
	opts.ControlURL = "http://localhost:1"
	if !start(opts) || start(opts) {
		t.Error("a start on another control URL writes the state file, and the next on that one does not")
	}
}

// One pref that is not the start's, whichever it is, is reason enough to write
// the state file, and what is written is the start's prefs.
func TestAnInterfaceStartWritesThePrefsWhereAnyOneIsAnother(t *testing.T) {
	want := interfacePrefs(Options{ControlURL: "http://127.0.0.1:1", Hostname: "device"})
	sets := reflect.ValueOf(want).Elem()
	for _, field := range reflect.VisibleFields(sets.Type()) {
		// The node's keys, and a field with nothing in it.
		if field.Name == "Persist" || field.Name == "AllowSingleHosts" {
			continue
		}
		// A struct's fields are prefs of their own.
		parts := [][]int{field.Index}
		if field.Name == "AutoUpdate" || field.Name == "AppConnector" {
			parts = nil
			for i := range field.Type.NumField() {
				parts = append(parts, append(slices.Clone(field.Index), i))
			}
		}
		for _, part := range parts {
			prefs := want.Clone()
			fillOtherThan(t, field.Name, reflect.ValueOf(prefs).Elem().FieldByIndex(part), sets.FieldByIndex(part))
			dir := t.TempDir()
			writeState(t, dir, anIdentity(t, "0a9f", prefs))
			if err := identityOnly(dir, true, want, t.Errorf); err != nil {
				t.Fatal(err)
			}
			got := ipn.NewPrefs()
			if err := ipn.PrefsFromBytes(readState(t, dir)["profile-0a9f"], got); err != nil {
				t.Fatal(err)
			}
			got.Persist = nil
			if !got.Equals(want) {
				t.Errorf("with another %s stored, part %v, the state file is left with %s", field.Name, part, got.Pretty())
			}
		}
	}
}

// With no key to join with, a start needs the identity to be there. With one it
// is a first join, and goes on.
func TestAnInterfaceStartWithNoKeyNeedsTheIdentity(t *testing.T) {
	for authKey, want := range map[string]error{"": ErrEngineState, "key": nil} {
		opts := Options{Dir: t.TempDir(), ControlURL: "http://127.0.0.1:1", Hostname: "device", AuthKey: authKey, Warnf: t.Errorf}
		state := anIdentity(t, "0a9f", ipn.NewPrefs())
		delete(state, ipn.CurrentProfileStateKey)
		delete(state, ipn.KnownProfilesStateKey)
		delete(state, "profile-0a9f")
		writeState(t, opts.Dir, state)
		if err := readyEngineState(opts); !errors.Is(err, want) {
			t.Errorf("with the key %q: %v, want %v", authKey, err, want)
		}
	}
}

func sameJSON(t *testing.T, a, b string) bool {
	t.Helper()
	var x, y any
	if err := errors.Join(json.Unmarshal([]byte(a), &x), json.Unmarshal([]byte(b), &y)); err != nil {
		t.Fatal(err)
	}
	return reflect.DeepEqual(x, y)
}

// fillOtherThan sets v to something that is neither nothing nor what other is,
// and to nothing only where that is all there is left: a bool that other has set.
func fillOtherThan(t *testing.T, name string, v, other reflect.Value) {
	t.Helper()
	if !fill(v) {
		t.Fatalf("no way is known here to fill %s, a %s: say one in fill", name, v.Type())
	}
	makeOther(t, name, v, other)
}

// makeOther has v, which is filled, differ from other, and in a struct each
// field from the same one of other.
func makeOther(t *testing.T, name string, v, other reflect.Value) {
	t.Helper()
	parts := 0
	if v.Kind() == reflect.Struct {
		for _, field := range reflect.VisibleFields(v.Type()) {
			if field.IsExported() {
				makeOther(t, name+"."+field.Name, v.FieldByIndex(field.Index), other.FieldByIndex(field.Index))
				parts++
			}
		}
	}
	if parts == 0 && reflect.DeepEqual(v.Interface(), other.Interface()) {
		if v.Kind() != reflect.Bool {
			t.Fatalf("%s is filled with %v, which the start sets", name, v)
		}
		v.SetBool(false)
	}
}

// fill puts something in v, and in each part of it, and reports whether it knew
// how.
func fill(v reflect.Value) bool {
	switch v.Interface().(type) {
	case netip.Addr:
		v.Set(reflect.ValueOf(netip.MustParseAddr("192.0.2.1")))
		return true
	case netip.AddrPort:
		v.Set(reflect.ValueOf(netip.MustParseAddrPort("192.0.2.1:7")))
		return true
	case netip.Prefix:
		v.Set(reflect.ValueOf(netip.MustParsePrefix("192.0.2.0/24")))
		return true
	case opt.Bool:
		// Neither is what it is where nothing is stored.
		v.Set(reflect.ValueOf(opt.NewBool(false)))
		return true
	case *drive.Share:
		v.Set(reflect.ValueOf(&drive.Share{Name: "stored", Path: "/stored"}))
		return true
	}
	switch v.Kind() {
	case reflect.Bool:
		v.SetBool(true)
	case reflect.String:
		v.SetString("stored")
	case reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64:
		v.SetInt(1)
	case reflect.Uint, reflect.Uint8, reflect.Uint16, reflect.Uint32, reflect.Uint64:
		v.SetUint(1)
	case reflect.Pointer:
		v.Set(reflect.New(v.Type().Elem()))
		return fill(v.Elem())
	case reflect.Slice:
		v.Set(reflect.MakeSlice(v.Type(), 1, 1))
		return fill(v.Index(0))
	case reflect.Struct:
		for _, field := range reflect.VisibleFields(v.Type()) {
			if !field.IsExported() || !fill(v.FieldByIndex(field.Index)) {
				return false
			}
		}
		return v.NumField() > 0
	default:
		return false
	}
	return true
}
