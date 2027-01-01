package tsnode

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnlocal"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
)

// Interface mode starts the engine on the node's identity, and on nothing else
// that is in the engine's directory.
//
// The engine keeps what it is asked to remember there, and takes it up again at
// its next start: which of this machine's files and ports it serves on the
// overlay, other profiles, certificates, a netmap. In userspace mode tsnet
// clears what is served at every start. Interface mode has no tsnet, and its
// engine is root's. 6net sets none of it, so a start in interface mode has
// none: what the directory holds beside the identity is removed before the
// engine reads it.
//
// The identity is four things in the engine's state file: the machine's key,
// the name of the current profile, that profile's one entry in the list of
// profiles, and the node's key in the profile itself. The name is also a
// directory's (profile-data/<id>), so it is taken only as the engine makes it.
//
// Beside the key the profile holds the engine's prefs, and the engine has those
// as soon as it is made, before it is told what to start with. So by then they
// are the ones interface mode starts with (interfacePrefs).

// ErrEngineState is a start in interface mode on a state directory whose engine
// state does not hold an identity the engine could have written, or whose
// engine directory is a link or not a directory. The engine is
// not started on it, and nothing in it is changed. A start that is tried again
// finds the same, so it is for a person: the sentence says what is wrong, and
// the remedy.
var ErrEngineState = errors.New("the engine's state does not hold an identity this node can start on in interface mode")

// profilePrefix and profileIDLen are how the engine names a profile's key in
// its state: "profile-" and the profile's ID, two random bytes in lowercase
// hexadecimal (ipnlocal's newUnusedID).
const (
	profilePrefix = "profile-"
	profileIDLen  = 4
)

// removedNamed is how many of the things that were removed are named.
const removedNamed = 20

// maxEngineState is more than any state file the engine writes. A start reads
// no more than that into memory.
const maxEngineState = 16 << 20

// readyEngineState readies the engine's directory for a start in interface mode
// with opts: the node's identity and the prefs of the start, and nothing else.
func readyEngineState(opts Options) error {
	return identityOnly(opts.Dir, opts.AuthKey == "", interfacePrefs(opts), warnTo(opts.Warnf))
}

// identityOnly has the engine's directory dir hold this node's identity and
// nothing else, with prefs for the prefs of its profile. rejoin says that the
// identity has to be there: the node has no key to join with.
//
// The state file is written only where something in it has to go, or is not as
// prefs has it, and a start whose file cannot be written then fails. That is not
// ErrEngineState: nothing is wrong with the identity. Every step is taken inside
// dir and follows no symbolic link in it, and dir is itself a directory and not a
// link: only the engine's own is emptied.
func identityOnly(dir string, rejoin bool, prefs *ipn.Prefs, warnf func(string, ...any)) error {
	root, err := openEngineDir(dir)
	if err != nil {
		return err
	}
	defer root.Close()

	held, err := readEngineState(root)
	if err != nil {
		return refusedState(dir, err)
	}
	identity, err := identityIn(held, rejoin, prefs)
	if err != nil {
		return refusedState(dir, err)
	}

	var removed []string
	names, err := fs.ReadDir(root.FS(), ".")
	if err != nil {
		return fmt.Errorf("tsnode: the engine's state: %w", err)
	}
	for _, entry := range names {
		name := entry.Name()
		// A state file with nothing in it, which the engine's store does not
		// open, goes too.
		if name == stateFile && held != nil {
			continue
		}
		// A link is removed, and not what it leads to.
		if err := root.RemoveAll(name); err != nil {
			return fmt.Errorf("tsnode: removing what an interface-mode start does not use: %w", err)
		}
		if !leftByEngine(name) {
			removed = append(removed, strconv.Quote(name))
		}
	}
	if !maps.EqualFunc(held, identity, bytes.Equal) {
		if err := writeEngineState(root, identity); err != nil {
			return fmt.Errorf("tsnode: writing the engine's state: %w", err)
		}
		for _, name := range slices.Sorted(maps.Keys(held)) {
			if _, kept := identity[name]; !kept && !servesNothing(name, held[name]) {
				removed = append(removed, strconv.Quote(shortened(string(name)))+" in "+stateFile)
			}
		}
	}
	if len(removed) > 0 {
		more := ""
		if n := len(removed) - removedNamed; n > 0 {
			removed, more = removed[:removedNamed], fmt.Sprintf(", and %d more", n)
		}
		warnf("removed from %q what an interface-mode start does not use: %s%s", dir, strings.Join(removed, ", "), more)
	}
	return nil
}

// openEngineDir opens the engine's directory, and refuses a link in its place.
func openEngineDir(dir string) (*os.Root, error) {
	named, err := os.Lstat(filepath.Clean(dir)) // a last slash would follow a link
	if err != nil {
		return nil, fmt.Errorf("tsnode: the engine's state: %w", err)
	}
	if !named.IsDir() {
		return nil, fmt.Errorf("tsnode: %w: %q is a link or not a directory, and a start in interface mode removes what is in the engine's directory. Nothing was changed. Put the directory itself there",
			ErrEngineState, dir)
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, fmt.Errorf("tsnode: the engine's state: %w", err)
	}
	// What was opened is what was looked at.
	if opened, err := root.Stat("."); err != nil || !os.SameFile(named, opened) {
		root.Close()
		return nil, fmt.Errorf("tsnode: the engine's state: %q was changed as it was opened (%v)", dir, err)
	}
	return root, nil
}

// notAnIdentity is what is wrong with a state file that holds none.
type notAnIdentity struct{ error }

// refusedState is the error of a start on dir that ended with err: an
// ErrEngineState for a state file that holds no identity, and for one that
// could not be read no more than that, which may pass.
func refusedState(dir string, err error) error {
	var none notAnIdentity
	if !errors.As(err, &none) {
		return fmt.Errorf("tsnode: reading the engine's state: %w", err)
	}
	return fmt.Errorf("tsnode: %w: %q: %w. Nothing was changed. Re-enrol with fresh material after revoking the device",
		ErrEngineState, filepath.Join(dir, stateFile), none.error)
}

// leftByEngine says whether name is one that an engine of this node's leaves in
// its directory as it runs: a cached netmap, a log, or a state file it did not
// finish writing.
func leftByEngine(name string) bool {
	return name == stateFile || name == "profile-data" || strings.HasPrefix(name, "tailscaled.log") ||
		strings.HasPrefix(name, "sockstats.log") || strings.HasPrefix(name, stateFile+".tmp")
}

// servesNothing says whether value, under name in the state file, is the serve
// configuration userspace mode leaves, which has nothing in it.
func servesNothing(name ipn.StateKey, value []byte) bool {
	if !strings.HasPrefix(string(name), string(ipn.ServeConfigKey(""))) {
		return false
	}
	switch string(bytes.TrimSpace(value)) {
	case "", "{}", "null":
		return true
	}
	return false
}

// readEngineState is the engine's state file as the engine's own store reads
// it. One that is not there, or is empty, holds nothing, which is nil.
func readEngineState(root *os.Root) (map[ipn.StateKey][]byte, error) {
	info, err := root.Lstat(stateFile)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	} else if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, notAnIdentity{errors.New("it is not a regular file")}
	}
	f, err := root.Open(stateFile)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, maxEngineState+1))
	if err != nil {
		return nil, err
	}
	if len(raw) > maxEngineState {
		return nil, notAnIdentity{fmt.Errorf("it is larger than %d bytes, and the engine writes none that is", maxEngineState)}
	}
	if len(raw) == 0 {
		return nil, nil
	}
	var held map[ipn.StateKey][]byte
	if err := json.Unmarshal(raw, &held); err != nil {
		return nil, notAnIdentity{fmt.Errorf("it is not in the form the engine writes: %w", err)}
	}
	return held, nil
}

// keyBlock is the engine's persist.Persist, the key block of a profile, but for
// its AttestationKey: one that cannot be read is no reason for the engine not to
// start, and any other field that cannot be is.
type keyBlock struct {
	PrivateNodeKey        key.NodePrivate
	OldPrivateNodeKey     key.NodePrivate
	UserProfile           tailcfg.UserProfile
	NetworkLockKey        key.NLPrivate
	NodeID                tailcfg.StableNodeID
	DisallowedTKAStateIDs []string
}

// identityIn is the identity in held, with want for its profile's prefs, and
// nothing else of held, or a notAnIdentity.
//
// Where held is that already it is answered as it is, and is no reason to write
// the file again. Prefs the engine cannot read are not want, and the profile's
// entry names no user: of one that does, the engine writes another current
// profile, that user's, at each start.
//
// With no current profile there is no identity yet, and only the machine's key
// is kept. That is a first join's; a rejoin is refused.
func identityIn(held map[ipn.StateKey][]byte, rejoin bool, want *ipn.Prefs) (map[ipn.StateKey][]byte, error) {
	identity := map[ipn.StateKey][]byte{}
	machine, hasMachine := held[ipn.MachineKeyStateKey]
	if hasMachine {
		var k key.MachinePrivate
		if err := k.UnmarshalText(machine); err != nil || k.IsZero() {
			return nil, notAnIdentity{errors.New("the machine's key in it is not one the engine writes")}
		}
		identity[ipn.MachineKeyStateKey] = machine
	}
	current := string(held[ipn.CurrentProfileStateKey])
	if current == "" {
		if rejoin {
			return nil, notAnIdentity{errors.New("it names no current profile")}
		}
		return identity, nil
	}
	id, ok := strings.CutPrefix(current, profilePrefix)
	if !ok || !isProfileID(id) {
		return nil, notAnIdentity{fmt.Errorf("its current profile is named %q, and the engine names one %q and four hexadecimal digits", shortened(current), profilePrefix)}
	}

	var profiles map[ipn.ProfileID]*ipn.LoginProfile
	if err := json.Unmarshal(held[ipn.KnownProfilesStateKey], &profiles); err != nil {
		return nil, notAnIdentity{fmt.Errorf("its list of profiles is not in the form the engine writes: %w", err)}
	}
	profile := profiles[ipn.ProfileID(id)]
	if profile == nil || string(profile.ID) != id || string(profile.Key) != current {
		return nil, notAnIdentity{fmt.Errorf("its list of profiles has no entry for the current one, %q, as the engine writes one", current)}
	}

	// The engine would make a new machine's key beside the node's, and the head
	// knows the node by both.
	if !hasMachine {
		return nil, notAnIdentity{errors.New("it holds a node's profile and no machine's key")}
	}

	// The key block is kept with all that is in it. That the engine can read it,
	// and that it holds a node's key, is all that is asked of it here.
	var stored struct{ Config json.RawMessage }
	var keys keyBlock
	if err := json.Unmarshal(held[ipn.StateKey(current)], &stored); err != nil {
		return nil, notAnIdentity{fmt.Errorf("its current profile, %q, is not in the form the engine writes: %w", current, err)}
	}
	if len(stored.Config) > 0 {
		if err := json.Unmarshal(stored.Config, &keys); err != nil {
			return nil, notAnIdentity{fmt.Errorf("the node's key in its current profile, %q, is not in the form the engine writes: %w", current, err)}
		}
	}
	if keys.PrivateNodeKey.IsZero() {
		return nil, notAnIdentity{fmt.Errorf("its current profile, %q, holds no key of a node's", current)}
	}

	identity[ipn.CurrentProfileStateKey] = held[ipn.CurrentProfileStateKey]
	identity[ipn.KnownProfilesStateKey] = held[ipn.KnownProfilesStateKey]
	identity[ipn.StateKey(current)] = held[ipn.StateKey(current)]
	same, err := holdsPrefs(held[ipn.StateKey(current)], want)
	if err != nil {
		return nil, err
	}
	if len(profiles) == 1 && len(identity) == len(held) && same && profile.LocalUserID == "" {
		return identity, nil
	}
	profile.LocalUserID = ""
	if identity[ipn.KnownProfilesStateKey], err = json.Marshal(map[ipn.ProfileID]*ipn.LoginProfile{ipn.ProfileID(id): profile}); err != nil {
		return nil, err
	}
	if identity[ipn.StateKey(current)], err = profileOf(want, stored.Config); err != nil {
		return nil, err
	}
	return identity, nil
}

// keysIn is the name of the node's key block in a profile.
const keysIn = "Config"

// profileOf is a profile as the engine reads one: prefs, and beside them the key
// block keys with every field and value it has, whether this program knows it or
// not. Its bytes may differ: they are set out as encoding/json does it. prefs has
// no key block of its own.
func profileOf(prefs *ipn.Prefs, keys json.RawMessage) ([]byte, error) {
	raw, err := json.Marshal(prefs)
	if err != nil {
		return nil, err
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(raw, &fields); err != nil {
		return nil, err
	}
	fields[keysIn] = keys
	return json.Marshal(fields)
}

// holdsPrefs says whether the prefs in profile, read as the engine reads them,
// are want in every field the engine stores.
func holdsPrefs(profile []byte, want *ipn.Prefs) (bool, error) {
	got := ipn.NewPrefs()
	if ipn.PrefsFromBytes(profile, got) != nil {
		return false, nil
	}
	got.Persist = nil
	a, err := json.Marshal(got)
	if err != nil {
		return false, err
	}
	b, err := json.Marshal(want)
	return bytes.Equal(a, b), err
}

// isProfileID says whether id is one the engine makes.
func isProfileID(id string) bool {
	return len(id) == profileIDLen && strings.Trim(id, "0123456789abcdef") == ""
}

// shortened is s, or the start of one too long to print.
func shortened(s string) string {
	const most = 64
	if len(s) > most {
		return s[:most] + "..."
	}
	return s
}

// writeEngineState puts state in place of the engine's state file, whole or not
// at all, in the form the engine's own store writes.
func writeEngineState(root *os.Root, state map[ipn.StateKey][]byte) (err error) {
	raw, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return err
	}
	// The name is free: everything but the state file has just been removed.
	const next = stateFile + ".tmp"
	f, err := root.OpenFile(next, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			f.Close()
			root.Remove(next)
		}
	}()
	if _, err := f.Write(raw); err != nil {
		return err
	}
	if err := f.Sync(); err != nil {
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := root.Rename(next, stateFile); err != nil {
		return err
	}
	dir, err := root.Open(".")
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Sync()
}

// startBackend starts lb with the prefs of interface mode in place of every
// pref it has. Of what the state file holds, the start keeps the node's keys.
func startBackend(lb *ipnlocal.LocalBackend, opts Options) error {
	return lb.Start(ipn.Options{UpdatePrefs: interfacePrefs(opts), AuthKey: opts.AuthKey})
}
