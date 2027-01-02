package supervise

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"os/user"
	"path"
	"path/filepath"
	"slices"
	"strconv"
	"syscall"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
)

// PrepareDirectories makes the daemon's state and log directories and gives
// them to the account the daemon runs as, as Install does and by the same
// code. See the public package for what it promises.
func PrepareDirectories(ctx context.Context, opts Options, runner Runner) error {
	opts = opts.withDefaults()
	opts.prepares = true
	if err := stateDirNoLink(opts.StateDir); err != nil {
		return err
	}
	if err := stateDirNotByProc(opts); err != nil {
		return err
	}
	p, err := platformFor(opts)
	if err != nil {
		return err
	}
	if err := opts.directories(ctx, p, nil); err != nil {
		return err
	}
	// The directory goes from one account to another with no daemon running on
	// it, which is an install's to see to.
	c, err := opts.change(ctx, p, "", "")
	if err != nil {
		return err
	}
	line, letGo, err := opts.leftToTheInstall(c)
	if err != nil {
		return err
	}
	defer letGo()
	if line != "" {
		io.WriteString(opts.Out, line)
		return opts.makeLogDir(ctx, p)
	}
	return opts.makeDirectories(ctx, runner, p, true)
}

// leftToTheInstall is what PrepareDirectories says of a directory that it
// leaves to an install to give, and "" for one that it gives.
//
// It leaves one that root is to have, and for the service user one that root's
// daemon has run on, or runs on now: a daemon that has only just started holds
// the directory and has written nothing in it. A directory that root made for
// the service user, with an enrollment in it or nothing, it gives, and so it
// does what root wrote beside the state of that account's own daemon.
//
// A directory of root's that it gives is held until letGo, so that root's daemon
// does not start on it in between.
func (o Options) leftToTheInstall(c change) (line string, letGo func(), err error) {
	letGo = func() {}
	if !c.gives {
		return "", letGo, nil
	}
	info, err := os.Lstat(o.StateDir)
	if err != nil {
		return "", letGo, fmt.Errorf("supervise: reading %s: %w", o.StateDir, err)
	}
	top := true
	if st, ok := info.Sys().(*syscall.Stat_t); ok {
		top = (o.looks().owner(o.StateDir, st.Uid) == 0) != o.Interface
	}
	held := ""
	if !o.Interface && c.from != rootsName {
		if !top {
			return "", letGo, nil
		}
		switch _, free, err := state.OccupyNamed(o.StateDir); {
		case err == nil:
			return "", free, nil
		case !errors.Is(err, state.ErrBusy):
			return "", letGo, fmt.Errorf("supervise: taking the state directory before it is given: %w", err)
		}
		held = ", a program has its lock"
	}
	whose, from := "what is in it is in part", rootsName
	if top {
		whose = "it is"
	}
	if o.Interface {
		from = o.Product.Resolve().ServiceUser
	}
	return fmt.Sprintf("left %s to the install: %s %s's%s, and is given to %s with the daemon stopped\n",
		terminal.Text(o.StateDir), whose, accountNamed(from), held, c.account()), letGo, nil
}

// makeDirectories makes the directories that are missing, the state directory
// where makeState says so, and gives them to the account the daemon runs as.
func (o Options) makeDirectories(ctx context.Context, runner Runner, p platform, makeState bool) error {
	if err := o.makeStateDir(ctx, runner, p, makeState); err != nil {
		return err
	}
	if _, err := o.handOver(ctx, runner, p, nil); err != nil {
		return err
	}
	return o.makeLogDir(ctx, p)
}

// makeStateDir makes the account the daemon runs as, where there is none, and
// the state directory where makeState says so, and gives nothing.
//
// The account is first: a machine that cannot make it is left as it was.
func (o Options) makeStateDir(ctx context.Context, runner Runner, p platform, makeState bool) error {
	if p.needsServiceUser && !o.Interface {
		if err := ensureServiceUser(ctx, o, runner); err != nil {
			return err
		}
	}
	if makeState {
		if err := mkStateDir(o.StateDir); err != nil {
			return fmt.Errorf("supervise: creating %s: %w", o.StateDir, err)
		}
	}
	return nil
}

// mkStateDir makes the state directory where there is none, and the directories
// above it that are missing. Each that it makes has mode 0711 whatever the umask,
// so that the daemon's account gets to the state directory, and status.json in it
// can be opened by its name and nothing in it listed. One that is there keeps the
// mode it has.
func mkStateDir(dir string) error {
	if _, err := os.Stat(dir); !errors.Is(err, fs.ErrNotExist) {
		return os.MkdirAll(dir, 0o711) // There, or why it cannot be.
	}
	if err := mkStateDir(filepath.Dir(dir)); err != nil {
		return err
	}
	switch err := os.Mkdir(dir, 0o711); {
	case errors.Is(err, fs.ErrExist):
		return os.MkdirAll(dir, 0o711) // Made by another since.
	case err != nil:
		return err
	}
	// By no link: whoever can write above may have put one there since. No test
	// holds this, since none comes between the two calls.
	made, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW, 0)
	if err != nil {
		return err
	}
	defer made.Close()
	return made.Chmod(0o711)
}

// daemonsAccount is who the daemon on Linux runs as, and the service user's
// account, which is asked for once and only when something is not root's.
type daemonsAccount struct {
	// root says the daemon runs as root.
	root bool
	// name is the service user's.
	name   string
	lookup func() (uid, gid int, err error)

	asked    bool
	uid, gid int
	// err is why there is no uid: the account is not there, or could not be
	// looked up.
	err error
}

func (o Options) daemonsAccount(ctx context.Context) *daemonsAccount {
	d := &daemonsAccount{root: o.Interface, name: o.Product.Resolve().ServiceUser}
	d.lookup = func() (int, int, error) {
		if o.Account != nil {
			return o.Account(ctx, d.name)
		}
		return accountOf(ctx, d.name)
	}
	return d
}

// ids is the service user's uid and gid.
func (d *daemonsAccount) ids() (uid, gid int, err error) {
	if !d.asked {
		d.asked = true
		d.uid, d.gid, d.err = d.lookup()
	}
	return d.uid, d.gid, d.err
}

// isUser reports whether uid is the service user's. Where there is no such
// account it is not. Where that could not be told, it is an error.
func (d *daemonsAccount) isUser(uid uint32) (bool, error) {
	is, _, err := d.ids()
	var unknown user.UnknownUserError
	switch {
	case errors.As(err, &unknown):
		return false, nil
	case err != nil:
		return false, fmt.Errorf("looking up the %s service user: %w", d.name, err)
	}
	return uint32(is) == uid, nil
}

// whose sorts an owner: root, the service user, or neither, which is an error
// of the path at.
func (d *daemonsAccount) whose(at string, uid uint32, remedy string) (root bool, err error) {
	if uid == 0 {
		return true, nil
	}
	is, err := d.isUser(uid)
	if err != nil {
		return false, err
	}
	if !is {
		return false, &notRoots{at, fmt.Sprintf("it is owned by uid %d, which is neither root nor %s%s", uid, d.name, remedy)}
	}
	return false, nil
}

// copyIt is what to do with a state directory of a third account. A copy made
// by root is root's, whatever is in it, so it is for a directory that is
// trusted.
const copyIt = ". If you trust what it holds, have root copy it into a new directory (cp -R) and use that one"

// thirdsInRoots is what to do with a third account's thing in a directory that root's
// daemon is to run on.
const thirdsInRoots = ". Remove it, or make it root's if you know what it holds"

// says is what the refusal of a state directory on Linux begins with.
func (d *daemonsAccount) says() string {
	if d.root {
		return "supervise: the daemon this installs runs as root, and its state directory must be one only root can change"
	}
	return fmt.Sprintf("supervise: the daemon this installs runs as %s, and its state directory must be that account's already, or one only root can change", d.name)
}

// untrustedState is a state directory on Linux that is refused. It is
// ErrUntrustedDirectory, in the words of the daemon that would run on it.
type untrustedState struct {
	says string
	not  *notRoots
}

func (e *untrustedState) Error() string { return e.says + ": " + e.not.Error() }

// Is says of an identity with a second name what reading it would say too
// (state.ErrNodeNotAFile).
func (e *untrustedState) Is(target error) bool {
	return target == ErrUntrustedDirectory || (target == state.ErrNodeNotAFile && e.not.why == secondName && path.Base(e.not.path) == "node.json")
}

func (e *untrustedState) Unwrap() error { return e.not }

// stateDirectory holds the state directory on Linux to the rule of the daemon
// that will run on it, and changes nothing. held is the directory where the
// install has it open, and is nil where it does not.
//
// Root gives the directory to the daemon's account, with what is this program's
// in it (handOver), so it has to be one that is that account's to have:
//
//   - for a daemon that is root, every directory above it is root's and
//     writable by nobody else, as on macOS, and the directory is missing, or
//     is root's or the service user's and writable by nobody else. What the
//     daemon opens in it is root's or the service user's too. Where any of it is
//     the service user's, what the install reads or gives there is as rootsNames
//     says, and where none is, the daemon starts on it (starts);
//   - for a daemon that is the service user, the directory is that account's
//     already, wherever it is, or it passes as it does for root's daemon.
//     What the daemon opens in it is root's or that account's.
//
// The service user could have given a file another name, or another file a name
// in its directory. So a file that has a second name is refused where its owner
// would change. Root's daemon runs on no file of that account's (treatments).
func (o Options) stateDirectory(ctx context.Context, held *os.File) error {
	l, d := o.looks(), o.daemonsAccount(ctx)
	dir, err := l.daemonsDir(o.StateDir, d, held)
	if err == nil && dir != nil {
		defer dir.Close()
		if !d.root {
			return d.sorted(l.usersNames(dir, d))
		}
		var gives bool
		if gives, err = l.usersThing(dir); err == nil {
			err = l.rootsNames(dir, d, gives, o.readsEnrollment(dir))
		}
		if err == nil && !gives {
			return o.starts()
		}
	}
	return d.sorted(err)
}

// sorted is what a look at the state directory ended with, as the caller is
// told of it.
func (d *daemonsAccount) sorted(err error) error {
	if not, is := err.(*notRoots); is {
		return &untrustedState{d.says(), not}
	}
	if err != nil {
		return fmt.Errorf("%w: %w", ErrDirectoryUnread, err)
	}
	return nil
}

// daemonsDir opens the state directory at name once it has passed, and answers
// nil where there is none yet. A directory that is held is the one it answers,
// or else an error: what was looked at and what is given are one directory.
func (l *rootsLook) daemonsDir(name string, d *daemonsAccount, held *os.File) (*os.File, error) {
	if !filepath.IsAbs(name) {
		return nil, fmt.Errorf("%q is not an absolute path", name)
	}
	var st unix.Stat_t
	if !d.root {
		// The account's own already: it can do with it as it likes, and what
		// is above it says nothing more of it.
		if dir, is, err := l.usersOwn(name, d); err != nil {
			return nil, err
		} else if is {
			return theHeld(dir, held)
		}
	}
	above := filepath.Dir(name)
	in, there, err := l.walk(above)
	if err != nil {
		return nil, err
	}
	defer in.Close()
	if err := leadsTo(above, in, there); err != nil || !there {
		return nil, err
	}
	base := filepath.Base(name)
	if err := lookAt(in, base, &st); errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	} else if err != nil {
		return nil, err
	}
	at := path.Join(in.Name(), base)
	if st.Mode&unix.S_IFMT != unix.S_IFDIR {
		return nil, &os.PathError{Op: "open", Path: at, Err: unix.ENOTDIR}
	}
	if _, err := d.whose(at, l.owner(at, st.Uid), copyIt); err != nil {
		return nil, err
	}
	if err := writableByOthers(at, &st); err != nil {
		return nil, err
	}
	dir, err := openToLook(in, base, unix.O_DIRECTORY)
	if err != nil {
		return nil, err
	}
	if err := l.access(dir, at); err != nil {
		dir.Close()
		return nil, err
	}
	return theHeld(dir, held)
}

// usersOwn opens the directory at name where it is the service user's. Whose it
// is can be told of one that may not be opened.
func (l *rootsLook) usersOwn(name string, d *daemonsAccount) (dir *os.File, is bool, err error) {
	info, err := os.Lstat(name)
	if err != nil || !info.IsDir() {
		return nil, false, nil // For the walk to say.
	}
	uid := l.owner(name, info.Sys().(*syscall.Stat_t).Uid)
	if uid == 0 {
		return nil, false, nil
	}
	if is, err := d.isUser(uid); err != nil || !is {
		return nil, false, err
	}
	dir, err = os.OpenFile(name, os.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil, false, err
	}
	var st unix.Stat_t
	if err = fstat(dir, &st); err == nil {
		if is, err = d.isUser(l.owner(name, st.Uid)); err == nil && is {
			return dir, true, nil
		}
	}
	dir.Close()
	return nil, false, err
}

// theHeld answers dir where it is the directory that is held, or where none is.
// It closes the one it does not answer.
func theHeld(dir, held *os.File) (*os.File, error) {
	if held == nil {
		return dir, nil
	}
	is, err := dir.Stat()
	if err == nil {
		var want os.FileInfo
		if want, err = held.Stat(); err == nil && !os.SameFile(is, want) {
			err = fmt.Errorf("%s: %w", dir.Name(), state.ErrReplaced)
		}
	}
	if err != nil {
		dir.Close()
		return nil, err
	}
	return dir, nil
}

func fstat(f *os.File, st *unix.Stat_t) error {
	for {
		switch err := unix.Fstat(int(f.Fd()), st); err {
		case nil:
			return nil
		case unix.EINTR:
		default:
			return &os.PathError{Op: "stat", Path: f.Name(), Err: err}
		}
	}
}

// usersNames looks at what the daemon opens in the state directory of a daemon
// that runs as the service user: the names the state store uses, and everything
// under the engine's directory.
func (l *rootsLook) usersNames(dir *os.File, d *daemonsAccount) error {
	var all []error
	for _, name := range append(state.Names(), state.TSNetDir) {
		all = append(all, l.each(dir, name, name == state.TSNetDir, func(at string, st *unix.Stat_t) error {
			if st.Mode&unix.S_IFMT == unix.S_IFLNK {
				// Followed by the service user, and never by root here.
				return nil
			}
			roots, err := d.whose(at, l.owner(at, st.Uid), "")
			if err == nil && roots && st.Mode&unix.S_IFMT != unix.S_IFDIR && st.Nlink > 1 {
				err = &notRoots{at, secondName}
			}
			return err
		}))
	}
	return worst(all...)
}

// rootsNames looks at the same of a daemon that runs as root. Each has to be
// root's or the service user's. Where the directory comes from the service user
// (gives), each has to be besides what the install does with it asks for
// (treatments): a file it reads is a plain file, or is missing, and so is the lock
// file, which has no other name. What it removes may be anything, and so may an
// enrollment that it does not read (readsEnrollment). Where nothing of it is the
// service user's the daemon's own start says the rest (starts).
func (l *rootsLook) rootsNames(dir *os.File, d *daemonsAccount, gives, enrollment bool) error {
	var all []error
	for _, name := range append(state.Names(), state.TSNetDir) {
		engines := name == state.TSNetDir
		all = append(all, l.each(dir, name, engines, func(at string, st *unix.Stat_t) error {
			if _, err := d.whose(at, l.owner(at, st.Uid), thirdsInRoots); err != nil {
				return err
			}
			does := treatments[name]
			if name == "enrollment.json" && !enrollment {
				does = removed
			}
			if top := at == path.Join(dir.Name(), name); !top || !gives || does != writtenAnew && does != madeAnew {
				return nil
			}
			kind, wants := uint32(unix.S_IFREG), "file"
			if engines {
				kind, wants = unix.S_IFDIR, "directory"
			}
			switch is := uint32(st.Mode & unix.S_IFMT); {
			case is == unix.S_IFLNK:
				return &notRoots{at, fmt.Sprintf("it is a symbolic link, where there has to be a %s or nothing. Put the %s itself there", wants, wants)}
			case is != kind && engines:
				return &notRoots{at, "it is not a directory, where there has to be one or nothing"}
			case is != kind:
				return &notRoots{at, "it is not a regular file, where there has to be one or nothing"}
			case does == madeAnew && st.Nlink > 1:
				return &notRoots{at, secondName + ". Remove it with no program running on the directory: each makes its own"}
			}
			return writableByOthers(at, st)
		}))
	}
	return worst(all...)
}

// readsEnrollment says whether an install to root reads the enrollment in the open
// state directory dir. Beside an identity none is kept, and what is by its name is
// removed whatever it is, but for an install that was told to replace the identity.
func (o Options) readsEnrollment(dir *os.File) bool {
	if o.ReplaceIdentity {
		return true
	}
	_, err := state.Opened(dir, dir.Name()).ToRewrite().LoadNodeInPlace()
	// One that is leased is waited for later (unleased), and is there.
	return err != nil && !errors.Is(err, unix.EAGAIN)
}

// each asks is of what is by name in the open directory in, and where below says
// so, of everything below it. What is missing is asked nothing.
func (l *rootsLook) each(in *os.File, name string, below bool, is func(at string, st *unix.Stat_t) error) error {
	var st unix.Stat_t
	switch err := lookAt(in, name, &st); {
	case errors.Is(err, fs.ErrNotExist):
		return nil
	case err != nil:
		return err
	}
	if err := is(path.Join(in.Name(), name), &st); err != nil || !below || st.Mode&unix.S_IFMT != unix.S_IFDIR {
		return err
	}
	dir, err := openToLook(in, name, unix.O_DIRECTORY)
	if errors.Is(err, fs.ErrNotExist) {
		return nil // Gone since, which is missing.
	}
	if err != nil {
		return err
	}
	defer dir.Close()
	names, err := namesInside(dir)
	if err != nil {
		return err
	}
	var all []error
	for _, name := range names {
		all = append(all, l.each(dir, name, true, is))
	}
	return worst(all...)
}

// namesInside is what an open directory holds, and nothing where it is gone.
func namesInside(dir *os.File) ([]string, error) {
	names, err := dir.Readdirnames(-1)
	if errors.Is(err, fs.ErrNotExist) {
		err = nil
	}
	return names, err
}

// handOver gives the state directory, and what is this program's in it
// (giving.clients), to the service user from root. To root it gives the directory,
// and what is this program's there is made anew or removed (taking.anew). Any other
// name in the directory is another program's: nothing by it is looked at, opened,
// changed or spoken of.
//
// Of what is given, what is a third account's is left, and so are links,
// devices, and a file with a second name. Each that is not the daemon's
// account's already is said on Out (giving.left). It is held to the rule again
// as it goes (stateDirectory), and everything is changed by way of what was
// opened, so a name that has come to lead elsewhere changes nothing there.
//
// An install that gives anything the daemon opens does it once, with the daemon
// stopped and the directory held: to the service user by this, and to root in
// two parts (take, finish). One that gives nothing of that has this give what
// else is the client's own. On macOS there is nobody to give it to: the daemon
// is root, and the directories were held to being root's.
//
// given says whether anything had been given by the time of the error.
func (o Options) handOver(ctx context.Context, runner Runner, p platform, held *os.File) (given bool, err error) {
	if !p.needsServiceUser {
		return false, nil
	}
	if o.Interface {
		// Of a directory that changes hands root takes what an install has read,
		// with the daemon stopped (stagedRun.take).
		t, err := o.take(ctx, runner, held, nil)
		if err != nil || t == nil {
			return false, err
		}
		defer t.close()
		err = t.finish()
		return t.g.so.given, err
	}
	g, dir, err := o.toGive(ctx, runner, held)
	if err != nil || dir == nil {
		return false, err
	}
	defer dir.Close()
	err = g.toTheUser(dir)
	g.leftMore()
	return g.so.given, g.failed(err)
}

// toGive opens the state directory to give it, and answers a nil directory
// where there is none.
func (o Options) toGive(ctx context.Context, runner Runner, held *os.File) (giving, *os.File, error) {
	l, d := o.looks(), o.daemonsAccount(ctx)
	g := giving{l: l, d: d, to: d.name, out: o.Out, so: &soFar{}}
	if d.root {
		g.to = "root"
	}
	if err := ctx.Err(); err != nil {
		return g, nil, g.failed(err)
	}
	if !d.root {
		var err error
		if g.uid, g.gid, err = d.ids(); err != nil {
			return g, nil, g.failed(fmt.Errorf("looking up the %s service user: %w", d.name, err))
		}
	}
	// By its name it may have become a link since it was looked at, which the
	// daemon would not start on. One that is held is given whatever its name
	// leads to, and the name is looked at after.
	if held == nil && isLink(o.StateDir) {
		return g, nil, g.failed(fmt.Errorf("%s: %w", o.StateDir, state.ErrLinkedDir))
	}
	dir, err := l.daemonsDir(o.StateDir, d, held)
	if err != nil {
		return g, nil, g.failed(d.sorted(err))
	}
	if dir != nil {
		g.top = dir.Name()
	}
	if dir != nil && o.handing != nil {
		if err := o.handing(ctx, runner, g.to, o.StateDir); err != nil {
			dir.Close()
			return g, nil, g.failed(err)
		}
	}
	return g, dir, nil
}

// failed says of an error what was being done, and nil of none.
func (g giving) failed(err error) error {
	if err == nil {
		return nil
	}
	giving := fmt.Sprintf("giving %s its directories", g.d.name)
	if g.d.root {
		giving = "giving root the interface daemon's directories"
	}
	return fmt.Errorf("supervise: %s: %w", giving, g.d.sortedGiving(err))
}

// taking is a state directory that is root's by now, with what is in it still
// to be made anew.
type taking struct {
	o   Options
	g   giving
	dir *os.File
	// gives says that something the daemon opens there was the service user's, and
	// keeps is then what the install keeps of it, once it is read (readKept).
	gives bool
	keeps *whatIsKept
	// from says the directory was the service user's until it was taken.
	from bool
	// lock is the directory's lock file, open, where it is the service user's again
	// with the directory (back).
	lock *os.File
	// had is what was removed by the client's own names.
	had []string
}

// take has root take the state directory and nothing in it, and looks at it
// again. From there on the service user can put nothing else in the place of
// what is looked at. Nil is a directory that is not there.
//
// The lock file goes first. In root's directory one that is the service user's
// is refused (state.LockFileError), and an install that is run again asks for
// the lock before anything: stopped between the two, this one would leave a
// directory that no install takes.
//
// Once the directory is root's, and before anything else in it is written, anew makes
// the lock file a new one (state.Store.LockAnew): the service user may have the old
// one open. It is nil where the directory is not held with the service stopped, and
// then the lock file stays as it is, which a daemon may hold.
//
// An error leaves the directory whose it was, or says that it does not
// (notGivenBack).
func (o Options) take(ctx context.Context, runner Runner, held *os.File, anew func() error) (*taking, error) {
	g, dir, err := o.toGive(ctx, runner, held)
	if err != nil || dir == nil {
		return nil, err
	}
	t := &taking{o: o, g: g, dir: dir}
	if t.gives, err = g.l.usersThing(dir); err == nil {
		t.from, err = g.changes(dir)
	}
	if err == nil && t.from {
		if t.lock, err = g.lockFile(dir); err == nil && t.lock != nil {
			if err = g.give(t.lock); err != nil {
				t.lock.Close()
				t.lock = nil // And so is this.
			}
		}
		if err == nil {
			err = g.give(dir)
		}
		if err != nil {
			t.from = false // It is the service user's still.
		}
	}
	if err == nil {
		err = t.looksAgain()
	}
	if err == nil && anew != nil {
		err = t.locksAnew(anew)
	}
	if err != nil {
		if undone := t.back(); undone != nil {
			err = fmt.Errorf("%w. %w", g.d.sortedGiving(err), undone)
		}
		t.close()
		return nil, g.failed(err)
	}
	return t, nil
}

// locksAnew has anew make the lock file, and has that one go back with the directory
// where it goes back. The new one may have the name where anew fails too.
func (t *taking) locksAnew(anew func() error) error {
	err := anew()
	if !t.from {
		return err
	}
	lock, unopened := openToGive(t.dir, state.LockFile)
	if unopened != nil {
		return errors.Join(err, unopened)
	}
	if t.lock != nil {
		t.lock.Close()
	}
	t.lock = lock
	return err
}

// back gives the directory back to the service user where it was that
// account's, so that the next look is told whose it was and asks the same of
// what is in it. The lock file says no more that it decides there (state.Unmark).
func (t *taking) back() error {
	back := t.g
	back.uid, back.gid = t.g.d.uid, t.g.d.gid
	if t.from {
		err := state.Unmark(t.dir)
		if err == nil {
			err = back.give(t.dir)
		}
		if err != nil {
			return &notGivenBack{err}
		}
	}
	if t.lock != nil {
		if err := back.give(t.lock); err != nil {
			return &notGivenBack{err}
		}
	}
	return nil
}

// notGivenBack is a directory that stays root's.
type notGivenBack struct{ err error }

func (e *notGivenBack) Error() string {
	return fmt.Sprintf("The directory is root's by now, and could not be given back: %v", e.err)
}

func (e *notGivenBack) Unwrap() error { return e.err }

// finish has what is this program's in the directory be root's: written anew
// where the directory changes hands (anew), and as it was where it does not.
// Where it cannot, the directory goes back. Root's daemon starts on it then, or
// it is an error.
func (t *taking) finish() error {
	var err error
	switch {
	case !t.gives:
		err = t.spare(false)
	case t.keeps == nil:
		// It has come to be since the install looked, and nothing was read.
		if err = t.o.starts(); err == nil {
			err = errors.New("something in it was another account's as it was looked at, and is root's now")
		}
	default:
		err = t.anew()
	}
	if err == nil {
		err = t.o.starts()
	}
	t.g.leftMore()
	if err == nil {
		return nil
	}
	if undone := t.back(); undone != nil {
		return t.g.failed(fmt.Errorf("%w. %w", t.g.d.sortedGiving(err), undone))
	}
	return t.g.failed(t.g.partWay(err))
}

func (t *taking) close() {
	t.dir.Close()
	if t.lock != nil {
		t.lock.Close()
	}
}

// lockFile opens the lock file in the open state directory dir, where it is to
// be given. Nil is none, and anything else by that name is for what comes after.
func (g giving) lockFile(dir *os.File) (*os.File, error) {
	f, err := openToGive(dir, state.LockFile)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var st unix.Stat_t
	if err = fstat(f, &st); err == nil && st.Mode&unix.S_IFMT == unix.S_IFREG && st.Nlink == 1 {
		var changes bool
		if changes, err = g.given(g.l.owner(f.Name(), st.Uid)); err == nil && changes {
			return f, nil
		}
	}
	f.Close()
	return nil, err
}

// sortedGiving is sorted for what came up while the directory was given: a
// path that is refused is said as the look says it, and anything else is the
// system's own error.
func (d *daemonsAccount) sortedGiving(err error) error {
	if _, is := err.(*notRoots); is {
		return d.sorted(err)
	}
	return err
}

// giving is one handing over.
type giving struct {
	l *rootsLook
	d *daemonsAccount
	// top is the state directory, by the name it was opened by.
	top      string
	to       string
	uid, gid int
	out      io.Writer
	so       *soFar
}

// soFar is what a giving has come to.
type soFar struct {
	// given says that something was given.
	given bool
	// left is everything that was left, whether or not it was named on Out.
	left []leftThere
}

// leftThere is one thing that was not given: where it is, by its path from the
// state directory, and why.
type leftThere struct {
	path string
	why  whyLeft
	// uid is whose it is.
	uid uint32
	// dir says it is a directory. Nothing in it was given either.
	dir bool
}

type whyLeft int

const (
	thirdAccounts whyLeft = iota
	symbolicLink
	device
	otherName
)

func (l leftThere) says() string {
	switch l.why {
	case symbolicLink:
		return "it is a symbolic link"
	case device:
		return "it is a device"
	case otherName:
		return "it has another name as well"
	}
	if l.dir {
		return fmt.Sprintf("it is a directory owned by uid %d, and nothing in it was given either", l.uid)
	}
	return fmt.Sprintf("it is owned by uid %d", l.uid)
}

// toTheUser gives the service user the state directory: what is this program's
// in it first, and the directory last, so that until then that account can put
// nothing else in the place of what is looked at.
//
// But for the lock file, which goes after it: stopped between the two the other
// way about, this would leave one of the service user's in root's directory, and
// no install takes that (take). Before anything is given, that file says no more that
// it decides who runs the device (state.Unmark), which it does in root's directory
// alone.
func (g giving) toTheUser(dir *os.File) error {
	if err := g.l.usersNames(dir, g.d); err != nil {
		return err
	}
	lock, err := g.lockFile(dir)
	if err != nil {
		return err
	}
	if lock != nil {
		defer lock.Close()
	}
	changes, err := g.changes(dir)
	if err == nil && changes {
		err = state.Unmark(dir)
	}
	if err == nil {
		err = g.clients(dir, lock != nil)
	}
	if err == nil && changes {
		err = g.give(dir)
	}
	if err == nil && lock != nil {
		err = g.give(lock)
	}
	return g.partWay(err)
}

// partWay adds to an error that came up once something was given that it was,
// and what to do. A path that is refused is said as it is: an install that is
// run again refuses it too.
func (g giving) partWay(err error) error {
	if _, refused := err.(*notRoots); err == nil || refused || !g.so.given {
		return err
	}
	return fmt.Errorf("%w. Part of the directory may have been given by then: run install again", err)
}

// looksAgain holds the directory, which is root's by now, to what it was held
// to before. Where it was the service user's until then, its mode was that
// account's to change.
func (t *taking) looksAgain() error {
	var st unix.Stat_t
	if err := fstat(t.dir, &st); err != nil {
		return err
	}
	return worst(writableByOthers(t.dir.Name(), &st), t.g.l.access(t.dir, t.dir.Name()), t.g.l.rootsNames(t.dir, t.g.d, t.gives, t.o.readsEnrollment(t.dir)))
}

// changes reports whether what is open as f is given: it is root's or the
// service user's, and not yet the one's it goes to.
func (g giving) changes(f *os.File) (bool, error) {
	var st unix.Stat_t
	if err := fstat(f, &st); err != nil {
		return false, err
	}
	return g.given(g.l.owner(f.Name(), st.Uid))
}

func (g giving) given(uid uint32) (bool, error) {
	if uint32(g.uid) == uid {
		return false, nil
	}
	if uid == 0 {
		return true, nil
	}
	return g.d.isUser(uid)
}

func (g giving) give(f *os.File) error {
	give := giveOpen
	if g.l.give != nil {
		give = g.l.give
	}
	if err := give(f, g.uid, g.gid); err != nil {
		return err
	}
	g.so.given = true
	return nil
}

// toBeGiven is one name in the state directory that is given. Where below says
// so, everything under it is given with it.
type toBeGiven struct {
	name  string
	below bool
}

// clients gives what is this program's in the state directory, which is open as
// dir, but for the lock file where butTheLock says so.
func (g giving) clients(dir *os.File, butTheLock bool) error {
	// The names alone: one that is not this program's is not looked at.
	listed, err := namesInside(dir)
	if err != nil {
		return err
	}
	own := clientsOwn(listed)
	if butTheLock {
		own = slices.DeleteFunc(own, func(n toBeGiven) bool { return n.name == state.LockFile })
	}
	return g.these(dir, own)
}

// clientsOwn is what this program owns of a state directory: everything it ever
// makes there, whichever part of it does. listed is what the directory holds.
//
// It is more than what the daemon opens there, which is the store's names and
// the engine's directory, and is what is looked at (usersNames, rootsNames) and
// says whose the directory is (state.NotRoots). The rest is the command's login,
// and what was being written as a program stopped.
func clientsOwn(listed []string) []toBeGiven {
	own := []toBeGiven{{state.TSNetDir, true}, {state.LoginDir, true}}
	for _, name := range state.Names() {
		own = append(own, toBeGiven{name: name})
	}
	for _, name := range listed {
		if state.Unfinished(name) {
			own = append(own, toBeGiven{name: name})
		}
	}
	return own
}

// these gives what is by these names in the open directory dir, and nothing
// else in it. A name that is missing is skipped, and so is one that is gone by
// the time it is opened: a daemon may be running.
func (g giving) these(dir *os.File, names []toBeGiven) error {
	for _, n := range names {
		if err := g.entry(dir, n.name, n.below); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return err
		}
	}
	return nil
}

// below gives everything in the open directory dir.
func (g giving) below(dir *os.File) error {
	names, err := namesInside(dir)
	if err != nil {
		return err
	}
	all := make([]toBeGiven, len(names))
	for i, name := range names {
		all[i] = toBeGiven{name, true}
	}
	return g.these(dir, all)
}

// entry gives what is by name in the open directory in, and where below says
// so, what is under it.
func (g giving) entry(in *os.File, name string, below bool) error {
	var st unix.Stat_t
	if err := lookAt(in, name, &st); err != nil {
		return err
	}
	at := path.Join(in.Name(), name)
	if st.Mode&unix.S_IFMT == unix.S_IFDIR {
		return g.under(in, name, below)
	}
	if g.neverGiven(at, &st) {
		return nil
	}
	f, err := openToGive(in, name)
	if err != nil {
		return err
	}
	defer f.Close()
	// What was opened is what is asked about: another thing may have the name
	// since it was looked at.
	if err := fstat(f, &st); err != nil {
		return err
	}
	if st.Mode&unix.S_IFMT == unix.S_IFDIR {
		return g.under(in, name, below)
	}
	if g.neverGiven(at, &st) {
		return nil
	}
	uid := g.l.owner(at, st.Uid)
	changes, err := g.given(uid)
	switch {
	case err != nil:
		return err
	case !changes && uid != uint32(g.uid):
		g.left(at, leftThere{why: thirdAccounts, uid: uid})
		return nil
	case !changes:
		return nil
	case st.Nlink > 1:
		g.left(at, leftThere{why: otherName, uid: uid})
		return nil
	}
	return g.give(f)
}

// under gives the directory by name in the open directory in, and where below
// says so, what is in it. A third account's is left with what is in it.
func (g giving) under(in *os.File, name string, below bool) error {
	dir, err := openToLook(in, name, unix.O_DIRECTORY)
	if err != nil {
		return err
	}
	defer dir.Close()
	var st unix.Stat_t
	if err := fstat(dir, &st); err != nil {
		return err
	}
	uid := g.l.owner(dir.Name(), st.Uid)
	changes, err := g.given(uid)
	if err != nil {
		return err
	}
	if !changes && uid != uint32(g.uid) {
		g.left(dir.Name(), leftThere{why: thirdAccounts, uid: uid, dir: true})
		return nil
	}
	if below {
		if err := g.below(dir); err != nil {
			return err
		}
	}
	if changes {
		return g.give(dir)
	}
	return nil
}

// neverGiven reports whether st is of a thing that is given to nobody, a link
// or a device, and says that it is left where it is not the account's already.
func (g giving) neverGiven(at string, st *unix.Stat_t) bool {
	var why whyLeft
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFREG, unix.S_IFSOCK, unix.S_IFIFO:
		return false
	case unix.S_IFLNK:
		why = symbolicLink
	default:
		why = device
	}
	if uid := g.l.owner(at, st.Uid); uid != uint32(g.uid) {
		g.left(at, leftThere{why: why, uid: uid})
	}
	return true
}

// mostLeft is how many things that were left are named on Out. The service user
// can put any number of them in its directory.
const mostLeft = 20

// left keeps that what is at a path was not given, and says so of as many as are
// named (leftMore).
func (g giving) left(at string, l leftThere) {
	l.path, _ = filepath.Rel(g.top, at)
	g.so.left = append(g.so.left, l)
	if len(g.so.left) <= mostLeft {
		// Who named it may be anybody, so the name is made fit to print.
		fmt.Fprintf(g.out, "left %s as it is, and did not give it to %s: %s\n", terminal.Text(path.Join(g.top, l.path)), g.to, l.says())
	}
}

// leftMore says how many things were left and not named, where there are any.
func (g giving) leftMore() {
	if more := len(g.so.left) - mostLeft; more > 0 {
		fmt.Fprintf(g.out, "left the same way, and not named here: %d more\n", more)
	}
}

// makeLogDir makes the log directory where there is none, and gives the one it
// made to the service user, for a daemon that is that account. One that is
// there is left as it is, whoever's it is.
func (o Options) makeLogDir(ctx context.Context, p platform) error {
	creating := func(err error) error { return fmt.Errorf("supervise: creating %s: %w", o.LogDir, err) }
	if !p.needsServiceUser || o.Interface {
		if err := os.MkdirAll(o.LogDir, 0o755); err != nil {
			return creating(err)
		}
		return nil
	}
	l, d := o.looks(), o.daemonsAccount(ctx)
	failed := func(err error) error {
		return fmt.Errorf("supervise: giving %s its log directory: %w", d.name, err)
	}
	// Before anything is made: a directory that is there is left.
	uid, gid, err := d.ids()
	if err != nil {
		return failed(err)
	}
	above, base := filepath.Dir(o.LogDir), filepath.Base(o.LogDir)
	if err := os.MkdirAll(above, 0o755); err != nil {
		return creating(err)
	}
	in, err := os.Open(above)
	if err != nil {
		return creating(err)
	}
	defer in.Close()
	made := false
	switch err := unix.Mkdirat(int(in.Fd()), base, logDirMade); err {
	case nil:
		made = true
	case unix.EEXIST:
		// A directory, or a link to one.
		if err := os.MkdirAll(o.LogDir, 0o755); err != nil {
			return creating(err)
		}
	default:
		return creating(&os.PathError{Op: "mkdir", Path: o.LogDir, Err: err})
	}
	var st unix.Stat_t
	if made {
		dir, err := openToLook(in, base, unix.O_DIRECTORY)
		if err != nil {
			return failed(err)
		}
		defer dir.Close()
		// Others may be able to change the directory it is in, and have put
		// another in its place, which is not given.
		switch is, err := l.justMade(dir); {
		case err != nil:
			return failed(err)
		case is:
			if err := dir.Chmod(0o755); err != nil {
				return failed(err)
			}
			if err := (giving{l: l, d: d, uid: uid, gid: gid, so: &soFar{}}).give(dir); err != nil {
				return failed(err)
			}
			return nil
		}
	}
	if err := unix.Stat(o.LogDir, &st); err != nil {
		return failed(&os.PathError{Op: "stat", Path: o.LogDir, Err: err})
	}
	if l.owner(o.LogDir, st.Uid) != uint32(uid) {
		fmt.Fprintf(o.Out, "left the log directory %s as it is: it was there already, and it is not %s's\n", o.LogDir, d.name)
	}
	return nil
}

// logDirMade is the mode a log directory is made with, until it is known to be
// the one that was made. No directory is kept with it, so it tells that one
// from another of root's that was moved to its name.
const logDirMade = 0o500

// justMade reports whether dir is a log directory that was made and not yet
// given: root's, empty, and with the mode it is made with. In a directory with
// the setgid bit, Linux makes it with that bit as well.
func (l *rootsLook) justMade(dir *os.File) (bool, error) {
	var st unix.Stat_t
	if err := fstat(dir, &st); err != nil {
		return false, err
	}
	if l.owner(dir.Name(), st.Uid) != 0 || st.Mode&0o7777&^unix.S_ISGID != logDirMade {
		return false, nil
	}
	names, err := namesInside(dir)
	return err == nil && len(names) == 0, err
}

// accountOf asks the system for an account's uid and gid: getent, which knows
// every account the system does, and where there is no getent, what this
// program can look up by itself. An account that is not there is a
// user.UnknownUserError.
func accountOf(ctx context.Context, name string) (uid, gid int, err error) {
	getent, err := findTool("getent")
	if err != nil {
		u, err := user.Lookup(name)
		if err != nil {
			return 0, 0, err
		}
		return numbers(u.Uid, u.Gid)
	}
	cmd := exec.CommandContext(ctx, getent, "passwd", name)
	cmd.Env = toolEnv()
	line, err := cmd.Output()
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() == 2 {
		return 0, 0, user.UnknownUserError(name)
	}
	if err != nil {
		return 0, 0, fmt.Errorf("getent passwd %s: %w", name, err)
	}
	fields := bytes.Split(bytes.TrimSpace(line), []byte(":"))
	if len(fields) < 4 {
		return 0, 0, fmt.Errorf("getent passwd %s: an answer that is no account: %q", name, line)
	}
	return numbers(string(fields[2]), string(fields[3]))
}

func numbers(uid, gid string) (int, int, error) {
	u, err := strconv.ParseUint(uid, 10, 32)
	if err != nil {
		return 0, 0, fmt.Errorf("the uid %q: %w", uid, err)
	}
	g, err := strconv.ParseUint(gid, 10, 32)
	if err != nil {
		return 0, 0, fmt.Errorf("the gid %q: %w", gid, err)
	}
	return int(u), int(g), nil
}
