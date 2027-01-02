package supervise

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"slices"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/advert"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
	"github.com/sho/6net/client/internal/tsnode"
)

// A state directory that comes to root from the service user holds files that
// account made, may have open, and may have given other names. Root's daemon runs
// on none of them: what the install keeps it reads, checks field by field, and
// writes in new files of root's, and the rest it removes.

// treatment is what becomes of one of the client's names in such a directory.
type treatment int

const (
	// writtenAnew is a file the install reads, which has to be a plain one, and
	// whose place a new one takes.
	writtenAnew treatment = iota + 1
	// replaced is a file that is written anew where the install has something to
	// write, and is removed where it has not. Whatever else has the name is
	// removed.
	replaced
	// removed is what the daemon does without until it has written it.
	removed
	// madeAnew is the directory's lock file. An install that holds the directory has
	// a new one there before anything else (taking.locksAnew).
	madeAnew
	// unsaid is removed too, and holds nothing that is worth a word. A program that
	// needs it makes its own. One of root's own in a directory of root's stays.
	unsaid
)

// treatments is every name the client has in the state directory, by what an
// install to root does with it.
var treatments = map[string]treatment{
	"node.json":           writtenAnew,
	"enrollment.json":     writtenAnew,
	"claims.json":         writtenAnew,
	state.TSNetDir:        writtenAnew,
	"mode.json":           replaced,
	"status.json":         replaced,
	"ingress.json":        removed,
	"net-check.json":      removed,
	"attach.json":         removed,
	".attach.taken":       removed,
	"attach-outcome.json": removed,
	state.LoginDir:        removed,
	state.LockFile:        madeAnew,
	".attach.lock":        unsaid,
	".watch.lock":         unsaid,
}

// ErrUnfitIdentity is an install refused because the identity, or the enrollment,
// that the service user has kept is not one an install takes over, or cannot be read
// whole.
var ErrUnfitIdentity = errors.New("supervise: what the state directory holds cannot be kept")

// unfitError is ErrUnfitIdentity: what is not kept, and why.
type unfitError struct {
	what, dir string
	why       error
	late      bool
}

func (e *unfitError) Error() string {
	said := fmt.Sprintf("supervise: %s in %s cannot be kept: %v", e.what, terminal.Text(e.dir), e.why)
	if e.late {
		return said
	}
	return said + ". Nothing was written, and nothing was stopped. " + e.remedy()
}

func (e *unfitError) remedy() string {
	if errors.Is(e.why, state.ErrClaimsNotRead) {
		return "Put the record's own file there in its place. Without one this device is taken for one that other people may have been given too: if that will do, remove it. Then run the install again"
	}
	if errno := unix.Errno(0); errors.As(e.why, &errno) {
		return "That is the system's own error, and says nothing of what is kept there. Run the install again once the file can be read"
	}
	return "Enroll this machine again"
}

func (e *unfitError) Is(target error) bool { return target == ErrUnfitIdentity }
func (e *unfitError) Unwrap() error        { return e.why }

// UnconfirmedHeadError is an install refused because root's daemon would run on
// an identity, or an enrollment, that the service user has kept until now, and
// the control server it names is not one the install was told to expect
// (Options.ExpectHeadURL).
//
// HeadURL and NodeID are what the service user's files name. Each was
// checked first and is printable ASCII with no space, so it may be printed as it
// is; a file with anything else in them is ErrUnfitIdentity, which does not repeat
// the value. That says nothing of whose address it is: have the person compare it
// with one they were given elsewhere. StateDir and Expected are the caller's own,
// as it gave them. Error cleans them all.
type UnconfirmedHeadError struct {
	// StateDir is the daemon's state directory.
	StateDir string
	// NodeID is the node the identity is of, and "" for an enrollment.
	NodeID string
	// HeadURL is the control server that is named, as the install keeps it.
	HeadURL string
	// Expected is the one the install was told to expect, and "" for none.
	Expected string
	// Late is a refusal made with the service stopped. The error this one is
	// wrapped in says what became of it. Nothing in the directory was changed.
	Late bool

	account string
}

func (e *UnconfirmedHeadError) Error() string {
	on := "an enrollment"
	if e.NodeID != "" {
		on = "the identity of node " + terminal.Text(e.NodeID)
	}
	told := "this install was not told which to expect"
	if e.Expected != "" {
		told = "this install was told to expect " + terminal.Text(e.Expected)
	}
	said := fmt.Sprintf("supervise: the daemon is to run as root on %s in %s, which %s has kept until now. It names %s as its control server, and %s",
		on, terminal.Text(e.StateDir), accountNamed(e.account), terminal.Text(e.HeadURL), told)
	if e.Late {
		return said
	}
	return said + ". Nothing was written, and nothing was stopped. " + e.remedy()
}

func (e *UnconfirmedHeadError) remedy() string {
	return "Run the install again with the address this machine's network uses, or enroll the machine again"
}

// whatIsKept is what an install keeps of a directory that comes to root: what it
// read there and checked, and nothing else.
type whatIsKept struct {
	node *state.Node
	// enrollment is one that waits for a daemon there. staged says the install
	// puts one there itself.
	enrollment *state.Enrollment
	staged     bool
	// ranOut says that there was one that had run out, which is not kept.
	ranOut  bool
	claims  []state.Claim
	claimed bool
	update  *state.UpdateStatus
	// mode is how root's own daemon last ran (rootsMode), and nil for none.
	mode *state.Mode
	// engine is the engine's state file, and nil for none.
	engine []byte
	// head is the control server that has to be confirmed, and nil for none.
	head *UnconfirmedHeadError
}

// daemons is the store on the daemon's state directory, by its name.
func (o Options) daemons() *state.Store {
	daemon := &state.Store{Dir: o.StateDir}
	if o.rewrites {
		daemon = daemon.ToRewrite()
	}
	return daemon
}

// toKeep reads and checks what an install to root keeps of the state directory,
// before anything is stopped, and refuses a control server that nobody has
// confirmed. It changes nothing but staged, whose enrollment is one that is
// checked too where it was the service user's.
func (o Options) toKeep(ctx context.Context, staged *staging) error {
	return o.inStateDir(func(dir *os.File) error {
		d := o.daemonsAccount(ctx)
		var st unix.Stat_t
		if err := fstat(dir, &st); err != nil {
			return err
		}
		users, err := d.isUser(o.looks().owner(dir.Name(), st.Uid))
		if err != nil {
			return err
		}
		kept, err := o.readKept(d, dir, staged, users, false)
		if err == nil && o.nothingToRunOn(kept) {
			return fmt.Errorf("supervise: %w in %s, and no identity: what waits there has run out, or runs out too soon for a daemon to join with. Nothing was written, and nothing was stopped. %s",
				state.ErrNoEnrollment, terminal.Text(o.StateDir), anotherEnrollment(o))
		}
		return err
	})
}

// nothingToRunOn says that root's daemon would have neither an identity nor an
// enrollment in time to join with, and that this is not an install that allows it.
func (o Options) nothingToRunOn(kept *whatIsKept) bool {
	return !o.AllowUnenrolled && !kept.staged && kept.node == nil && kept.enrollment == nil
}

// noLeases is unleased by the state directory's name, before anything is stopped.
func (o Options) noLeases(ctx context.Context, l *leases) error {
	return o.inStateDir(func(dir *os.File) error { return o.unleased(ctx, dir, l, false) })
}

// inStateDir opens the state directory by its name for do. One that is not there
// has nothing in it.
func (o Options) inStateDir(do func(dir *os.File) error) error {
	dir, err := os.OpenFile(o.StateDir, os.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW, 0)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("supervise: reading what %s holds: %w", o.StateDir, err)
	}
	defer dir.Close()
	return do(dir)
}

// readKept is that, of the open state directory dir. users says that the
// directory is the service user's, or was until this install took it, and late
// that the service is stopped by now.
func (o Options) readKept(d *daemonsAccount, dir *os.File, staged *staging, users, late bool) (*whatIsKept, error) {
	daemon := state.Opened(dir, o.StateDir).ToRewrite()
	unfit := func(what string, why error) error { return &unfitError{what, o.StateDir, why, late} }
	c := &whatIsKept{staged: staged != nil}
	waiting, err := daemon.LoadStagedEnrollment()
	waits := err == nil
	if err != nil && !state.IsNoEnrollment(err) && staged == nil {
		// Beside an identity an enrollment is not kept, whatever it is.
		if _, nodeErr := daemon.LoadNodeInPlace(); nodeErr != nil {
			return nil, unfit("the enrollment", err)
		}
	}
	c.ranOut = waits && staged == nil && !unexpired(waiting, o.Now())
	switch {
	case staged != nil:
		if !late {
			if err := o.trust(d, c, staged, dir, users); err != nil {
				return nil, err
			}
		}
		// A daemon that had begun to join with the same enrollment has a key the
		// control server may know by now, and goes on with it.
		if !staged.discard && waits && waiting.EnrollmentID == staged.offer.enrollment.EnrollmentID {
			if c.engine, err = o.engine(dir, nil, &staged.offer.enrollment); err != nil {
				return nil, unfit("the identity", err)
			}
		}
	default:
		node, err := daemon.LoadNodeInPlace()
		if err != nil && !state.IsNotEnrolled(err) {
			return nil, unfit("the identity", err)
		}
		if err == nil {
			if node, err = enroll.KeptNode(node); err != nil {
				return nil, unfit("the identity", err)
			}
			c.node = &node
			c.head = &UnconfirmedHeadError{NodeID: node.NodeID, HeadURL: node.HeadURL}
			if c.claims, err = daemon.LoadClaimsInPlace(node.NodeID); err == nil {
				c.claimed = true
			} else if !errors.Is(err, state.ErrNoClaims) {
				return nil, unfit("the identity", err)
			}
			if c.engine, err = o.engine(dir, &node, nil); err != nil {
				return nil, unfit("the identity", err)
			}
			if !users {
				c.mode = o.rootsMode(dir, node.NodeID)
			}
			break
		}
		if !waits || c.ranOut {
			break
		}
		if !o.AllowUnenrolled && !unexpired(waiting, o.Now().Add(offerMargin)) {
			break // The daemon would not have joined with it by then.
		}
		named := waiting.Origin
		if waiting, err = enroll.KeptEnrollment(waiting); err != nil {
			return nil, unfit("the enrollment", err)
		}
		c.enrollment = &waiting
		theirs, err := o.usersEnrollment(d, dir, users)
		if err != nil {
			return nil, err
		}
		if theirs {
			c.head = &UnconfirmedHeadError{HeadURL: waiting.HeadURL}
		} else {
			waiting.Origin = named // Root's own word, in root's directory.
		}
		if c.engine, err = o.engine(dir, nil, &waiting); err != nil {
			return nil, unfit("the enrollment", err)
		}
	}
	if c.node != nil || c.enrollment != nil {
		if update := daemon.LoadUpdateInPlace(); update != nil && advert.Address(update.ManifestURL) == nil {
			c.update = &state.UpdateStatus{ManifestURL: update.ManifestURL}
		}
	}
	if c.head != nil && !enroll.SameHead(c.head.HeadURL, o.ExpectHeadURL) {
		c.head.StateDir, c.head.Expected, c.head.Late, c.head.account = o.StateDir, o.ExpectHeadURL, late, d.name
		return nil, c.head
	}
	return c, nil
}

// rootsMode is the record of how node last came up, in the open state directory
// dir, which is not the service user's: where the record and the identity are
// root's own files it is the word of a daemon of root's, and is believed although
// something else there is the service user's. Nil is any other: an install that was
// ended leaves root's directory with that account's identity in it until the last
// (taking.anew), and whatever else that account had there.
func (o Options) rootsMode(dir *os.File, node string) *state.Mode {
	for _, name := range []string{"node.json", "mode.json"} {
		var st unix.Stat_t
		if err := lookAt(dir, name, &st); err != nil || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 ||
			o.looks().owner(path.Join(dir.Name(), name), st.Uid) != 0 {
			return nil
		}
	}
	mode, err := state.Opened(dir, o.StateDir).ToRewrite().LoadMode()
	if err != nil || mode.NodeID != node {
		return nil
	}
	return &mode
}

// ranAsRoots says whether the node last came up on a kernel interface by such a
// record, and what says so, for an install that gives root what is in the directory.
func (o Options) ranAsRoots(ctx context.Context, node string) (ran bool, evidence string) {
	d := o.daemonsAccount(ctx)
	evidence = fmt.Sprintf("its state directory is %s's, as a node in userspace mode has it", accountNamed(d.name))
	dir, err := os.OpenFile(o.StateDir, os.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW, 0)
	if err != nil {
		return false, evidence
	}
	defer dir.Close()
	var st unix.Stat_t
	if fstat(dir, &st) != nil || o.looks().owner(dir.Name(), st.Uid) != 0 {
		return false, evidence
	}
	if o.rootsMode(dir, node) == nil {
		return false, fmt.Sprintf("something in its state directory is %s's, and there is no record of root's of how it ran", accountNamed(d.name))
	}
	return state.Opened(dir, o.StateDir).ToRewrite().RanOnInterface()
}

// trust sets what has to be confirmed of an enrollment that is on offer. One out
// of the environment, or out of a directory that is not the service user's,
// vouches for the address in it. Any other is checked as what is kept is.
func (o Options) trust(d *daemonsAccount, c *whatIsKept, staged *staging, dir *os.File, users bool) error {
	offer := &staged.offer
	theirs := false // Out of the environment it has no directory.
	var err error
	if offer.inPlace() {
		theirs, err = o.usersEnrollment(d, dir, users)
	} else if offer.dir != nil {
		var st unix.Stat_t
		if err = fstat(offer.dir, &st); err == nil {
			theirs, err = d.isUser(o.looks().owner(offer.dir.Name(), st.Uid))
		}
	}
	if err != nil || !theirs {
		return err
	}
	if offer.enrollment, err = enroll.KeptEnrollment(offer.enrollment); err != nil {
		return &unfitError{what: "the enrollment", dir: offer.origin, why: err}
	}
	c.head = &UnconfirmedHeadError{HeadURL: offer.enrollment.HeadURL}
	return nil
}

// usersEnrollment says whether the enrollment in the open state directory is, or
// may be, one the service user put there. users is as in readKept.
func (o Options) usersEnrollment(d *daemonsAccount, dir *os.File, users bool) (bool, error) {
	if users {
		return true, nil
	}
	var st unix.Stat_t
	if err := lookAt(dir, "enrollment.json", &st); err != nil {
		return true, err
	}
	return o.looks().owner(path.Join(dir.Name(), "enrollment.json"), st.Uid) != 0, nil
}

// engine is the engine's state file as root's daemon starts on it, from the one
// in the open state directory dir (enroll.KeptEngineState).
func (o Options) engine(dir *os.File, node *state.Node, enrollment *state.Enrollment) ([]byte, error) {
	var raw []byte
	in, err := openToLook(dir, state.TSNetDir, unix.O_DIRECTORY)
	if err == nil {
		raw, err = state.ReadIn(in, tsnode.EngineStateFile, tsnode.MaxEngineState)
		in.Close()
	}
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	return enroll.KeptEngineState(raw, o.StateDir, node, enrollment)
}

// anew has everything of the client's in the directory, which is root's by now,
// be a file root made, or gone (treatments). One that is ended part of the way is
// finished by the next install, which reads what is there as this one did.
func (t *taking) anew() error {
	c, own, now := t.keeps, state.Opened(t.dir, t.g.top).ToRewrite(), t.o.Now()
	t.g.so.given = true
	// write has name be a new file where there is something to write.
	write := func(name string, some bool, write func() error) error {
		if !some {
			return t.remove(name)
		}
		return write()
	}

	if err := inheritsNothing(t.dir); err != nil {
		return err
	}
	if err := write(state.TSNetDir, c.engine != nil, t.engine); err != nil {
		return err
	}
	if err := write("claims.json", c.claimed, func() error { return own.ClaimsAnew(c.node.NodeID, c.claims) }); err != nil {
		return err
	}
	if err := write("mode.json", c.node != nil, func() error {
		if c.mode != nil {
			return own.ModeAnew(*c.mode)
		}
		return own.ModeAnew(state.Mode{NodeID: c.node.NodeID, At: now, Changed: now})
	}); err != nil {
		return err
	}
	if err := write("status.json", c.update != nil, func() error { return own.UpdateAnew(*c.update) }); err != nil {
		return err
	}
	for _, name := range state.Names() {
		var err error
		switch treatments[name] {
		case removed:
			err = t.remove(name)
		case unsaid:
			// A command of root's may hold root's own.
			theirs := t.from
			if !theirs {
				theirs, err = t.g.usersBelow(t.dir, name)
			}
			if err == nil && theirs {
				err = removeIn(t.dir, name)
			}
		}
		if err != nil {
			return err
		}
	}
	if err := t.spare(true); err != nil {
		return err
	}
	if c.ranOut {
		if err := removeIn(t.dir, "enrollment.json"); err != nil {
			return err
		}
		fmt.Fprintf(t.g.out, "removed an enrollment that had run out from %s\n", terminal.Text(t.g.top))
	} else if !c.staged {
		if err := write("enrollment.json", c.enrollment != nil, func() error { return own.EnrollmentAnew(*c.enrollment) }); err != nil {
			return err
		}
	}
	if err := write("node.json", c.node != nil, func() error { return own.NodeAnew(*c.node) }); err != nil {
		return err
	}
	if c.node != nil {
		fmt.Fprintf(t.g.out, "kept node %s in %s, on %s\n", terminal.Text(c.node.NodeID), t.g.top, terminal.Text(c.node.HeadURL))
	}
	if len(t.had) != 0 {
		slices.Sort(t.had)
		fmt.Fprintf(t.g.out, "dropped what this program had kept there: %s\n", strings.Join(t.had, ", "))
	}
	return nil
}

// remove removes one of the client's own names, where something is by it.
func (t *taking) remove(name string) error {
	var st unix.Stat_t
	err := lookAt(t.dir, name, &st)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err == nil {
		err = removeIn(t.dir, name)
	}
	if err == nil {
		t.had = append(t.had, name)
	}
	return err
}

// removeIn is state.RemoveIn, and says what to do where it could not.
func removeIn(in *os.File, name string) error {
	if err := state.RemoveIn(in, name); err != nil {
		return fmt.Errorf("%w. Remove what is left of it by hand", err)
	}
	return nil
}

// dropsKeys removes the engine's directory where nothing of it is kept, and says
// whether there was one. It is done before an enrollment is staged: an install
// that finds one staged takes the keys beside it for those of a join with it.
func (t *taking) dropsKeys() (dropped bool, err error) {
	if t == nil || t.keeps == nil || t.keeps.engine != nil {
		return false, nil
	}
	had := len(t.had)
	err = t.remove(state.TSNetDir)
	return err != nil || len(t.had) != had, err
}

// engine has the engine's directory be root's alone, with its state file in it,
// written anew, and nothing else.
func (t *taking) engine() error {
	in, err := openToLook(t.dir, state.TSNetDir, unix.O_DIRECTORY)
	if err != nil {
		return err
	}
	defer in.Close()
	changes, err := t.g.changes(in)
	if err == nil && changes {
		err = t.g.give(in)
	}
	if err == nil {
		err = in.Chmod(0o700)
	}
	if err == nil {
		err = t.g.l.access(in, in.Name())
	}
	if err == nil {
		err = inheritsNothing(in)
	}
	if err != nil {
		return err
	}
	if err := state.WriteAnew(in, tsnode.EngineStateFile, t.keeps.engine, 0o600); err != nil {
		return err
	}
	names, err := namesInside(in)
	if err != nil {
		return err
	}
	for _, name := range names {
		if name != tsnode.EngineStateFile {
			if err := removeIn(in, name); err != nil {
				return err
			}
		}
	}
	return in.Sync()
}

// spare removes what the daemon does not open and the service user had there:
// files it had not finished writing, and its login, which is not root's to act
// as. Of a directory that changes hands (all) every unfinished file goes. What is
// a third account's is left, and said. PrepareDirectories removes nothing.
func (t *taking) spare(all bool) error {
	listed, err := namesInside(t.dir)
	if err != nil {
		return err
	}
	slices.Sort(listed)
	for _, name := range listed {
		login := name == state.LoginDir
		if !login && !state.Unfinished(name) {
			continue
		}
		theirs, err := t.g.usersBelow(t.dir, name)
		if err != nil {
			return err
		}
		if !theirs && (login || !all) {
			if err := t.g.these(t.dir, []toBeGiven{{name, true}}); err != nil {
				return err
			}
			continue
		}
		if t.o.prepares {
			fmt.Fprintf(t.g.out, "left %s to the install, which removes it: it is %s's\n",
				terminal.Text(path.Join(t.g.top, name)), accountNamed(t.g.d.name))
			continue
		}
		if err := removeIn(t.dir, name); err != nil {
			return err
		}
		t.g.so.given = true
		if login {
			fmt.Fprintf(t.g.out, "removed the login in %s, which was %s's: log in again as root\n",
				terminal.Text(path.Join(t.g.top, name)), accountNamed(t.g.d.name))
		}
	}
	return nil
}

// usersBelow says whether what is by name in the open directory in, or anything
// below it, is the service user's.
func (g giving) usersBelow(in *os.File, name string) (bool, error) {
	var st unix.Stat_t
	if err := lookAt(in, name, &st); err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			err = nil
		}
		return false, err
	}
	if uid := g.l.owner(path.Join(in.Name(), name), st.Uid); uid != 0 {
		if theirs, err := g.d.isUser(uid); err != nil || theirs {
			return theirs, err
		}
	}
	if st.Mode&unix.S_IFMT != unix.S_IFDIR {
		return false, nil
	}
	dir, err := openToLook(in, name, unix.O_DIRECTORY)
	if errors.Is(err, fs.ErrNotExist) {
		return false, nil // Gone since.
	}
	if err != nil {
		return false, err
	}
	defer dir.Close()
	names, err := namesInside(dir)
	if err != nil {
		return false, err
	}
	for _, name := range names {
		if theirs, err := g.usersBelow(dir, name); err != nil || theirs {
			return theirs, err
		}
	}
	return false, nil
}

// startRefuses is what root's daemon would refuse the directory for at its start
// (state.CheckRootsStart), as an install says it.
type startRefuses struct{ error }

func (e *startRefuses) Is(target error) bool { return target == ErrUntrustedDirectory }
func (e *startRefuses) Unwrap() error        { return e.error }

// starts is nil where root's daemon starts on the state directory.
func (o Options) starts() error {
	if err := state.CheckRootsStart(o.StateDir, InstallGivesRoot(o.Product, o.StateDir)); err != nil {
		return &startRefuses{err}
	}
	return nil
}

// usersThing says whether something the daemon opens in the open state directory,
// or the directory itself, is the service user's to be given to root.
func (l *rootsLook) usersThing(dir *os.File) (bool, error) {
	o := Options{look: l, Interface: true}
	at, err := state.FirstOpened(dir, append(state.Names(), state.TSNetDir), func(path string, st *unix.Stat_t) (bool, error) {
		return o.isOthers(path, st), nil
	})
	return at != "", err
}
