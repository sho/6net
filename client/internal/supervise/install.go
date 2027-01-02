package supervise

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/product"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayingress"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
	"github.com/sho/6net/client/internal/thisbuild"
	"github.com/sho/6net/client/internal/tsnode"
)

// The defaults an install takes when nobody says otherwise.
//
// The state and log directories are the system's, not the person's. A daemon
// that kept its identity under someone's home directory would be a daemon that
// stops working when that account is locked, and a daemon whose secrets live
// wherever that home is backed up to. /var/lib and /var/log are where a Unix
// machine keeps the things its services own, on both platforms this installs
// on.
const DefaultLabel = product.DefaultLabel

// Runner runs one command. It is the whole of this package's contact with the
// machine's supervisor, and it is an interface so that a test can watch an
// install without a launchctl, a systemctl or a useradd anywhere in sight.
type Runner interface {
	Run(ctx context.Context, name string, args ...string) error
}

// Exec is the Runner that actually runs things. Output goes to Stderr — both
// streams, because systemctl and launchctl say the useful half on either one
// and the person who typed `6net install` is the one who needs to read it.
//
// A command named without a directory is run from the one the system
// installs it in (tool) and is never found through PATH: every command this
// package runs is the supervisor's or the system's own, it is run as root,
// and root's PATH may be one somebody else arranged.
type Exec struct {
	Stderr io.Writer
	// apart runs each command in a session of its own (Apart).
	apart bool
}

func (e Exec) Run(ctx context.Context, name string, args ...string) error {
	path, err := findTool(name)
	if err != nil {
		return err
	}
	cmd := exec.CommandContext(ctx, path, args...)
	cmd.Env = toolEnv()
	cmd.Stdout, cmd.Stderr = e.Stderr, e.Stderr
	if e.apart {
		cmd.SysProcAttr = Apart()
	}
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("%s: %w", strings.Join(append([]string{name}, args...), " "), err)
	}
	return nil
}

// outputRunner is a Runner that can also hand back what a command printed.
// Install reads one answer that way — launchd's page about a loaded label —
// and a Runner that cannot is probed for its exit status alone.
type outputRunner interface {
	Output(ctx context.Context, name string, args ...string) (string, error)
}

// Output runs the command for what it prints, both streams, and says nothing
// to Stderr: this is a question Install asks the supervisor, not something
// the person running install asked to see.
func (e Exec) Output(ctx context.Context, name string, args ...string) (string, error) {
	path, err := findTool(name)
	if err != nil {
		return "", err
	}
	cmd := exec.CommandContext(ctx, path, args...)
	cmd.Env = toolEnv()
	if e.apart {
		cmd.SysProcAttr = Apart()
	}
	out, err := cmd.CombinedOutput()
	if err != nil {
		return string(out), fmt.Errorf("%s: %w", strings.Join(append([]string{name}, args...), " "), err)
	}
	return string(out), nil
}

// Options is one installation.
//
// Everything is optional: the zero Options installs this binary under the
// default label against the default directories, which is what
// `6net install` on a real server means.
type Options struct {
	Product product.ProductConfig
	// BinaryPath is the connector to supervise. Empty means this one.
	BinaryPath string
	// StateDir is what the daemon runs against — `serve --state-dir`.
	StateDir string
	// LogDir is where its output goes.
	LogDir string
	// Label names the service.
	Label string
	// SourceStateDir is where `6net join --file` put the enrollment,
	// which is the person's state directory and not the daemon's. Install
	// carries it across; see handoffEnrollment. Empty means the directory
	// sourceStateDir works out from $SUDO_USER.
	SourceStateDir string
	// Out receives the summary of what was written and activated.
	Out io.Writer

	// GOOS chooses the supervisor. Empty means this machine's, which is the
	// only thing a real install ever wants; naming it is how a test on a
	// laptop can check the Linux path.
	GOOS string
	// Root is the filesystem the unit file is written under — DESTDIR, in the
	// packaging sense. Empty means /, which is the only thing a real install
	// ever wants; a test points it at a temporary directory so that checking
	// an install does not need /Library or /etc.
	Root string
	// LookupUser answers who $SUDO_USER is. Empty means user.Lookup, which is
	// the only thing a real install ever wants; naming it is how a test asks
	// about an account without a passwd database anywhere in sight.
	LookupUser func(username string) (*user.User, error)
	// Now says what time it is, which is what decides whether an enrollment
	// already staged for the daemon is still worth keeping. Empty means
	// time.Now, which is the only thing a real install ever wants; naming it
	// is how a test dates its own material.
	Now func() time.Time
	// LookupEnv answers the OVERLAY_* join environment an unattended install
	// is handed — see environmentOffer. Empty means os.LookupEnv, which is the
	// only thing a real install ever wants; naming it is how a test hands one
	// install an environment without every other test in the package racing
	// with the process's.
	LookupEnv func(string) (string, bool)
	// ReplaceIdentity discards the identity this state directory already holds
	// before staging the new material. Without it, an install offered a fresh
	// enrollment for a machine that already has a node refuses
	// (WouldReplaceError), because choosing between two identities on an
	// operator's behalf means ending one of them. A program that calls Install
	// gives it whatever spelling it likes, or none: `6net install` has none.
	//
	// The new material can be the enrollment that is staged in the state
	// directory already. That one keeps its name throughout, also where the
	// directory goes to the service user: root's daemon, where it starts on the
	// directory after the identity is discarded and before the client's files
	// are given, joins with it.
	ReplaceIdentity bool
	// AllowUnenrolled has Install go on where the state directory has no
	// identity and no enrollment is on offer, for a daemon that comes by its
	// identity in another way. Nothing is staged, and the rest is as in any
	// install. Without it such an install is refused with state.ErrNoEnrollment
	// before anything is written.
	//
	// It is for a program that embeds the client, and `6net install` does not
	// set it. On such a machine an enrollment that has run out counts as none, and
	// so does one on offer that is about to, with no more than a minute left: it is
	// left where it is, with the bytes, the name and the mode it has, and a line on
	// Out says that it was not used. One in the state directory goes to the service
	// user with the directory, and is removed where the directory goes to root,
	// which a line on Out says too.
	// Another that is on offer, or is staged, is used as if the first were not
	// there. Any other is staged as in any install. An identity that cannot be read
	// is refused with the option as without it.
	//
	// Install knows nothing of a credential that the program puts in the
	// directory itself. Where it put a new one in, and BeforeStart was told that
	// the service is not stopped, it restarts the service once Install has
	// returned.
	AllowUnenrolled bool
	// ExpectHeadURL is the control server that the identity in the state directory
	// is to name where the daemon is to run as root on one the service user has kept
	// until now, or on an enrollment that account has kept. An install is refused
	// there (UnconfirmedHeadError) where it names another, and where this is empty.
	// Any other install does not read it. See the public package.
	ExpectHeadURL string
	// rewrites says that the directory comes from the service user to root, so that
	// what the install reads in it is written anew (readKept).
	rewrites bool
	// prepares says that no install is under way (PrepareDirectories), so that
	// nothing is removed.
	prepares bool
	// Interface installs the daemon to run with a real network interface —
	// `--interface`, for a person's machine. The daemon then runs as root on
	// both platforms, so on Linux there is no service user to make. Without
	// it the daemon runs as the service user on Linux, and as root on macOS,
	// where launchd runs every system daemon as root.
	Interface bool
	// PlaceBinary copies this binary to the path it names, under Root, and
	// runs the daemon from there — `--place-binary`. Desk installs from inside
	// its own bundle, which the person owns; a root daemon run from there is
	// one that person can rewrite, so the daemon runs a copy root owns.
	//
	// Without it, root's install of a daemon that will run as root is refused
	// with ErrUntrustedBinary unless the binary is a regular file that root
	// owns and nobody else can write, in directories of which the same is
	// true all the way up. That is every install on macOS, with Interface or
	// without, and an install with Interface on Linux. A binary that is
	// missing, or cannot be read, is refused with the system's own error.
	//
	// What is placed is the build that is running, or nothing: an install
	// whose copy is not confirmed as that build is refused with
	// ErrUnconfirmed. On macOS that is told by the code signature, for a
	// program built for one architecture that is not the main executable of
	// an app bundle. Another kind of program names its file with Executable.
	PlaceBinary string
	// Executable answers where the binary is that PlaceBinary copies, and
	// that the unit names when there is neither PlaceBinary nor BinaryPath.
	// Empty means the one that is running, which is the only thing a real
	// install ever wants; naming it is how a test places a binary of its own
	// making. The file it names is opened once, through a symbolic link if it
	// is one, and is copied as it is found. One that is not a regular file is
	// refused.
	Executable func() (string, error)
	// thisBuild stands in for the build that is running (thisbuild.Running).
	thisBuild func() (*thisbuild.Build, error)
	// look stands in for where the look at the daemon's directories starts and
	// whose what it finds is (directories).
	look *rootsLook
	// BeforeStart is called by every install, once the state directory is the
	// daemon's account's and before the unit is written and the service started.
	// See the public package for what it promises. Nil is nothing to do.
	BeforeStart func(ctx context.Context, at Starting) error
	// handing is told that the state directory is open and about to be given to
	// an account, by name. Nothing sets it but a test. An error it answers is
	// the giving's.
	handing func(ctx context.Context, runner Runner, to, dir string) error
	// Account answers the uid and the gid of the service user, by its name,
	// and a user.UnknownUserError where there is no such account. Empty means
	// asking the system (getent), which is the only thing a real install ever
	// wants. Only Linux asks.
	Account func(ctx context.Context, name string) (uid, gid int, err error)
	// Euid answers who is running the install. Empty means os.Geteuid, which
	// is the only thing a real install ever wants; naming it is how a test
	// asks what root's install would refuse without being root.
	Euid func() int
	// Show answers what systemd has loaded for a unit: what `systemctl show
	// <unit> -p <properties>` prints. Empty means running systemctl, which is
	// the only thing a real machine ever wants; naming it is how a test, or
	// the stack harness, reads a unit under a Root that no systemd has
	// loaded. Only Linux asks.
	Show func(unit string, properties []string) (string, error)
	// Property answers one property of a unit's service as systemd's bus has
	// it: what `busctl get-property` prints. Empty means running busctl. It
	// is asked only for a property a systemctl before 240 cannot print.
	Property func(unit, property string) (string, error)
	// Process answers the command line a process was started with, as its
	// words. Empty means reading /proc/<pid>/cmdline. It is asked only for
	// the daemon of a service that is running, on Linux.
	Process func(pid int) ([]string, error)
	// Booted answers whether systemd started this machine. Empty means
	// looking for /run/systemd/system under Root (sd_booted(3)).
	Booted func() bool
	// Seen answers the state directory as a running process finds it by
	// that name: the directory's own details, or the error of looking. Nil
	// is /proc/<pid>/root.
	Seen func(pid int, dir string) (os.FileInfo, error)
	// Apart answers the first place inside the state directory where a
	// running process has something else than is found here, under a mount
	// or at the end of a link, or "" for none. Nil is /proc/<pid>/mountinfo
	// and /proc/<pid>/root, or nothing at all when Seen stands in for
	// /proc.
	Apart func(pid int, dir string) (string, error)
	// Held is the state directory in hand, open, as the system knows it
	// (state.Store.Info): its device and inode. When it is set, the unit's
	// directory is compared with it and not with whatever StateDir's name
	// leads to, which may be another directory by now. A command that holds
	// the directory it was asked about, and takes time before it acts, sets
	// it.
	Held os.FileInfo
	// Absent says the state directory in hand was not there when the
	// command looked: there is nothing to hold, and nothing to compare by
	// device and inode. Only a unit that names StateDir letter for letter is
	// then its unit, whatever the name has come to lead to since.
	Absent bool
	// Free answers whether nothing holds the lock on the state directory in
	// hand (state.Store.Free). A service that has a daemon while the
	// directory in hand is free is asked about further: when the system's
	// lock table names a process of that service as holding another
	// directory, its daemon is on that one, whatever the names say, and it
	// is not this directory's to stop (daemonHolds). A command that holds
	// the directory open sets it, with Held. Nil asks nothing.
	Free func() (bool, error)
	// Holders answers the processes the system's lock table names as
	// holding the lock on a state directory, by their numbers, and none
	// when it names none. Nil is the table itself (state.Holders). It is
	// asked only on Linux, by an install with an enrollment to stage, of a
	// directory that is held while the installed service has a daemon, and by
	// CheckTakeable.
	Holders func(dir string) []int
	// Holds answers the directories the system's lock table names
	// processes as holding (state.HeldDirectories), and none where it
	// cannot say. Nil is the table itself. It is asked only on Linux, of a
	// state directory that is free while the installed service has a
	// daemon.
	Holds func() []state.HeldDirectory
	// Kin answers what the system says of a process: its parent, and the
	// control group it is in. Nil is /proc/<pid>/stat and
	// /proc/<pid>/cgroup. It is asked to tell whether a process the lock
	// table names is one of the installed service's (belongs).
	Kin func(pid int) (parent int, group string, err error)
	// Found answers where the system finds a place: the path with its
	// symbolic links followed. Empty means following them on this machine,
	// which is the only thing a real install ever wants; naming it is how a
	// test has a /var/tmp that is a link without making one.
	Found func(place string) string
	// CheckIngress says whether the overlay ingress filter could be installed
	// for the named interface — see ErrNoIngressFilter. Empty means asking
	// the kernel, which is the only thing a real install ever wants, and
	// which only root can do: anyone else's install is a test, and is told
	// yes. Naming it is how a test stands in a system that has no filter.
	CheckIngress func(tun string) error
	// CheckIPv6 says whether the overlay's addresses can be on an interface of
	// this system (ErrNoIPv6). Empty means asking it, for root's install alone,
	// as with CheckIngress.
	CheckIPv6 func() error
	// RequireIngressFilter installs a daemon that refuses to run in interface
	// mode without the overlay ingress filter, in every case, and refuses
	// the install itself where the filter could not be installed.
	RequireIngressFilter bool
	// AllowUnfilteredInterface installs a daemon that starts in interface
	// mode without the filter where it cannot be installed, whatever is
	// written down of how the node last ran. It does not install a node that
	// has yet to join. With RequireIngressFilter the install is refused.
	AllowUnfilteredInterface bool
}

// found is where the system finds a place: Options.Found, or asFound.
func (o Options) found(place string) string {
	if o.Found != nil {
		return o.Found(place)
	}
	return asFound(place)
}

// ErrNoIngressFilter is an interface install on a Linux system where the
// overlay ingress filter cannot be installed, for a daemon that has yet to
// join. That daemon would be refused its first join (tsnode.ErrNoIngressFilter)
// and exit for good, in a log, after this command had said it was supervised.
// So the install asks first, and refuses with nothing written and the head
// not asked. A daemon that already has its identity is not refused
// and neither is its install: both say the filter is missing.
var ErrNoIngressFilter = errors.New("supervise: this system cannot keep overlay traffic to the overlay's own interface")

// ErrNoIPv6 is an interface install on a Linux system whose IPv6 cannot be used,
// for a daemon that has yet to join. That daemon would be refused its first join
// (tsnode.ErrNoIPv6), so the install refuses first, as with ErrNoIngressFilter. One
// that has its identity is installed: it comes up once there is IPv6.
var ErrNoIPv6 = errors.New("supervise: this system cannot have the overlay's addresses on an interface")

// processUID and systemIPv6 are what an install asks where Options.CheckIPv6 is empty.
// They are held in variables so that a test can be root, and a system without IPv6.
var (
	processUID = os.Geteuid
	systemIPv6 = tsnode.CheckIPv6
)

// ErrPlaceBinaryPath is a --place-binary that is not an absolute, clean path.
// The unit runs the path as written, so it must be the path whose directories
// were checked.
var ErrPlaceBinaryPath = errors.New("supervise: --place-binary must be an absolute path with no . or .. and no trailing slash")

// ErrBinaryAndPlaceBinary is an install asked both to supervise a binary where
// it is and to copy this one somewhere else. It cannot do both, and choosing
// would be guessing which the operator meant.
var ErrBinaryAndPlaceBinary = errors.New("supervise: --binary and --place-binary name two different binaries; pass one")

// ErrUntrustedBinary is root's install asked to have a daemon that runs as
// root run a binary from a path another account could change. Whoever can
// replace that file, or rename it out of one of its directories, chooses what
// root runs next. Every daemon an install makes on macOS runs as root, and on
// Linux the interface daemon does.
var ErrUntrustedBinary = errors.New("supervise: the daemon this installs runs as root, and may not run a binary another account could replace")

// joinAgain is what earns fresh material, for a person's machine and for a
// server, as every refusal over missing or dead material says it.
func joinAgain(p product.ProductConfig) string {
	name := p.Resolve().Name
	return fmt.Sprintf("run `%s join` (a server: `%s join --file`)", name, name)
}

func (o Options) withDefaults() Options {
	o.Product = o.Product.Resolve()
	if o.Label == "" {
		o.Label = o.Product.Label
	}
	if o.StateDir == "" {
		o.StateDir = o.Product.StateDir
	}
	// A plain path, which is what the unit is written with and what the
	// daemon it starts takes its lock on and keeps its files in
	// (state.ErrUncleanDir).
	o.StateDir = filepath.Clean(o.StateDir)
	if o.SourceStateDir != "" {
		o.SourceStateDir = filepath.Clean(o.SourceStateDir)
	}
	if o.LogDir == "" {
		o.LogDir = o.Product.LogDir
	}
	// Plain too: the files in it are named by a plain path (Unit.stdoutPath),
	// and it is that path's directory that has to be made and looked at.
	o.LogDir = filepath.Clean(o.LogDir)
	if o.LookupUser == nil {
		o.LookupUser = user.Lookup
	}
	if o.Now == nil {
		o.Now = time.Now
	}
	if o.LookupEnv == nil {
		o.LookupEnv = os.LookupEnv
	}
	if o.thisBuild == nil {
		o.thisBuild = thisbuild.Running
	}
	if o.Euid == nil {
		o.Euid = os.Geteuid
	}
	if o.CheckIngress == nil {
		o.CheckIngress = func(tun string) error {
			if os.Geteuid() != 0 {
				return nil
			}
			return overlayingress.Check(tun)
		}
	}
	if o.CheckIPv6 == nil {
		o.CheckIPv6 = func() error {
			if processUID() != 0 {
				return nil
			}
			return systemIPv6()
		}
	}
	if o.GOOS == "" {
		o.GOOS = runtime.GOOS
	}
	// Spelled out rather than left empty: filepath.Join("", "/etc/…") cleans
	// to a relative path, and a unit file written relative to the working
	// directory is a unit file no supervisor will ever read.
	if o.Root == "" {
		o.Root = "/"
	}
	if o.Out == nil {
		o.Out = io.Discard
	}
	return o
}

// unit is what the renderer needs, with the binary resolved.
//
// os.Executable answers through whatever the person typed, and /usr/local/bin
// is very often a symlink into a versioned directory or a Homebrew cellar. A
// unit naming the link is a unit that silently follows the link somewhere else
// the next time it is repointed, so the link is resolved once, here, and the
// unit records where the binary actually is.
func (o Options) unit() (Unit, error) {
	binary := o.BinaryPath
	switch {
	case o.PlaceBinary != "":
		binary = o.PlaceBinary
	case binary == "":
		var err error
		if binary, err = o.self(); err != nil {
			return Unit{}, err
		}
	default:
		if abs, err := filepath.Abs(binary); err == nil {
			binary = abs
		}
	}

	u := Unit{Product: o.Product, BinaryPath: binary, StateDir: o.StateDir, Label: o.Label, LogDir: o.LogDir, Interface: o.Interface,
		RequireIngressFilter:     o.Interface && o.RequireIngressFilter,
		AllowUnfilteredInterface: o.Interface && o.AllowUnfilteredInterface}
	if found := asFound(o.StateDir); found != o.StateDir {
		u.StateDirFound = found
	}
	for _, tmp := range privateTmp {
		if found := o.found(tmp); found != tmp {
			u.TmpFound = append(u.TmpFound, found)
		}
	}
	return u, nil
}

// self is where this binary is, with its symlinks resolved.
func (o Options) self() (string, error) {
	find := o.Executable
	if find == nil {
		find = os.Executable
	}
	exe, err := find()
	if err != nil {
		return "", fmt.Errorf("supervise: finding this binary: %w", err)
	}
	resolved, err := filepath.EvalSymlinks(exe)
	if err != nil {
		return "", fmt.Errorf("supervise: resolving %s: %w", exe, err)
	}
	return resolved, nil
}

// program is the binary PlaceBinary copies: the one Executable names, or the
// build that is running.
func (o Options) program() (*thisbuild.Build, error) {
	if o.Executable == nil {
		return o.thisBuild()
	}
	path, err := o.Executable()
	if err != nil {
		return nil, fmt.Errorf("finding this binary: %w", err)
	}
	return thisbuild.Named(path)
}

// ErrUnconfirmed is an Install with PlaceBinary refused because the copy made
// of this program could not be confirmed as the build that is running. Nothing
// is placed, and nothing is stopped.
var ErrUnconfirmed = thisbuild.ErrUnconfirmed

// binaryAt is the file at the path a binary is placed at, nil for none, and the hash of
// its bytes.
//
// Lstat, not Stat: a symlink at the target pointing at this very binary
// would otherwise pass for it, and the daemon would run the person's copy
// as root. Only a regular file is the binary in place; anything else is
// replaced by the rename, and counts as a change: it has the hash of nothing.
func binaryAt(target string) (existing fs.FileInfo, hash [sha256.Size]byte, err error) {
	existing, err = os.Lstat(target)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return nil, hash, nil
	case err == nil && existing.Mode().IsRegular():
		hash, err = hashOf(target)
	}
	if err != nil {
		return nil, hash, fmt.Errorf("supervise: reading %s: %w", target, err)
	}
	return existing, hash, nil
}

// placeBinary copies this binary to PlaceBinary under Root, and says whether
// the bytes there changed — the daemon still running the old ones is then
// owed a restart. Content decides, not mtime: Desk places the binary on every
// join, and the same bytes placed again are no reason to cut a healthy
// daemon's connections.
//
// The copy is written beside the target and renamed over it, so a daemon
// starting at any moment finds either the old binary or the new one, whole.
// It is renamed in even when the bytes are the same, so a file someone else
// left at the path with the right bytes and the wrong owner is not kept, and
// neither is this binary's own file when it is the one at the path. It is
// owned by root when root is running the install; a test is not root, and the
// ownership is the only part of the copy it cannot check.
//
// The binary is opened once, and what is compared, copied and confirmed is
// what was read from that. The copy is confirmed before anybody but root can
// read it, in a directory only root can change (CheckPlacement).
func placeBinary(ctx context.Context, o Options) (bool, error) {
	source, err := o.program()
	if err != nil {
		return false, fmt.Errorf("supervise: %w. Nothing was placed", err)
	}
	defer source.File.Close()
	target := filepath.Join(o.Root, o.PlaceBinary)
	existing, before, err := binaryAt(target)
	if err != nil {
		return false, err
	}

	dir := filepath.Dir(target)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return false, fmt.Errorf("supervise: creating %s: %w", dir, err)
	}
	tmp, err := os.CreateTemp(dir, "."+filepath.Base(target)+".*")
	if err != nil {
		return false, fmt.Errorf("supervise: placing %s: %w", target, err)
	}
	defer os.Remove(tmp.Name())
	defer tmp.Close()

	after, err := copyHashing(tmp, source.File)
	if err != nil {
		return false, fmt.Errorf("supervise: copying %s to %s: %w", source.File.Name(), target, err)
	}
	switch err := source.Confirm(ctx, tmp.Name()); {
	case errors.Is(err, thisbuild.ErrUnsigned):
		fmt.Fprintf(o.Out, "note: this build has no code signature, so it could not be confirmed that the binary placed at %s is the one that is running\n", o.PlaceBinary)
	case errors.Is(err, ErrUnconfirmed):
		return false, fmt.Errorf("supervise: %w; nothing was placed. If the program was updated meanwhile, run the install again. A program that is a universal binary, or the main executable of an app bundle, has to name its file (Options.Executable)", err)
	case err != nil:
		return false, fmt.Errorf("supervise: %w; nothing was placed", err)
	}
	if err := tmp.Chmod(0o755); err != nil {
		return false, fmt.Errorf("supervise: placing %s: %w", target, err)
	}
	if o.Euid() == 0 {
		if err := tmp.Chown(0, 0); err != nil {
			return false, fmt.Errorf("supervise: placing %s: %w", target, err)
		}
	}
	if err := tmp.Sync(); err != nil {
		return false, fmt.Errorf("supervise: placing %s: %w", target, err)
	}
	if err := tmp.Close(); err != nil {
		return false, fmt.Errorf("supervise: placing %s: %w", target, err)
	}
	// Another install may have put its own build here since before was read,
	// and restarted the daemon on it: that is a change too.
	now, err := os.Lstat(target)
	same := err == nil && existing != nil && os.SameFile(existing, now)
	if err := os.Rename(tmp.Name(), target); err != nil {
		return false, fmt.Errorf("supervise: placing %s: %w", target, err)
	}
	return after != before || !same, nil
}

// dirOwner is one directory above a placed binary: who owns it, who may write
// to it, and whether it is a symlink rather than a directory.
type dirOwner struct {
	path string
	uid  uint32
	mode fs.FileMode
}

// ancestry is every parent from dir up to /, as written: each is Lstat'd, so a
// symlink is reported as one and not followed. The unit runs the path as
// written, and a symlink anywhere along it can be repointed later by whoever
// owns the directory it sits in. A dir that does not exist yet starts the
// chain at its first ancestor that does: what MkdirAll makes beneath that is
// root's.
func ancestry(dir string) ([]dirOwner, error) {
	var chain []dirOwner
	for {
		info, err := os.Lstat(dir)
		switch {
		case err == nil:
			sys, ok := info.Sys().(*syscall.Stat_t)
			if !ok {
				return nil, fmt.Errorf("supervise: %s has no owner this machine reports", dir)
			}
			chain = append(chain, dirOwner{path: dir, uid: sys.Uid, mode: info.Mode()})
		case !errors.Is(err, fs.ErrNotExist) || len(chain) > 0:
			return nil, fmt.Errorf("supervise: reading %s: %w", dir, err)
		}
		if dir == filepath.Dir(dir) {
			return chain, nil
		}
		dir = filepath.Dir(dir)
	}
}

// trustedForRoot refuses a chain with any directory another account could
// rename the binary out of: one not owned by root, or writable by its group or
// by everyone. A sticky bit does not help — it stops renaming another
// account's files, and the attacker only needs to remove theirs. It refuses a
// symlink anywhere in the chain too, since the path the unit runs is only the
// path that was checked while nothing along it is repointed. This is sshd's
// StrictModes, asked of the directories a root daemon's binary sits in.
//
// The refusal starts with the path, so each caller says what it was refusing.
func trustedForRoot(chain []dirOwner) error {
	for _, d := range chain {
		switch {
		case d.mode&fs.ModeSymlink != 0:
			return fmt.Errorf("%s: it is a symlink, which could be repointed at a directory root does not own", d.path)
		case d.uid != 0:
			return fmt.Errorf("%s: it is owned by uid %d, not root, so that account could replace what the daemon runs", d.path, d.uid)
		case d.mode.Perm()&0o022 != 0:
			return fmt.Errorf("%s: it is %s, writable by accounts other than root, so they could replace what the daemon runs", d.path, listed(d.mode))
		}
	}
	return nil
}

// listed is a mode as `ls -l` writes it, which is where a person looks to
// see what the refusal saw: the kind of file first, and the sticky, set-uid
// and set-gid bits in the places of the execute bits they sit over. /tmp is
// drwxrwxrwt, and written without its kind and its sticky bit it reads as a
// file everybody may write.
func listed(mode fs.FileMode) string {
	text := []byte(mode.Perm().String())
	switch {
	case mode.IsDir():
		text[0] = 'd'
	case mode&fs.ModeSymlink != 0:
		text[0] = 'l'
	}
	over := func(at int, set bool, with, without byte) {
		switch {
		case !set:
		case text[at] == 'x':
			text[at] = with
		default:
			text[at] = without
		}
	}
	over(3, mode&fs.ModeSetuid != 0, 's', 'S')
	over(6, mode&fs.ModeSetgid != 0, 's', 'S')
	over(9, mode&fs.ModeSticky != 0, 't', 'T')
	return string(text)
}

// CheckPlacement says whether root may place a binary at path: every directory
// above it must pass trustedForRoot. It only reads metadata, so anyone may ask
// it — `net join` does, as the person, before it fetches material it would
// otherwise spend on an install that refuses (an Intel Mac whose Homebrew gave
// the person /usr/local/bin is the case in point).
func CheckPlacement(path string) error {
	chain, err := ancestry(filepath.Dir(path))
	if err != nil {
		return err
	}
	if err := trustedForRoot(chain); err != nil {
		return fmt.Errorf("supervise: refusing to place the binary under %w", err)
	}
	return nil
}

// ownedByRoot refuses a binary root's daemon could not run safely where it
// stands: the file itself must be a regular file root owns that no one else
// may write, and every directory above it must pass trustedForRoot. Lstat,
// not Stat: a symlink is a file whose target the check never saw.
//
// Only a refusal is an ErrUntrustedBinary. A binary that cannot be read at
// all is not a question of trust, and is returned as it is.
func ownedByRoot(p product.ProductConfig, binary string) error {
	info, err := os.Lstat(binary)
	if err != nil {
		return fmt.Errorf("supervise: reading %s: %w", binary, err)
	}
	sys, ok := info.Sys().(*syscall.Stat_t)
	switch {
	case info.Mode()&fs.ModeSymlink != 0:
		return untrusted(p, fmt.Errorf("%s: it is a symlink, which could be repointed, so pass the path it resolves to", binary))
	case !info.Mode().IsRegular():
		return untrusted(p, fmt.Errorf("%s: it is not a regular file, so what it runs could be repointed", binary))
	case !ok:
		return fmt.Errorf("supervise: %s has no owner this machine reports", binary)
	}
	chain, err := ancestry(filepath.Dir(binary))
	if err != nil {
		return err
	}
	if err := trustedForRoot(append([]dirOwner{{path: binary, uid: sys.Uid, mode: info.Mode()}}, chain...)); err != nil {
		return untrusted(p, err)
	}
	return nil
}

// untrusted is ownedByRoot's refusal, with the way round it that every program
// with this install has: Options.PlaceBinary, by the name of its flag. A
// program with another way says so itself (`6net install` does).
func untrusted(p product.ProductConfig, err error) error {
	name := p.Resolve().Name
	return fmt.Errorf("%w: %w — pass --place-binary /usr/local/bin/%s to have it run a copy root owns", ErrUntrustedBinary, err, name)
}

// hashOf is the SHA-256 of the file at path.
func hashOf(path string) ([sha256.Size]byte, error) {
	f, err := openNow(path, 0)
	if err != nil {
		return [sha256.Size]byte{}, err
	}
	defer f.Close()
	return copyHashing(io.Discard, f)
}

// copyHashing copies r into w and returns the SHA-256 of what it copied, in
// the one read.
func copyHashing(w io.Writer, r io.Reader) ([sha256.Size]byte, error) {
	h := sha256.New()
	if _, err := io.Copy(io.MultiWriter(w, h), r); err != nil {
		return [sha256.Size]byte{}, err
	}
	return [sha256.Size]byte(h.Sum(nil)), nil
}

// platform is one machine's supervisor, reduced to the four things an install
// does with it: where the unit file goes, how to render it, and the commands
// that make it live and make it stop.
type platform struct {
	unitPath   string
	render     func(Unit) (string, error)
	activate   [][]string
	deactivate [][]string
	// restart is what it takes to put a daemon that is ALREADY RUNNING onto
	// material that has just changed under it.
	//
	// Neither activation does that. `systemctl enable --now` starts a stopped
	// unit and is a no-op on a live one, and launchd's bootstrap is the same —
	// so an install that staged an enrollment and stopped at activate would
	// leave a process serving the identity it booted with, in memory, over a
	// state directory that no longer agrees with it. The pre-auth key in the
	// new material would burn its ten minutes waiting to be read.
	//
	// A changed unit is the same problem one level up: `--interface` changes
	// who the daemon runs as and what it may write, and a process started
	// under the old unit keeps the old answers until it is started again. So
	// an install runs this when the unit it wrote differs from the one
	// already on disk, or the binary it placed from the one that was there. A
	// reinstall that changes neither drops nothing: it has no reason to cut
	// the connections a healthy daemon is carrying. An install that stages
	// material does not run it: it stops the daemon first and starts it
	// after (installStaged).
	restart [][]string
	// unload is what a supervisor that caches a unit's definition needs before
	// it will read a changed one. launchd keeps the plist it bootstrapped,
	// through kickstart and all, until the label is booted out; systemd's
	// daemon-reload already rereads, so Linux has none. It runs only when the
	// unit changed, and its failure is noted rather than fatal: a label that
	// was not loaded has nothing to unload.
	unload [][]string
	// loaded asks the supervisor whether the label is already loaded, and is
	// empty where the activation is safe to repeat. launchd's bootstrap is
	// not: on a loaded label it fails ("Bootstrap failed: 5: Input/output
	// error"), so a reinstall of an unchanged plist would refuse. A label that
	// is loaded and unchanged needs no bootstrap, only the restart when one is
	// owed. systemd's enable --now repeats harmlessly, so Linux has none.
	//
	// Its answer is read for one more thing: whether the loaded label is one
	// the supervisor has given up spawning. launchd registers a daemon with
	// Background Task Management and keeps that registration in the loaded
	// job; when the binary under it is swapped, BTM can re-register the item
	// while the job keeps the old record, and from then on every spawn fails
	// before the binary runs ("job state = spawn failed", exit 78 EX_CONFIG),
	// thirty seconds apart, forever. A kickstart repeats the refusal. Only
	// unloading the label and bootstrapping it again registers it afresh, so
	// a label in that state is treated as if its unit had changed.
	loaded []string
	// forget is what makes the supervisor drop what it holds of a unit whose
	// file has just been removed. systemd keeps what it loaded until it is
	// told to read its units again: a unit that had failed stays loaded, from
	// a file that is gone, and answers for the name from then on. launchd's
	// bootout is the whole of it there, so macOS has none.
	forget [][]string
	// reload, stop, start and resume are what an install that puts an
	// enrolment in the daemon's state directory runs in place of the
	// activation above (installStaged). Such an install stops the daemon
	// before it changes anything, and starts it after, so it runs the steps
	// one at a time and says which of them failed.
	//
	// reload has the supervisor read a unit file just written, where it keeps
	// one it has read: systemd. launchd reads the plist when the label is
	// bootstrapped, and the stop here is a bootout, so macOS has none.
	reload [][]string
	// stop ends the daemon and waits for it: `systemctl stop` returns once
	// the service's processes are gone, and launchd's bootout is waited for
	// (awaitUnloaded).
	stop [][]string
	// start brings the service up as an install leaves it: enabled, on
	// systemd.
	start [][]string
	// resume starts again a service this install stopped and then changed
	// nothing for. It enables nothing, since nothing was installed.
	resume [][]string
	// needsServiceUser is Linux's: the systemd unit names User=6net, so
	// the install owes that user's existence. launchd daemons run as root.
	needsServiceUser bool
}

// daemonIsRoot reports whether the daemon an install leaves here runs as root:
// one with an interface does everywhere, and one without does wherever there
// is no service user for it to run as.
func (p platform) daemonIsRoot(iface bool) bool {
	return iface || !p.needsServiceUser
}

func platformFor(o Options) (platform, error) {
	switch o.GOOS {
	case "darwin":
		// A system daemon, not a per-user agent: the connector is the
		// machine's obligation to the organization and must be up before
		// anyone logs in. bootstrap/bootout are the modern spellings —
		// load/unload have been deprecated since launchd's domain rework.
		plist := filepath.Join(o.Root, "/Library/LaunchDaemons", o.Label+".plist")
		return platform{
			unitPath:   plist,
			render:     RenderLaunchd,
			activate:   [][]string{{"launchctl", "bootstrap", "system", plist}},
			deactivate: [][]string{{"launchctl", "bootout", "system/" + o.Label}},
			// kickstart -k is launchd's restart: -k kills the running instance
			// first, and on a service that is merely loaded it starts it.
			restart: [][]string{{"launchctl", "kickstart", "-k", "system/" + o.Label}},
			unload:  [][]string{{"launchctl", "bootout", "system/" + o.Label}},
			loaded:  []string{"launchctl", "print", "system/" + o.Label},
			stop:    [][]string{{"launchctl", "bootout", "system/" + o.Label}},
			start:   [][]string{{"launchctl", "bootstrap", "system", plist}},
			resume:  [][]string{{"launchctl", "bootstrap", "system", plist}},
		}, nil

	case "linux":
		name := serviceName(o.Label)
		// daemon-reload before enable, because systemd will not see a unit
		// file written a moment ago until it rereads the directory.
		return platform{
			unitPath:         filepath.Join(o.Root, "/etc/systemd/system", name+".service"),
			render:           RenderSystemd,
			activate:         [][]string{{"systemctl", "daemon-reload"}, {"systemctl", "enable", "--now", name}},
			deactivate:       [][]string{{"systemctl", "disable", name}},
			restart:          [][]string{{"systemctl", "restart", name}},
			forget:           [][]string{{"systemctl", "daemon-reload"}},
			reload:           [][]string{{"systemctl", "daemon-reload"}},
			stop:             [][]string{{"systemctl", "stop", name}},
			start:            [][]string{{"systemctl", "enable", "--now", name}},
			resume:           [][]string{{"systemctl", "start", name}},
			needsServiceUser: true,
		}, nil

	default:
		name := o.Product.Resolve().Name
		return platform{}, fmt.Errorf(
			"supervise: %s has no supervisor this %s installs into — run `%s serve --state-dir %s` under your own, restarting it on any exit; exit code %d is the node saying it updated itself and wants the new binary started",
			o.GOOS, name, name, o.StateDir, exitcodes.Restart)
	}
}

// UnitInstalled says whether the connector's unit file for label is on disk
// under root on goos, the mark `install` leaves that this machine has joined.
// A goos with no supervisor has no unit, so it answers false.
func UnitInstalled(goos, root, label string) bool {
	p, err := platformFor(Options{GOOS: goos, Root: root, Label: label})
	if err != nil {
		return false
	}
	_, err = os.Stat(p.unitPath)
	return err == nil
}

// UnitIsInterface says whether the unit installed for label runs the daemon in
// interface mode, which is what owes a cleanup of the system's resolver once
// it stops. No unit, or one this machine cannot read, is not.
func UnitIsInterface(goos, root, label string) bool {
	p, err := platformFor(Options{GOOS: goos, Root: root, Label: label})
	if err != nil {
		return false
	}
	text, err := readUnitLed(p.unitPath)
	return err == nil && strings.Contains(string(text), "--interface")
}

// serviceName turns the reverse-DNS launchd label into the name systemd files
// a unit under: io.6net.connector is 6net-connector.service, which
// is what the golden unit is called and what an operator types after
// `systemctl status`. The leading segment is the DNS suffix and says nothing
// about the service, so it goes; the rest is joined with hyphens.
func serviceName(label string) string {
	parts := strings.Split(label, ".")
	if len(parts) > 2 {
		parts = parts[1:]
	}
	return strings.Join(parts, "-")
}

// stateDirNoLink refuses a state directory that is itself a symbolic link,
// wherever it leads and whoever made it (state.ErrLinkedDir). The daemon takes
// its directory by no link (state.Exclusive), so a service installed on one
// would not start. A link earlier in the path is followed, by both.
//
// It is asked before anything is written, and the directory is looked at again
// before the service is started: here where there is nothing to stage, and by
// the lock where there is (installStaged).
func stateDirNoLink(dir string) error {
	if !isLink(dir) {
		return nil
	}
	return fmt.Errorf("supervise: refusing %s: %w. The daemon does not start on a state directory that is named by a link. "+
		"Nothing was written, and nothing was stopped", dir, state.ErrLinkedDir)
}

// stateDirNotByProc refuses a state directory whose path goes through a link
// in /proc that leads each process that follows it to something of its own:
// `/proc/self/cwd/state`, or a path with a link in it that leads there. This
// command would make the directory where the link leads this command, and the
// daemon, which the supervisor starts with a working directory and files of
// its own, would look for it somewhere else.
//
// The path is walked as the daemon's directory is walked everywhere else
// (followUnder), and the links that end that walk are the ones refused. The
// root of a process (`/proc/1/root`) is a path there, and is followed. A
// path that cannot be walked for another reason is for whatever uses it next
// to say.
//
// macOS has no /proc, and is not asked.
func stateDirNotByProc(opts Options) error {
	if opts.GOOS != "linux" || !filepath.IsAbs(opts.StateDir) {
		return nil
	}
	root, err := os.Open("/")
	if err != nil {
		return nil
	}
	defer root.Close()
	_, led, err := follow(root, opts.StateDir)
	if led != nil {
		led.Close()
	}
	if !errors.Is(err, errProcLink) {
		return nil
	}
	return fmt.Errorf("supervise: refusing %s: its path goes through a link in /proc, which leads each process that follows it to something of its own (its working directory, its program, a file it has open), so the daemon would not find the directory this install means. "+
		"Name the directory by a path that is the same for every process. Nothing was written, and nothing was stopped", opts.StateDir)
}

// isLink reports whether the last name of dir is a symbolic link. A directory
// that is not there is made, and one that cannot be looked at is for whatever
// reads it next to say.
func isLink(dir string) bool {
	info, err := os.Lstat(dir)
	return err == nil && info.Mode()&fs.ModeSymlink != 0
}

// Install puts the connector under this machine's supervisor and leaves it
// running.
//
// The order is the order of what cannot be undone: everything that can refuse
// refuses before anything is written, so a machine that is not enrolled or not
// supported ends the command exactly as it began it.
//
// An install that has an enrolment to put in the daemon's state directory
// (settleEnrollment) puts it there with the daemon stopped and the directory
// held, and only after every step that can fail without it: installStaged.
// One that has none writes the unit and has the supervisor take it up, and
// touches nothing in the directory.
//
// An install that gives root a directory that was the service user's
// (Options.change) stops the daemon and holds the directory as well, with an
// enrolment or without (installChanged): the service runs by the unit it has
// until the directory is root's, and the unit is written after that.
//
// The last thing it does is to look who has the directory (keptOut).
func Install(ctx context.Context, opts Options, runner Runner) error {
	d, err := opts.withDefaults().looksFirst(ctx)
	if err != nil {
		return err
	}
	opts = d.opts
	if !d.hadUnit {
		if err := unitDirLinksAFile(d.p.unitPath); err != nil {
			return fmt.Errorf("%w. Nothing was written, and nothing was stopped", err)
		}
	}
	if opts.rewrites {
		waits := newLeases()
		defer waits.close()
		if err := opts.noLeases(ctx, waits); err != nil {
			return err
		}
	}

	// An interface daemon on Linux starts behind the overlay ingress filter.
	// Where there cannot be one, it starts in one case only: it last ran in
	// interface mode, and may be a machine reached only over the overlay.
	// Its first join is refused, and so is a daemon that has its identity
	// and has been running in userspace mode. Activation returns before the
	// daemon gets that far, so it is asked here, while refusing still leaves
	// everything as it was, and decided as the daemon decides it
	// (tsnode.Options.RanOnInterface).
	if err := opts.interfaceMode(); err != nil {
		return err
	}
	if opts.Interface && opts.GOOS == "linux" {
		if err := opts.CheckIngress(opts.Product.TunName); err != nil {
			name := opts.Product.Name
			store := opts.daemons()
			identity, identityErr := store.LoadNodeInPlace()
			// What the service user wrote says nothing to root of how it ran.
			ran, evidence := false, ""
			if opts.rewrites {
				ran, evidence = opts.ranAsRoots(ctx, identity.NodeID)
			} else {
				ran, evidence = store.RanOnInterface()
			}
			because := fmt.Sprintf("last ran in interface mode (%s)", evidence)
			switch {
			case opts.RequireIngressFilter:
				return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
					"%w: %v, and this daemon is to run only behind it (%s). Nothing was installed",
					ErrNoIngressFilter, err, requireFilterFlag))
			case identityErr != nil || opts.ReplaceIdentity:
				return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
					"%w: %v. Nothing was installed and the head was not asked. "+
						"A node is not joined in interface mode while that check fails: mend what it names, "+
						"or run the node in userspace mode, with `%s serve --userspace`, now and every time after",
					ErrNoIngressFilter, err, name))
			case !ran && !opts.AllowUnfilteredInterface:
				return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
					"%w: %v, and nothing says %s last ran in interface mode: %s. Nothing was installed. "+
						"If it has run in userspace mode, run it that way, with `%s serve --userspace`. "+
						"If it did run in interface mode, mend what the check names and install again. "+
						"Failing both, `%s install %s` installs it to start in interface mode without the filter",
					ErrNoIngressFilter, err, opts.Label, evidence, name, name, allowUnfilteredFlag))
			case !ran:
				because = fmt.Sprintf("is installed to start whatever is known of how it last ran (%s)", allowUnfilteredFlag)
			}
			// The check is stricter than the daemon: where the kernel has
			// table owners the daemon is behind its second table for some of
			// what the check refuses. So what is promised here is the worst
			// of it, and where to read which it is.
			fmt.Fprintf(opts.Out, "WARNING: %v: %v. %s %s and will start. Where it then has no table of the filter's at all, "+
				"traffic for the overlay's addresses is accepted from every interface; `%s status` says which it is\n",
				ErrNoIngressFilter, err, opts.Label, because, name)
		}
	}

	defer d.close()
	if err := d.settles(ctx, runner); err != nil {
		return err
	}
	p, unit, text, previous, hadUnit, changed, goes, staged := d.p, d.unit, d.text, d.previous, d.hadUnit, d.changed, d.goes, d.staged
	stops := d.stops()
	if stops {
		// A daemon that runs on another directory than its unit names is
		// stopped by an install with nothing to stage, which restarts it.
		if err := opts.lockAnswers(ctx, runner, p, hadUnit); err != nil && (staged != nil || !errors.Is(err, ErrDaemonElsewhere)) {
			return err
		}
	}

	var placed bool
	if opts.PlaceBinary != "" {
		if placed, err = placeBinary(ctx, opts); err != nil {
			return err
		}
	}

	// The state directory is there before the daemon is stopped, a first
	// install's included, and so is the account the daemon is to run as: a
	// machine that cannot make them refuses with the daemon running. Nothing the
	// daemon opens is given yet. The enrolment is staged in it later, which sets
	// the mode it is kept at (state.Store.StageEnrollment).
	//
	// With no daemon to stop there is nothing to give of what the daemon opens,
	// and what else is the client's own is given here.
	//
	// Where nothing is staged the directory is there already, since what was
	// read was read in it, but for a machine that may be unenrolled.
	makeState := staged != nil || opts.AllowUnenrolled
	if stops {
		if err = opts.makeStateDir(ctx, runner, p, makeState); err == nil {
			err = opts.makeLogDir(ctx, p)
		}
	} else {
		err = opts.makeDirectories(ctx, runner, p, makeState)
	}
	if err != nil {
		return err
	}

	writeUnit := func() error {
		if err := os.MkdirAll(filepath.Dir(p.unitPath), 0o755); err != nil {
			return fmt.Errorf("supervise: creating %s: %w", filepath.Dir(p.unitPath), err)
		}
		// 0644: launchd refuses a plist anyone but root can write, and systemd
		// expects the same of a unit.
		err := placeUnit(p.unitPath, []byte(text), 0o644, hadUnit)
		if late := (unsynced{}); errors.As(err, &late) {
			fmt.Fprintf(opts.Out, "note: %s is written, and its directory could not be put on disk: %v. A machine that loses its power now may come back with the unit it had\n", p.unitPath, late.error)
			return nil
		}
		if err != nil {
			return fmt.Errorf("supervise: writing %s: %w", p.unitPath, opts.meanwhile(p.unitPath, err))
		}
		return nil
	}

	wrote := written{unit: p.unitPath, hadUnit: hadUnit, changed: changed, placed: placed, binary: unit.BinaryPath, later: writeUnit, goes: goes}
	if stops {
		var done *stagedDone
		if staged != nil {
			done, err = installStaged(ctx, opts, runner, p, *staged, wrote)
		} else {
			done, err = installChanged(ctx, opts, runner, p, wrote)
		}
		if done == nil {
			return err
		}
		// The daemon was started. What was done is said, and then
		// what was not (the person's copy that could not be cleared).
		if placed {
			fmt.Fprintf(opts.Out, "placed this binary at %s\n", unit.BinaryPath)
		}
		fmt.Fprintf(opts.Out, "wrote %s\n", p.unitPath)
		sayFilterFlags(opts, unit, string(previous))
		for _, line := range done.lines {
			fmt.Fprintln(opts.Out, line)
		}
		fmt.Fprintf(opts.Out, "state %s, logs %s\n", opts.StateDir, opts.LogDir)
		if opts.GOOS == "linux" && unit.stateInTmp() {
			fmt.Fprintf(opts.Out, "the service runs without a private /tmp, because its state is kept there (%s)\n", opts.StateDir)
		}
		for _, note := range done.notes {
			fmt.Fprintf(opts.Out, "note: %s\n", note)
		}
		for _, argv := range done.ran {
			fmt.Fprintf(opts.Out, "ran %s\n", strings.Join(argv, " "))
		}
		switch {
		case done.wasUp && staged == nil && goes.unit:
			fmt.Fprintf(opts.Out, "stopped %s before its unit was written and started it after, as %s\n", opts.Label, goes.account())
		case done.wasUp && staged == nil:
			fmt.Fprintf(opts.Out, "stopped %s before %s was given to %s and started it after, by the unit just written\n", opts.Label, opts.StateDir, goes.account())
		case done.wasUp:
			fmt.Fprintf(opts.Out, "stopped %s before anything in %s was changed and started it after, so it comes up on the enrollment just staged and nothing was changed under a daemon that was running\n", opts.Label, opts.StateDir)
		}
		fmt.Fprintf(opts.Out, "%s is now supervised and will come back after a reboot, a crash and a binary swap\n", opts.Label)
		if kept := opts.keptOut(ctx, filepath.Base(p.unitPath)); kept != nil {
			return errors.Join(kept, err)
		}
		return err
	}

	if err := opts.beforeStart(ctx, p, goes, nil); err != nil {
		return fmt.Errorf("%w. %s was not touched, and its unit was not written. Run install again: it does this step again.%s", err, opts.Label, wrote.stays(untouched))
	}
	if err := writeUnit(); err != nil {
		return fmt.Errorf("%w. %s was not touched.%s", err, opts.Label, wrote.stays(untouched))
	}
	wrote.later = nil
	if isLink(opts.StateDir) {
		return fmt.Errorf("supervise: not starting %s on %s: %w. The daemon does not start on a state directory that is named by a link. Nothing was stopped.%s",
			opts.Label, opts.StateDir, state.ErrLinkedDir, wrote.stays(untouched))
	}
	activate, wedged, err := activateUnit(ctx, runner, p, opts.Label, changed || d.behind(), placed, opts.Out)
	if err != nil {
		return err
	}

	if placed {
		fmt.Fprintf(opts.Out, "placed this binary at %s\n", unit.BinaryPath)
	}
	fmt.Fprintf(opts.Out, "wrote %s\n", p.unitPath)
	sayFilterFlags(opts, unit, string(previous))
	fmt.Fprintf(opts.Out, "state %s, logs %s\n", opts.StateDir, opts.LogDir)
	if opts.GOOS == "linux" && unit.stateInTmp() {
		fmt.Fprintf(opts.Out, "the service runs without a private /tmp, because its state is kept there (%s)\n", opts.StateDir)
	}
	for _, argv := range activate {
		fmt.Fprintf(opts.Out, "ran %s\n", strings.Join(argv, " "))
	}
	if placed {
		fmt.Fprintf(opts.Out, "restarted %s, so it runs the binary just placed rather than the one it was started from\n", opts.Label)
	}
	if changed || d.behind() {
		fmt.Fprintf(opts.Out, "restarted %s, so it runs as the unit just written says rather than as the one it was started under\n", opts.Label)
	}
	if wedged {
		fmt.Fprintf(opts.Out, "bootstrapped %s afresh, so the supervisor spawns it again rather than refusing every thirty seconds\n", opts.Label)
	}
	fmt.Fprintf(opts.Out, "%s is now supervised and will come back after a reboot, a crash and a binary swap\n", opts.Label)
	return opts.keptOut(ctx, filepath.Base(p.unitPath))
}

// meanwhile is err, of writing the service's file at unitPath, with what has come to be
// at the path since the install looked, which was left as it is.
func (o Options) meanwhile(unitPath string, err error) error {
	const since = "It came to be there while this install ran, and was left as it is"
	if o.GOOS == "linux" {
		unit := filepath.Base(unitPath)
		switch at, link, nowhere := o.maskOnDisk(unit); {
		case at != unitPath:
		case nowhere != nil:
			return fmt.Errorf("%w: %s. %s. Remove it and run `systemctl daemon-reload`", ErrUnitLeadsNowhere, at, since)
		case link:
			return fmt.Errorf("%w: %s is a link to %s. %s. `systemctl unmask %s` unmasks it", ErrUnitMasked, at, os.DevNull, since, unit)
		}
	}
	if other := o.unitIsAFile(unitPath); other != nil {
		return fmt.Errorf("%w. %s", other, since)
	}
	if errors.Is(err, fs.ErrExist) {
		return fmt.Errorf("%w. %s", err, since)
	}
	return err
}

// noDaemonWithoutUnit is nil unless there is no unit file at unitPath and
// systemd runs a service by that name all the same.
//
// A unit whose file was taken away while its service ran, with systemd then
// told to read its units again, is a service systemd still runs and has no
// unit for. An install over it would write the unit and enable the service,
// which starts nothing, since the service is running: it would say the
// machine is supervised and leave the old daemon on whatever directory, and
// with whatever binary, it was started with, which nothing can now read. So
// with no unit file, systemd is asked whether it runs the service, before
// anything is written, and one that runs is a refusal that says how to stop
// it. It is not restarted here: nothing says whose daemon it is. Not being
// able to ask is a refusal too.
//
// With a unit file there, what is running is the unit's, and an install
// that changes the unit restarts it. Under a root that is not the machine's
// own nobody can be asked, and nobody is (onThisMachine).
func (o Options) noDaemonWithoutUnit(unitPath string) error {
	if _, err := os.Lstat(unitPath); !errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if o.Show == nil && o.onThisMachine() != nil {
		return nil
	}
	unit := filepath.Base(unitPath)
	active, pid, err := o.running(unit)
	if err != nil {
		return fmt.Errorf("there is no unit file at %s, and systemd could not be asked whether it runs a service named %s all the same: %w. Nothing was written", unitPath, unit, err)
	}
	if pid == 0 && (active == "inactive" || active == "failed") {
		return nil
	}
	is := active
	if pid != 0 {
		is = fmt.Sprintf("%s, process %d", active, pid)
	}
	return fmt.Errorf("systemd runs a service named %s already (it is %s), and there is no unit file for it at %s: the file was removed while the service ran. An install would write the unit and leave that daemon running as it was started, on a state directory nothing here can read. Nothing was written. Stop it with `systemctl stop %s`, as root, and run install again", unit, is, unitPath, unit)
}

// ErrUnitMasked is an install refused because the unit is masked: the file
// systemd reads for it is a link to /dev/null, which is how systemd is told
// never to start a service (`systemctl mask`), or an empty file, which it
// takes the same way.
var ErrUnitMasked = errors.New("the unit is masked")

// ErrUnitLeadsNowhere is an install refused because the first file by the
// unit's name, along systemd's load path, is a link that leads nowhere:
// systemd enables no unit by that name while the link is there. It is
// refused before anything is written or stopped (notMasked).
var ErrUnitLeadsNowhere = errors.New("the unit's name is a link that leads nowhere")

// notMasked refuses an install over a unit that is masked on disk, before
// anything is written.
//
// A unit is written by its name, and the name of a masked one is a link to
// /dev/null: the unit's text went through the link and was gone, the file
// read back empty, and the install went on to place the binary, give the
// directories away and stage an enrolment, to fail at the start with
// systemd's own word for it. Somebody masked the service so that it would
// not run, and an install is not what undoes that. It says what does.
//
// What is read is what systemd reads the next time it reads its units: every
// directory of its load path, in its order, for the first file by the unit's
// name (maskOnDisk). That file is a mask when it leads to /dev/null, by that
// spelling or to the same device another way, and when it is empty, which
// systemd takes for a mask as it takes the link. So an empty unit file is
// refused and not written over, wherever it is, the unit's own name in
// /etc/systemd/system included.
//
// It is read whether or not there is a systemd to ask, and on a machine
// systemd runs, systemd is asked as well (notLoadedMasked). Either is a
// refusal, and neither says what the other does. What systemd has loaded is
// what it read last: a mask made by hand under a unit it has loaded, with no
// reload, it still has as loaded, until an install's own daemon-reload has it
// read the mask, after the daemon was stopped and the identity discarded.
// And a mask systemd has loaded stays loaded when its file is gone.
//
// A link that leads nowhere, as the first file by the unit's name, is refused
// as well (ErrUnitLeadsNowhere). It is no mask, and no systemd enables a unit
// by that name while it is there: an install over it stopped the daemon,
// discarded the identity and staged the enrollment, and failed at the start
// with nothing running, and so did the next one.
func (o Options) notMasked(unitPath string) error {
	unit := filepath.Base(unitPath)
	mask, link, nowhere := o.maskOnDisk(unit)
	if nowhere != nil {
		target, _ := os.Readlink(mask)
		why := "nothing is there"
		if !errors.Is(nowhere, fs.ErrNotExist) {
			why = "it cannot be followed (" + errorOf(nowhere) + ")"
		}
		return fmt.Errorf("%w: %s is a link to %q, and %s. It is the first file by the name %s that systemd finds, and systemd enables no unit by that name while it is there: an install would stop what runs, and fail at the start. Nothing was written, and nothing was stopped. Remove %s and run `systemctl daemon-reload`",
			ErrUnitLeadsNowhere, mask, target, why, unit, mask)
	}
	if mask == "" {
		return nil
	}
	is := "an empty file"
	if link {
		is = "a link to " + os.DevNull
	}
	if mask == unitPath {
		return fmt.Errorf("%w: %s is %s, which tells systemd never to start %s. Nothing was written, and nothing was stopped. `systemctl unmask %s` unmasks it",
			ErrUnitMasked, mask, is, unit, unit)
	}
	return fmt.Errorf("%w: %s is %s, and it is the first file by that name systemd finds, which tells it never to start %s. Nothing was written, and nothing was stopped. `systemctl unmask %s` does not reach a mask there on every systemd: remove %s and run `systemctl daemon-reload`",
		ErrUnitMasked, mask, is, unit, unit, mask)
}

// maskOnDisk is the file that masks a unit on disk, with the root it is
// under, and whether it is a link; "" when the unit is not masked there.
//
// It looks where systemd looks, in its order, and stops at the first file by
// the unit's name: a unit in a directory systemd reads earlier outranks a
// mask in a later one, and the other way about.
//
// A link that leads nowhere ends the search too, and is neither: nowhere is
// then why it could not be followed, and path is the link. What systemd makes
// of one depends on the systemd. 239 passes over it when it loads the unit,
// and takes what comes after; 252 and 257 stop at it and have no unit by that
// name at all. Neither enables the unit (`Failed to lookup unit file state:
// Invalid argument` from the one, `Unit file … does not exist` from the
// others), so it is one answer for all of them, and what comes after the link
// is not read.
//
// Under a root that is not this machine's, a link with an absolute target
// that is not there is followed once more from that root, which is where a
// systemd started in it would look.
func (o Options) maskOnDisk(unit string) (path string, link bool, nowhere error) {
	null, nullErr := os.Stat(os.DevNull)
	for _, dir := range unitLoadPath {
		path := filepath.Join(o.Root, dir, unit)
		info, err := os.Lstat(path)
		if err != nil {
			continue
		}
		link := info.Mode()&fs.ModeSymlink != 0
		if link {
			target, err := os.Readlink(path)
			if err == nil && filepath.Clean(target) == os.DevNull {
				return path, true, nil
			}
			if info, err = os.Stat(path); err != nil && o.Root != "" && filepath.IsAbs(target) {
				info, err = os.Stat(filepath.Join(o.Root, target))
			}
			if err != nil {
				return path, true, err
			}
		}
		if nullErr == nil && os.SameFile(info, null) {
			return path, link, nil
		}
		if info.Mode().IsRegular() && info.Size() == 0 {
			return path, link, nil
		}
		return "", false, nil
	}
	return "", false, nil
}

// errorOf is an error from the file system without the call and the path it
// was for: the path is said beside it.
func errorOf(err error) string {
	var perr *fs.PathError
	if errors.As(err, &perr) {
		return perr.Err.Error()
	}
	return err.Error()
}

// maskProperties is what systemd is asked about a unit before an install
// writes it: whether it is masked, and from which file it has it.
var maskProperties = []string{"LoadState", "FragmentPath"}

// notLoadedMasked refuses an install of a unit systemd has as masked,
// wherever the mask is, before anything is written or stopped.
//
// It is the second of two questions. The first is put to the files
// (notMasked) and finds every mask that is on disk now. This one is put to
// systemd and finds what it has loaded: LoadState is `masked` for a link to
// /dev/null or an empty file in any directory of its load path that it read
// the unit from, a mask made for this boot (`systemctl mask --runtime`, in
// /run/systemd/system) among them. An install over a unit systemd has as
// masked used to stop the daemon, discard the identity, stage the
// enrollment, and fail at the start.
//
// systemd answers from what it loaded and does not look at the files again
// to do so: a mask made by hand a moment ago, under a unit it has loaded, is
// not in its answer until it is told to read its units. That is why the
// files are read as well, and first.
//
// Under a root that is not this machine's own (an image being made, a test)
// there is no systemd to ask about the units under it and nobody is asked
// (onThisMachine): there the files are the whole of it. Not being able to
// ask the systemd that runs this machine is a refusal.
func (o Options) notLoadedMasked(unitPath string) error {
	if o.Show == nil && o.onThisMachine() != nil {
		return nil
	}
	unit := filepath.Base(unitPath)
	var answer string
	var err error
	if o.Show != nil {
		answer, err = o.Show(unit, maskProperties)
	} else {
		answer, err = systemctlShow(unit, maskProperties)
	}
	if err != nil {
		return fmt.Errorf("systemd could not be asked whether %s is masked, which is asked before an install writes anything: %w. Nothing was written, and nothing was stopped", unit, err)
	}
	values := map[string]string{}
	for _, line := range strings.Split(strings.TrimSuffix(answer, "\n"), "\n") {
		if name, value, ok := strings.Cut(line, "="); ok {
			values[name] = value
		}
	}
	if values["LoadState"] != "masked" {
		return nil
	}
	// A mask that is on disk was refused before systemd was asked. One that
	// gets here is in what systemd loaded and not in the files: the mask was
	// removed, or a unit was put where systemd reads first, and systemd has
	// not read its units since. The file it has the mask from is said when
	// it names one (an older systemd follows the link and says /dev/null).
	by := ""
	if mask := values["FragmentPath"]; mask != "" && mask != os.DevNull {
		by = ", by " + mask
	}
	return fmt.Errorf("%w: systemd has %s as masked%s, which is how it is told never to start the service, and the files do not say so now: systemd has not read its units since they changed. Nothing was written, and nothing was stopped. Run `systemctl daemon-reload`",
		ErrUnitMasked, unit, by)
}

// ErrUnitDropIn is an install with an enrollment to stage refused because a
// drop-in of the unit sets ExecStart, cannot be read to see that it sets
// none, or is one systemd does not enable the unit with: no file, or a file
// with a section heading that does not end. It is
// refused before anything is written or stopped (dropInsLeaveCommand).
//
// So is any install by root for which a drop-in of the unit sets another User
// than the daemon is to run as (dropInsLeaveUser).
var ErrUnitDropIn = errors.New("a drop-in of the unit is in the way of the install")

// dropInsLeaveCommand is nil unless a drop-in of the unit sets ExecStart, one
// cannot be read to see whether it does, or one of the unit's own is one that
// systemd does not enable the unit with (ownDropInsEnable). It is asked of an
// install that has an enrollment to stage, on Linux, before anything is
// written, whether or not a unit is there yet: a drop-in needs none.
//
// systemd starts the service with what a drop-in's ExecStart says, in place
// of the unit's command or after it. The install writes the unit for the
// directory it was given, puts the enrollment there, discards an identity
// there when it was told to, and starts the service: what then runs is the
// drop-in's command, on whatever directory that names, and the summary said
// the service was supervised. A service that is running was caught by the
// command line of its process (startedOn). One that is stopped has no
// process, and went through.
//
// The drop-ins are read as systemd reads them, and no others: the files it
// would pick along its load path, under Options.Root as well, each by its
// own rules for a line, a section and a key (dropInsSetNoExecStart). A
// refusal for a file systemd does not read, or for a key where systemd does
// not read it as one, would have a person take apart a machine that is in
// order.
//
// Where systemd can be asked, it is then asked which drop-ins it has read,
// and any that the files did not give is read the same way
// (loadedDropInsSetNoExecStart): systemd reads the drop-ins of every name
// the unit has, and only it knows the names. Where it cannot be asked (the
// units are under another root than this machine's), a drop-in under
// another name of the unit is not found. Nor is one that systemd will read
// by a name the unit does not have yet: a link that gives the unit a second
// name, made where systemd has not read its units since, or where no unit
// is loaded at all.
//
// An install with nothing to stage is not asked: it changes nothing in the
// state directory.
func (o Options) dropInsLeaveCommand(unitPath string) error {
	unit := filepath.Base(unitPath)
	read, err := dropInsSetNoExecStart(o.Root, unit)
	if err == nil {
		err = ownDropInsEnable(o.Root, unit)
	}
	if err == nil {
		err = o.loadedDropInsSetNoExecStart(unit, read)
	}
	switch {
	case err == nil:
		return nil
	case errors.Is(err, errDropInsUnasked):
		// Plain, as systemd not answering is everywhere else in an install.
		return fmt.Errorf("supervise: of the unit %s, %w. That is asked before an install with an enrollment writes anything. Nothing was written, and nothing was stopped", unit, err)
	case errors.Is(err, errDropInNoFile), errors.Is(err, errDropInHeading):
		remedy := "Remove the drop-in"
		if errors.Is(err, errDropInHeading) {
			remedy = "End the heading, or remove the drop-in"
		}
		return fmt.Errorf("supervise: %w: of the unit %s, %v. `systemctl enable` refuses a unit with such a drop-in, so an install that stopped the service could not start it again. "+
			"Nothing was written, and nothing was stopped. %s, run `systemctl daemon-reload`, and run the install again",
			ErrUnitDropIn, unit, err, remedy)
	}
	return fmt.Errorf("supervise: %w: of the unit %s, %v. systemd starts the service with what a drop-in's ExecStart says, whatever the unit says, "+
		"so an install that put an enrollment in %s and started the service could not say which daemon it had started, or on which directory. "+
		"Nothing was written, and nothing was stopped. Remove the drop-in, or take ExecStart out of it and make it readable, run `systemctl daemon-reload`, and run the install again",
		ErrUnitDropIn, unit, err, o.StateDir)
}

// dropInsLeaveEnable is the part of dropInsLeaveCommand that is asked of an
// install that stops the service with no enrollment to stage: nil unless a
// drop-in of the unit's own is one that systemd does not enable the unit with.
func (o Options) dropInsLeaveEnable(unitPath string) error {
	unit := filepath.Base(unitPath)
	err := ownDropInsEnable(o.Root, unit)
	if !errors.Is(err, errDropInNoFile) && !errors.Is(err, errDropInHeading) {
		return nil
	}
	return fmt.Errorf("supervise: %w: of the unit %s, %v. `systemctl enable` refuses a unit with such a drop-in, so an install that stopped the service could not start it again. "+
		"Nothing was written, and nothing was stopped. Remove or mend the drop-in, run `systemctl daemon-reload`, and run the install again",
		ErrUnitDropIn, unit, err)
}

// ErrUnitElsewhere is an install refused because the service that is
// installed runs the daemon on another state directory than the one the
// install was given, and the install has an enrollment to put in the one it
// was given.
var ErrUnitElsewhere = errors.New("the installed service runs on another state directory")

// unitRunsOn reads, from the unit that is installed, whether it runs the
// daemon on the state directory this install was given, for an install that
// has an enrollment to stage. A unit that runs it on another is a refusal
// (ErrUnitElsewhere), made before anything is written.
//
// An install writes the unit for the directory it is given, and one that
// stages stops the daemon and starts it again. With the daemon running on A,
// where the device's identity is, and the install given B, that stops the
// device and starts a daemon on B: on the enrollment, when all goes well, and
// on an empty directory when a later step refuses, with the identity in A
// run by nothing and nothing said of A at all. `6net install` asks more than
// this of the installed service before it calls here; a program that calls
// Install itself has nothing else that does.
//
// A unit that reads back as one the renderers wrote names its directory, and
// the answer is that directory's: true when it is the one given, by this path
// or by another that leads to it, and a refusal when it is another.
//
// A unit that does not read back is not taken for one that says nothing. A
// wrong refusal costs a person a look at their unit; a wrong reading stops a
// service that runs another device (systemdUnitStateDir). Its text is read
// for every `--state-dir` it names (namedStateDirs), and it is:
//
//   - gone on with, when it names exactly one and that is the directory
//     given. A unit a release before this one wrote is such a unit where it
//     does not read back (a `$` it did not double, a property list this
//     program now writes otherwise);
//   - refused (ErrUnitElsewhere), when it names exactly one and that is
//     another directory;
//   - refused, when it names none, or several, or one that cannot be read for
//     certain, and the service is up: something runs, and nothing says on
//     what. When the service is not up there is nothing to stop, and the
//     install goes on.
//
// And the file is half of it, as it is for every other command that reads a
// unit: what runs is what systemd started, which is the file's command only
// if nothing was changed since. So whenever the file names the directory
// given, a daemon the service has running must have been started on that
// directory too (startedOn), or it is a refusal.
func unitRunsOn(ctx context.Context, opts Options, runner Runner, p platform, text string) error {
	dir, reads := "", false
	if opts.GOOS == "darwin" {
		if named, err := launchdStateDir(text); err == nil {
			dir, reads = named, true
		}
	} else if c, err := systemdCommand(strings.TrimPrefix(text, byteOrderMark)); err == nil {
		dir, reads = c.dir, true
	}
	if !reads || !filepath.IsAbs(dir) {
		dirs, certain := namedStateDirs(opts.GOOS, text)
		if !certain || len(dirs) != 1 {
			return opts.unreadUnit(ctx, runner, p, dirs, certain)
		}
		dir = dirs[0]
	}
	same, err := sameDirectory(filepath.Clean(dir), opts.StateDir)
	if err != nil {
		return fmt.Errorf("supervise: %s runs the daemon on %s, and whether that is %s, where this install has an enrollment to put, cannot be told: %w. Nothing was written, and nothing was stopped",
			p.unitPath, dir, opts.StateDir, err)
	}
	if !same {
		return fmt.Errorf("supervise: %w: %s runs the daemon on %s, and this install was given %s, with an enrollment to put there. "+
			"It would stop the daemon on %s and start one on %s, and whatever device is in %s would have nothing running it. "+
			"Nothing was written, and nothing was stopped. Run the install with the state directory the service runs on, or uninstall the service first if this machine is to run on %s instead",
			ErrUnitElsewhere, p.unitPath, dir, opts.StateDir, dir, opts.StateDir, dir, opts.StateDir)
	}
	return opts.startedOn(ctx, p, dir)
}

// unreadUnit is what becomes of an install over a unit that does not read
// back and names no one state directory: nil when its service is not up, so
// that there is nothing an install would stop, and a refusal when it is, or
// when that cannot be asked.
func (o Options) unreadUnit(ctx context.Context, runner Runner, p platform, dirs []string, certain bool) error {
	names := "names no --state-dir"
	switch {
	case !certain:
		names = "names its --state-dir in a way that cannot be read for certain"
	case len(dirs) > 1:
		names = fmt.Sprintf("names --state-dir %d times (%s)", len(dirs), strings.Join(dirs, ", "))
	}
	what := fmt.Sprintf("supervise: %s is not a unit this program wrote, and %s, so the state directory its service runs on cannot be read from it", p.unitPath, names)
	if o.GOOS == "linux" && o.Show == nil && o.onThisMachine() != nil {
		return fmt.Errorf("%s; and under %s nobody can be asked whether that service is running. "+
			"An install with an enrollment to put in %s would write the unit over for that directory. Nothing was written. Remove the unit, and run the install again",
			what, o.Root, o.StateDir)
	}
	up, err := serviceUp(ctx, o, runner, p, true)
	if err != nil {
		return fmt.Errorf("%s; and %w. Nothing was written, and nothing was stopped", what, err)
	}
	if !up {
		return nil
	}
	return fmt.Errorf("%s; and that service is running, or on its way to it. "+
		"An install with an enrollment to put in %s would stop it, write the unit over for that directory, and start a daemon there: a device it runs on another directory would have nothing running it, and nothing would say so. "+
		"Nothing was written, and nothing was stopped. Run the install with the service stopped (`%s`), which is to say that what it ran is not wanted, or uninstall it first",
		what, o.StateDir, strings.Join(p.stop[0], " "))
}

// startedOn is nil unless the installed service has a daemon running that
// was started on another directory than dir, the one its unit file names and
// this install was given.
//
// The unit file says what the service is started with next. What is running
// was started with what systemd had loaded then: a unit edited since, with
// or without a reload, or a drop-in that sets ExecStart, leaves the file
// naming one directory and a daemon running on another. The lock is asked of
// the directory the install was given, and the stop is of whatever runs, so
// an install that went by the file alone stopped a daemon on a directory it
// never looked at. systemd is asked for the service's process, and the
// command that process was started with is read: it names the directory
// (startedStateDir), which must be the one in hand.
//
// It is asked on Linux, of the systemd that runs this machine. launchd
// cannot be asked what a job was started with, and is not.
func (o Options) startedOn(ctx context.Context, p platform, dir string) error {
	if o.GOOS != "linux" || (o.Show == nil && o.onThisMachine() != nil) {
		return nil
	}
	unit := filepath.Base(p.unitPath)
	nothing := "Nothing was written, and nothing was stopped"
	_, pid, err := o.running(unit)
	if err != nil {
		return fmt.Errorf("supervise: systemd could not be asked whether %s has a daemon running, which is held to its unit file before an install with an enrollment to stage stops it: %w. %s", unit, err, nothing)
	}
	if pid == 0 {
		return nil
	}
	argv, err := o.process(ctx, pid)
	if err != nil {
		return fmt.Errorf("supervise: %s is running (process %d), and the command that process was started with cannot be read, so it cannot be held to %s: %w. %s", unit, pid, p.unitPath, err, nothing)
	}
	restart := fmt.Sprintf("Restart the service (`systemctl restart %s`), so that it runs what its unit says, or stop it, and run the install again", strings.TrimSuffix(unit, ".service"))
	on, named := startedStateDir(argv)
	if !named {
		return fmt.Errorf("supervise: %s names the state directory %s, and the daemon that is running (process %d) was started with another command, which names no one directory (%s): the unit was changed after that daemon was started, or a drop-in starts something else. %s. %s",
			p.unitPath, dir, pid, terminal.Text(strings.Join(argv, " ")), nothing, restart)
	}
	same, err := sameDirectory(filepath.Clean(on), filepath.Clean(dir))
	if err != nil {
		return fmt.Errorf("supervise: %s is running (process %d) on %s, and whether that is %s, which its unit names, cannot be told: %w. %s", unit, pid, terminal.Text(on), dir, printable{err}, nothing)
	}
	if !same {
		return fmt.Errorf("supervise: %w: %s names %s, and the daemon that is running (process %d) was started on %s: the unit was changed after that daemon was started, or a drop-in starts it on another directory. "+
			"This install would stop that daemon and start one on %s, and whatever device is in %s would have nothing running it. %s. %s",
			ErrUnitElsewhere, p.unitPath, dir, pid, terminal.Text(on), o.StateDir, terminal.Text(on), nothing, restart)
	}
	return nil
}

// printable is an error that is printed without the terminal's controls, for
// one whose text has a path in it that somebody else wrote. It is still the
// error it was (errors.Is, errors.As).
type printable struct{ error }

func (e printable) Error() string { return terminal.Text(e.error.Error()) }
func (e printable) Unwrap() error { return e.error }

// stateDirFlag reads one word of a command for the flag that names the state
// directory. Go's flag package takes one dash for two, so `-state-dir` is the
// same flag as `--state-dir`, and the daemon runs on the last one given. flag
// is true when the word is the flag; dir is the directory when the word
// carries it after `=`, and inline says that it does.
func stateDirFlag(word string) (dir string, inline, flag bool) {
	word, dashed := strings.CutPrefix(word, "-")
	if !dashed {
		return "", false, false
	}
	word = strings.TrimPrefix(word, "-")
	if word == "state-dir" {
		return "", false, true
	}
	if dir, ok := strings.CutPrefix(word, "state-dir="); ok {
		return dir, true, true
	}
	return "", false, false
}

// startedStateDir is the one directory a daemon's command line names after
// `--state-dir`, in any spelling (stateDirFlag), when it names exactly one
// and that is an absolute path.
func startedStateDir(argv []string) (string, bool) {
	var dirs []string
	for i := 0; i < len(argv); i++ {
		dir, inline, flag := stateDirFlag(argv[i])
		if !flag {
			continue
		}
		if !inline {
			if i++; i >= len(argv) {
				return "", false
			}
			dir = argv[i]
		}
		dirs = append(dirs, dir)
	}
	if len(dirs) != 1 || !filepath.IsAbs(dirs[0]) {
		return "", false
	}
	return dirs[0], true
}

// namedStateDirs reads the text of a unit that does not read back as one
// this program wrote, for every directory it names after `--state-dir`, in
// any spelling: the flag and the directory as two words, or as one with `=`
// between, and with one dash or two (stateDirFlag).
//
// certain is false when the text has a `-state-dir` that is not one of
// those, or a directory after it that cannot be read for certain: one that is
// not an absolute path, or has in it what the supervisor would put something
// else for (a systemd specifier, a variable). Every `-state-dir` in the text
// counts, wherever it stands, a comment included: a unit that says it twice
// is one this does not claim to understand. The one place it may stand
// besides is in the directory itself (`/srv/6net-state-dir`), where it is
// counted with the flag that names it.
func namedStateDirs(goos, text string) (dirs []string, certain bool) {
	const flagName = "-state-dir"
	var words [][]string
	if goos == "darwin" {
		strs, ok := plistStrings(text)
		if !ok {
			return nil, false
		}
		words = [][]string{strs}
	} else {
		// systemd joins a line that ends in a backslash to the next.
		for _, line := range strings.Split(strings.ReplaceAll(text, "\\\n", " "), "\n") {
			if !strings.Contains(line, flagName) {
				continue
			}
			split, ok := systemdWords(line)
			if !ok {
				return nil, false
			}
			words = append(words, split)
		}
	}
	found := 0
	for _, line := range words {
		for i := 0; i < len(line); i++ {
			dir, inline, flag := stateDirFlag(line[i])
			switch {
			case flag && !inline:
				if i+1 >= len(line) {
					return nil, false
				}
				i++
				dir = line[i]
			case flag:
			case strings.Contains(line[i], flagName):
				return nil, false
			default:
				continue
			}
			found++
			if goos != "darwin" {
				var ok bool
				if dir, ok = systemdPlain(dir); !ok {
					return nil, false
				}
			}
			if !filepath.IsAbs(dir) || strings.Contains(dir, "-"+flagName) {
				return nil, false
			}
			found += strings.Count(dir, flagName)
			dirs = append(dirs, dir)
		}
	}
	// One that is in the text and in no word that was read: in a key, a
	// comment of a property list, an attribute.
	if found != strings.Count(text, flagName) {
		return nil, false
	}
	return dirs, true
}

// systemdWords splits a line of a unit into words as systemd does, as far as
// that can be done for certain: at white space, with a word or a part of one
// in single or double quotes kept whole, and a backslash before a quote, a
// space or another backslash taken for that character. Any other escape, and
// a quote that does not end, is not read.
func systemdWords(line string) ([]string, bool) {
	var words []string
	var word strings.Builder
	in, quote := false, byte(0)
	for i := 0; i < len(line); i++ {
		c := line[i]
		switch {
		case c == '\\':
			if i++; i >= len(line) || !strings.ContainsRune(`\"' `, rune(line[i])) {
				return nil, false
			}
			word.WriteByte(line[i])
			in = true
		case quote != 0:
			if c == quote {
				quote = 0
			} else {
				word.WriteByte(c)
			}
		case c == '"' || c == '\'':
			quote, in = c, true
		case c == ' ' || c == '\t':
			if in {
				words = append(words, word.String())
				word.Reset()
				in = false
			}
		default:
			word.WriteByte(c)
			in = true
		}
	}
	if quote != 0 {
		return nil, false
	}
	if in {
		words = append(words, word.String())
	}
	return words, true
}

// systemdPlain is a word of a command as systemd hands it to the program:
// `%%` is a percent sign and `$$` a dollar sign. A `%` that is not doubled is
// a specifier, and a `$` that starts the word, or stands before `{`, is a
// variable: systemd puts something else there, and the word is not read. A
// `$` anywhere else in a word is itself, which is how a release before this
// one wrote it.
func systemdPlain(word string) (string, bool) {
	var out strings.Builder
	for i := 0; i < len(word); i++ {
		c := word[i]
		next := byte(0)
		if i+1 < len(word) {
			next = word[i+1]
		}
		switch {
		case (c == '%' || c == '$') && next == c:
			i++
		case c == '%':
			return "", false
		case c == '$' && (i == 0 || next == '{'):
			return "", false
		}
		out.WriteByte(c)
	}
	return out.String(), true
}

// plistStrings is the text of every <string> of a property list, in the
// order they stand, or false for one that is not XML.
func plistStrings(plist string) ([]string, bool) {
	d := xml.NewDecoder(strings.NewReader(plist))
	var strs []string
	for {
		token, err := d.Token()
		if errors.Is(err, io.EOF) {
			return strs, true
		}
		if err != nil {
			return nil, false
		}
		start, ok := token.(xml.StartElement)
		if !ok || start.Name.Local != "string" {
			continue
		}
		var text string
		if err := d.DecodeElement(&text, &start); err != nil {
			return nil, false
		}
		strs = append(strs, text)
	}
}

// lockAnswers asks, before an install that stages an enrollment writes or
// stops anything, what the state directory's lock would answer when it comes
// to take it, without taking it (state.Unoccupied).
//
//   - A file system that takes no locks (state.ErrNoLocks, exit code Usage):
//     refused here. Found only at the lock, it was found after the daemon had
//     been stopped, and the daemon was started again for nothing.
//   - A directory that is held, with the installed service having no process:
//     something else runs the device, a daemon started by hand or a command.
//     Refused here as busy (state.ErrBusy, exit code Temporary). A caller
//     that tries again does so every few seconds for as long as that program
//     runs, and each try used to write the unit again and give the directory
//     and everything in it to the service's account, under a daemon whose
//     files they were. A service between two starts has no process and
//     holds nothing (serviceHasProcess): it is that program's refusal that
//     put it there, every two seconds, and an install that took "on its way
//     to a daemon" for "running" went on each time.
//   - A directory that is held, with a service that cannot be asked about:
//     refused as busy too. Held is known, and by whom is not.
//   - A directory that is held, with the installed service running a
//     process: its daemon holds it, which is as it should be. The install
//     goes on, stops it, and takes the lock then.
//   - A directory that is free, or not there: the install goes on.
//
// Where systemd can be asked for the service's process by its number, the
// last two are held to more than that, on what the system's lock table
// says and on nothing less (daemonHasIt).
func (o Options) lockAnswers(ctx context.Context, runner Runner, p platform, hadUnit bool) error {
	free, err := state.Unoccupied(o.StateDir)
	if err != nil {
		return fmt.Errorf("supervise: asking whether the state directory is free, before anything is written: %w. %s", err, nothingInstalled)
	}
	if o.asksForDaemon(hadUnit) {
		return o.daemonHasIt(p, free)
	}
	if free {
		return nil
	}
	has, err := serviceHasProcess(ctx, o, runner, p, hadUnit)
	if err != nil {
		return o.heldAndUnasked(err)
	}
	if has {
		return nil
	}
	return o.heldByAnother(nothingInstalled)
}

// nothingInstalled is what a refusal made at the lock says was done. The
// question itself leaves a lock file in a state directory that had none
// (state.Unoccupied), empty, since who only asks writes nothing in it, and the
// daemon's to use. So "nothing was
// written" is said of the installation and not of the machine.
const nothingInstalled = "Nothing of the installation was written, and nothing was stopped: the one thing this may have left is the state directory's empty lock file (.lock), where it had none"

// heldAndUnasked is the refusal for a directory that is held when the
// supervisor could not be asked whether the service has a process.
func (o Options) heldAndUnasked(err error) error {
	return exitcodes.Wrap(exitcodes.Temporary, fmt.Errorf("supervise: %s: %w. Whether it is the installed service's daemon that holds it is not known: %v. %s. Run install again once the directory is free, or the service can be asked about",
		o.StateDir, state.ErrBusy, err, nothingInstalled))
}

// heldByAnother is the refusal for a directory that is held while the
// installed service has no process. It names who the lock table says took the
// lock, where it names anyone. nothing is what it says was done.
func (o Options) heldByAnother(nothing string) error {
	var who []string
	for _, h := range o.holders(o.StateDir) {
		who = append(who, holderNamed(h).String())
	}
	took := ""
	if len(who) > 0 {
		took = "The system's lock table names " + strings.Join(who, " and ") + " as what took its lock. "
	}
	return exitcodes.Wrap(exitcodes.Temporary, fmt.Errorf("supervise: %s: %w. It is not the installed service, which has no process running. %s%s. Run install again once the directory is free",
		o.StateDir, state.ErrBusy, took, nothing))
}

// asksForDaemon says whether systemd can be asked for the process of the
// service that is installed: on Linux, where there is a unit, of the systemd
// that runs this machine (or of what stands in for it).
func (o Options) asksForDaemon(hadUnit bool) bool {
	return o.GOOS == "linux" && hadUnit && (o.Show != nil || o.onThisMachine() == nil)
}

// daemonHasIt is lockAnswers where the service's process is known by its
// number: nil unless the system's lock table shows that the directory, or
// the service's daemon, is another's.
//
// The unit names the directory this install was given, and the daemon was
// started with that name (unitRunsOn, startedOn). A name says where a path
// leads now and not where it led when the daemon started: a link in it made
// to lead to another directory since leaves the daemon on the one it led to
// before, which is where the device is. The install then stopped that
// daemon, staged its enrollment in the directory the name leads to now, and
// started a daemon there, and the device was left with nothing running it
// and nothing said of it. What a name cannot be made to do is hold the
// daemon's lock.
//
// A refusal is made on what the lock table shows, and on nothing less. A
// daemon that takes no lock is a daemon all the same: `6net serve` has held
// its directory since before client/v0.3.2, and the other ways a program
// runs a device (sixnet/join, the egress modes, sixnet/embedded, and
// 6net-gateway) took none at client/v0.3.3. A service with such a daemon
// over a directory that nothing holds is what an install has always gone on
// over, and it goes on.
//
//   - The service has a daemon and nothing holds the directory: the install
//     goes on, unless the table names a process of the service as holding
//     another directory (heldElsewhere). Then the daemon is on that one, and
//     it is a refusal (ErrDaemonElsewhere) that names it.
//   - The service has a daemon and the directory is held: the table is asked
//     by whom (state.Holders). When it names nobody, or a process that is
//     the service's or may be (belongs), the install goes on, stops the
//     daemon and takes the lock then. When every process it names is known
//     to be no process of the service, the directory is another program's:
//     refused as busy, where the install used to stop the daemon and find
//     the directory held after.
//   - The same, where root's daemon runs beside a lock on the directory itself
//     (state.PassedOver). An install passes no lock over, so it is refused as
//     busy where no process of the service has that lock (onTheDirectory). One that
//     took it and has ended, and handed its open directory on, is none either: the
//     daemon takes both locks itself, and has the lock file alone.
//   - The service has no daemon: free goes on, and held is another
//     program's, as before.
//
// The lock is not asked again here, and nothing is waited for. A daemon
// that systemd has only just started may not have taken its directory yet:
// that is a directory nothing holds, and the install goes on. Asking takes
// the lock for a moment, and a daemon that comes for its directory in that
// moment ends busy, so it is asked once, where lockAnswers asks.
//
// What this does not catch: a link made to lead elsewhere under a daemon
// that takes no lock, or one the table does not name for the reader (a
// process in another process namespace, a file system that reports another
// device for a file than the one it is locked by, a machine with no such
// table). There the names are all there is, as before.
func (o Options) daemonHasIt(p platform, free bool) error {
	unit := filepath.Base(p.unitPath)
	service := strings.TrimSuffix(unit, ".service")
	_, pid, err := o.running(unit)
	if err != nil {
		asked := fmt.Errorf("systemd could not be asked whether %s has a process: %w", unit, err)
		if !free {
			return o.heldAndUnasked(asked)
		}
		// A plain failure, as the same failure is everywhere else in an
		// install (loaded, serviceHasProcess): systemd not answering is not
		// a directory that will be free in a moment.
		return fmt.Errorf("supervise: %w, so whether the service has a daemon, and on which directory, is not known. %s", asked, nothingInstalled)
	}
	switch {
	case pid == 0 && free:
		return nil
	case pid == 0:
		return o.heldByAnother(nothingInstalled)
	}
	if free {
		elsewhere, onAnother := o.heldElsewhere(unit, pid)
		if !onAnother {
			return nil
		}
		return fmt.Errorf("supervise: %s is running (process %d), and %w: nothing holds %s, and the system's lock table names process %d, which is that service's, as holding %s. "+
			"The unit names the directory this install was given, and the path it names it by led to the other when the daemon started. "+
			"This install would stop that daemon and start one on the directory it was given, and the device the daemon runs would have nothing running it. "+
			"%s. Restart the service (`systemctl restart %s`), so that it runs where its unit says, or stop it, and run the install again",
			unit, pid, ErrDaemonElsewhere, o.StateDir, elsewhere.PID, o.named(elsewhere), nothingInstalled, service)
	}
	return o.anothersBeside(unit, pid, nothingInstalled)
}

// anothersBeside is the refusal for a directory that is held while the service has a
// daemon, main: nil unless every process the lock table names for it is known to be none
// of the service's, or another program waits for it (waiting). It reads, and takes nothing.
// nothing is what it says was done.
func (o Options) anothersBeside(unit string, main int, nothing string) error {
	var locks []state.LockHolder
	if o.Holders == nil { // What stands in for the table does not tell one lock from another.
		locks, _ = o.locksOn(o.StateDir)
	}
	if who := o.waiting(locks, unit, main); len(who) > 0 {
		return exitcodes.Wrap(exitcodes.Temporary, fmt.Errorf("supervise: %s: %w. The system's lock table names %s as waiting for its lock, and that is no process of the installed service: "+
			"it has the directory as soon as the service lets go of it, and an install takes the directory once it has stopped the service. %s. Stop what waits for the directory, and run install again",
			o.StateDir, state.ErrBusy, strings.Join(who, " and "), nothing))
	}
	holders, fileAlone := o.onTheDirectory(locks, unit, main)
	if len(holders) == 0 {
		holders = o.holders(o.StateDir)
	}
	var others []string
	for _, holder := range holders {
		if !(fileAlone && holder.Ended) && o.belongs(unit, main, holder.PID) != notTheServices {
			// The service's own, or not known not to be: the install goes
			// on, and asks the lock again once the service is stopped.
			return nil
		}
		who := fmt.Sprintf("process %d", holder.PID)
		if holder.Command != "" {
			who += " (" + holder.Command + ")"
		}
		if holder.Ended {
			who += ", which has ended since,"
		}
		others = append(others, who)
	}
	if len(others) == 0 {
		// The table names nobody. Held, with a daemon that runs: taken for
		// the daemon's, and the lock is asked again once it is stopped.
		return nil
	}
	said := fmt.Sprintf("The system's lock table names %s as what took its lock, and that is no process of the installed service: "+
		"the service's main process is %d, and what holds the directory was not started by it and is not in its control group. "+
		"An install takes the directory once it has stopped the service, and stopping the service need not end a process that is not the service's. "+
		"%s. Stop what holds the directory, or the service if it is the service that runs it, and run install again",
		strings.Join(others, " and "), main, nothing)
	if elsewhere, onAnother := o.heldElsewhere(unit, main); onAnother {
		said += fmt.Sprintf(". The service's own daemon holds %s (process %d): restart the service (`systemctl restart %s`) so that it runs where its unit says",
			o.named(elsewhere), elsewhere.PID, strings.TrimSuffix(unit, ".service"))
	}
	return exitcodes.Wrap(exitcodes.Temporary, fmt.Errorf("supervise: %s: %w. %s", o.StateDir, state.ErrBusy, said))
}

// onTheDirectory are the processes that locks, which is what the system's lock table has,
// names for the lock on the state directory itself, and not for its lock file alone.
// fileAlone says that a process of the service, whose main process is main, has the file
// and not the directory.
func (o Options) onTheDirectory(locks []state.LockHolder, unit string, main int) (on []state.LockHolder, fileAlone bool) {
	for _, h := range locks {
		if h.PID == 0 || h.Waits {
			continue
		}
		if h.Directory {
			on = append(on, h)
		} else if o.belongs(unit, main, h.PID) == theServices {
			fileAlone = true
		}
	}
	return on, fileAlone
}

// lockedBy is state.LockedBy, or what stands in for it.
func (o Options) lockedBy(dir string) ([]state.LockHolder, error) {
	if locked := o.looks().locked; locked != nil {
		all, err := locked(dir)
		return slices.DeleteFunc(slices.Clone(all), func(h state.LockHolder) bool { return h.Waits }), err
	}
	return state.LockedBy(dir)
}

// waiting are the processes that locks has as waiting for a lock on the state directory,
// and that are known to be none of the service's, whose main process is main.
// They have the directory as soon as the service lets go of it.
func (o Options) waiting(locks []state.LockHolder, unit string, main int) (who []string) {
	for _, h := range locks {
		if h.Waits && h.PID != 0 && o.belongs(unit, main, h.PID) == notTheServices {
			who = append(who, holderNamed(h).String())
		}
	}
	return who
}

// holders are the processes the system's lock table names as holding the
// lock on dir: Options.Holders, or the table itself (state.Holders).
func (o Options) holders(dir string) []state.LockHolder {
	if o.Holders == nil {
		return state.Holders(dir)
	}
	var named []state.LockHolder
	for _, pid := range o.Holders(dir) {
		named = append(named, state.LockHolder{PID: pid, UID: -1})
	}
	return named
}

// loadedState is the supervisor's answer about a label: not held, held and
// spawnable, or held but given up on.
type loadedState int

const (
	notLoaded loadedState = iota
	loadedLive
	loadedWedged
	// unasked is no answer at all: the context the question was put on had
	// ended, so the command that asks was not started, or was ended before
	// it answered. Nothing is known of the label, and least of all that the
	// supervisor does not hold it.
	unasked
)

// probe asks the supervisor about a label. A runner that can hand back what
// the command printed is read for launchd's job state; any other is read for
// its exit status alone, and the page launchctl print answers with — detail
// the person running install did not ask for — is never shown to them.
//
// `launchctl print` fails for a label launchd does not hold, and that failure
// is the answer "not loaded". A command fails on a context that has ended as
// well, before it is started, and that is no answer (unasked): read as "not
// loaded", it ended a wait for a label that launchd still held, and the
// label then went with nothing to load it again.
func probe(ctx context.Context, runner Runner, argv []string) loadedState {
	if r, ok := runner.(outputRunner); ok {
		out, err := r.Output(ctx, argv[0], argv[1:]...)
		switch {
		case err != nil && ctx.Err() != nil:
			return unasked
		case err != nil:
			return notLoaded
		case strings.Contains(out, "job state = spawn failed"):
			return loadedWedged
		default:
			return loadedLive
		}
	}
	if runner.Run(ctx, argv[0], argv[1:]...) != nil {
		if ctx.Err() != nil {
			return unasked
		}
		return notLoaded
	}
	return loadedLive
}

// StopError is an Uninstall whose supervisor refused to stop the daemon. Where the
// error itself is a *StopError, it was returned after everything else Uninstall does had
// been done, so `uninstall` can read it as the note it has always printed. Where the unit
// could not be removed either, the error is that one, with this wrapped in it: that
// errors.As finds a *StopError does not say that the file is gone.
//
// `leave` reads either as a reason not to forget an identity a daemon that may still be
// running holds.
type StopError struct {
	// Failures are the supervisor's own answers, one per command it refused.
	Failures []error
}

func (e *StopError) Error() string {
	notes := make([]string, len(e.Failures))
	for i, f := range e.Failures {
		notes[i] = f.Error()
	}
	return "the supervisor did not stop the daemon: " + strings.Join(notes, "; ")
}

// Uninstall stops the supervision and removes the unit, has the supervisor
// forget it, and stops there.
//
// It deliberately leaves the state directory alone. Uninstalling is "stop
// running this here", and un-enrolling is "this machine is no longer ours" —
// one is a local decision and the other belongs to the organization, and a
// command that quietly did both would make the second one unrecoverable.
//
// On macOS it waits for launchd to let go of the label (awaitStopped), so that
// what a caller does next, restoring the resolver or taking the state directory,
// comes after the daemon and not beside it. systemd's stop returns with the
// daemon gone.
//
// A stop the supervisor refused, or that was not over in the time there is for
// it, is a *StopError, returned last. On Linux a link to another unit at the
// service's path is an *OtherUnitError, returned last too. Any other error ends
// Uninstall where it happened.
//
// The caller's context calls it off until it begins, and not after. One that
// has ended by then is that context's error, with nothing stopped and nothing
// removed. An uninstall that has begun goes to its end, on contexts of its
// own (Finishing): a unit removed from a service that was not stopped, or a
// supervisor that was not told of it, is no place to stop at.
func Uninstall(ctx context.Context, opts Options, runner Runner) error {
	opts = opts.withDefaults()

	p, err := platformFor(opts)
	if err != nil {
		return err
	}

	if err := ctx.Err(); err != nil {
		if cause := context.Cause(ctx); !errors.Is(cause, err) {
			err = fmt.Errorf("%w (%w)", cause, err)
		}
		return fmt.Errorf("supervise: the uninstall was called off before anything was stopped or removed: %w", err)
	}

	if len(p.loaded) > 0 {
		// As UnitInstalled looks: a link that leads to nothing is no plist.
		if _, err := os.Stat(p.unitPath); err != nil {
			return unloadedByNobody(ctx, opts, p, runner)
		}
	}

	if opts.GOOS == "linux" {
		return uninstallSystemd(ctx, opts, p, runner)
	}

	var said error
	for _, argv := range p.deactivate {
		if said = runToItsEnd(ctx, runner, argv); said != nil {
			break
		}
		fmt.Fprintf(opts.Out, "ran %s\n", strings.Join(argv, " "))
	}
	fmt.Fprintf(opts.Out, "waiting for the daemon to be gone, for up to %v\n", unloadGrace)
	// Said and carried on from, whichever it is: the plist is removed all the
	// same, and what a daemon that may still run means is the caller's to judge
	// (StopError).
	note, unstopped := awaitStopped(ctx, runner, opts.Label, p.loaded, said)
	if unstopped != nil {
		note = unstopped.Error()
	}
	if note != "" {
		fmt.Fprintf(opts.Out, "note: %s\n", note)
	}

	clearUnits(p.unitPath)
	if err := os.Remove(p.unitPath); err != nil {
		if !os.IsNotExist(err) {
			return unremoved(p.unitPath, err, unstopped)
		}
		fmt.Fprintf(opts.Out, "no unit at %s\n", p.unitPath)
	} else {
		fmt.Fprintf(opts.Out, "removed %s\n", p.unitPath)
	}

	// Whether the file was removed just now or by a run that stopped there:
	// until the supervisor has read its units again it answers for a unit
	// that is gone. One that will not is said and passed over. What it still
	// holds is then this program's own leftover, which the next command
	// knows for what it is (NoUnitElsewhere).
	for _, argv := range p.forget {
		if err := runToItsEnd(ctx, runner, argv); err != nil {
			fmt.Fprintf(opts.Out, "note: %v\n", err)
			continue
		}
		fmt.Fprintf(opts.Out, "ran %s\n", strings.Join(argv, " "))
	}

	fmt.Fprintf(opts.Out, "%s is left in place — this stops supervising the connector, it does not un-enrol this machine\n", opts.StateDir)
	if unstopped != nil {
		return &StopError{Failures: []error{unstopped}}
	}
	return nil
}

// unremoved is an uninstall that could not remove the service's file at path, which err
// says why, with a stop that was refused before it, if one was.
func unremoved(path string, err error, refused ...error) error {
	err = fmt.Errorf("supervise: removing %s: %w", path, err)
	if refused = slices.DeleteFunc(refused, func(err error) bool { return err == nil }); len(refused) > 0 {
		return fmt.Errorf("%w; and %w", err, &StopError{Failures: refused})
	}
	return err
}

// uninstallSystemd is Uninstall on Linux.
//
// With a unit file, systemd is asked to stop the service and then to disable
// it, the file is removed, and systemd is told to read its units again and to
// drop the record of a failure, which it otherwise keeps for a unit that is
// gone (`systemctl --failed` goes on listing it as not-found). The stop comes
// first and by itself: a disable takes away a unit that is a link, and a
// service systemd has no unit for is stopped without its ExecStopPost, or not
// at all. A disable that fails after it is said and is no error: the service
// is stopped, and the link that enabled it is removed here.
//
// A link to a file that is kept elsewhere is such a unit, and so is one that
// leads nowhere. But a stop goes by what systemd has by the service's name,
// so it is asked first (whose). Where that is another unit's, a stop or a
// disable by the name is one of the other unit: only what is at the path is
// removed, and systemd told. Where systemd does not say, it goes by the path:
// a link to another unit, in a directory systemd loads units from, is taken
// for that one's (otherUnit). And where the path is such a link and systemd
// has not read its units since it came there, systemd still runs the service
// under its own name, and that one is stopped. It is not disabled: the
// disable reads the files, and there the name is the other unit's. Nor is a
// service whose file is kept elsewhere by an installed unit's name
// (disablesAnother). What enabled it is removed here.
//
// With no unit file nothing is stopped. A stop goes by the name, whether or
// not this program can say what it runs, and with the file gone nothing can: on systemd 239 and 257 it stops a daemon whose unit
// was moved away, whatever directory that daemon runs on. So there is no
// service of this program's here, which is said, and is no failure. What is
// still cleared is what an install left that has no file to go with it: the
// link that enabled the service, which this program removes itself when it
// leads where `install` put the unit and leaves when it leads anywhere else
// (systemd is not asked to disable a unit that has no file: what that
// removes differs from one systemd to the next), systemd's memory of the
// unit, and its record of a failure.
//
// Nothing in the state directory is touched, by any of this.
//
// On a machine systemd did not start there is nobody to ask and nothing
// running under it: the unit is a file, and is removed as one.
func uninstallSystemd(ctx context.Context, opts Options, p platform, runner Runner) error {
	name := strings.TrimSuffix(filepath.Base(p.unitPath), ".service")
	_, err := os.Lstat(p.unitPath)
	installed := err == nil
	booted := opts.booted()
	if unitMountedOn(p.unitPath) {
		return fmt.Errorf("the service's file %s is itself a mount point, and cannot be removed: %w. Nothing was stopped, and nothing was removed. Take the mount away", terminal.Text(p.unitPath), unix.EBUSY)
	}

	// run says what it ran, and what the supervisor refused, which is carried on
	// from: the unit is removed all the same.
	run := func(argvs [][]string) (refused []error) {
		for _, argv := range argvs {
			if err := runToItsEnd(ctx, runner, argv); err != nil {
				fmt.Fprintf(opts.Out, "note: %v\n", err)
				refused = append(refused, err)
				continue
			}
			fmt.Fprintf(opts.Out, "ran %s\n", strings.Join(argv, " "))
		}
		return refused
	}

	// other is the unit whose the name is, where that is another.
	var other *OtherUnitError
	var refused []error
	if installed {
		to, err := opts.otherUnit(p.unitPath)
		if err != nil {
			return err
		}
		// A systemd that does not run is one more that does not say.
		id := ""
		if booted {
			id = opts.whose(p.unitPath)
		}
		switch {
		case id == filepath.Base(p.unitPath), id == "" && to == "":
			if !booted {
				break
			}
			// What a refused stop means is the caller's to judge (StopError).
			refused = run(p.stop)
			if !opts.disablesAnother(p.unitPath) {
				run(p.deactivate)
			}
		case id == "":
			other = &OtherUnitError{Unit: to, Unconfirmed: true, linked: true}
		default:
			other = &OtherUnitError{Unit: id, linked: id == to}
		}
	}

	clearUnits(p.unitPath)
	if err := os.Remove(p.unitPath); err != nil {
		if !os.IsNotExist(err) {
			if other != nil {
				return &OtherUnitFailure{Unit: other.Unit, Err: err}
			}
			return unremoved(p.unitPath, err, refused...)
		}
		if installed {
			// A disable takes away a unit that is a link.
			fmt.Fprintf(opts.Out, "systemctl removed %s\n", p.unitPath)
		} else {
			fmt.Fprintf(opts.Out, "no unit at %s\n", p.unitPath)
		}
	} else {
		fmt.Fprintf(opts.Out, "removed %s\n", p.unitPath)
	}

	// The link `systemctl enable` made, when it is still there with no unit
	// for it to lead to. It is removed here, and only when it leads where
	// `install` put the unit, as the system names that: the link is written
	// without the root a test or an image is prepared under. systemd is not
	// asked to: with no unit file, `systemctl disable` on 239 and 257
	// removes a link by this name wherever it leads, and on 252 removes
	// none. One that leads anywhere else is somebody else's, and stays.
	link := filepath.Join(filepath.Dir(p.unitPath), "multi-user.target.wants", filepath.Base(p.unitPath))
	if target, err := os.Readlink(link); err == nil && target == strings.TrimPrefix(p.unitPath, strings.TrimSuffix(opts.Root, "/")) {
		if err := os.Remove(link); err != nil {
			fmt.Fprintf(opts.Out, "note: removing %s: %v\n", link, err)
		} else {
			fmt.Fprintf(opts.Out, "removed %s\n", link)
		}
	}

	if booted {
		// Whether the file was removed just now or by a run that stopped
		// there: until systemd has read its units again it answers for a
		// unit that is gone. A reload that fails is said and passed over.
		// What systemd still holds is then this program's own leftover,
		// which the next command knows for what it is (NoUnitElsewhere).
		if failed := run(p.forget); other != nil && len(failed) > 0 {
			return &OtherUnitFailure{Unit: other.Unit, Err: fmt.Errorf("what was at the service's path was removed, and systemd was not told: %w", failed[0])}
		}
		// And a service that had failed is listed as failed until it is told
		// otherwise, unit or no unit. Only one that is: systemd 239 and 257
		// answer the question for a unit they do not hold with an error.
		if active, _, err := opts.running(filepath.Base(p.unitPath)); err == nil && active == "failed" {
			argv := []string{"systemctl", "reset-failed", name}
			if err := runToItsEnd(ctx, runner, argv); err != nil {
				fmt.Fprintf(opts.Out, "note: %v\n", err)
			} else {
				fmt.Fprintf(opts.Out, "ran %s\n", strings.Join(argv, " "))
			}
		}
	}

	switch {
	case !booted && other != nil:
		fmt.Fprintln(opts.Out, "systemd is not running here, so nothing was stopped")
	case !booted:
		fmt.Fprintln(opts.Out, "systemd is not running here, so there was no service to stop")
	case !installed:
		fmt.Fprintln(opts.Out, "no service is installed, so nothing was stopped")
	}
	fmt.Fprintf(opts.Out, "%s is left in place — this stops supervising the connector, it does not un-enrol this machine\n", opts.StateDir)
	if other != nil {
		other.holder = opts.stillLocked()
		fmt.Fprintf(opts.Out, "note: %v\n", other)
		return other
	}
	if len(refused) > 0 {
		return &StopError{Failures: refused}
	}
	return nil
}

// Finishing is the context for one step of something that has begun and goes
// to its end whatever becomes of its caller. It does not end with ctx. It
// ends finishTime after ctx has, or after the step began when ctx had ended
// before it, so that a step that hangs does not hold a caller who gave up.
// For a caller who has not, it has no limit. The function lets go of it, and
// is called when the step is over.
func Finishing(ctx context.Context) (context.Context, context.CancelFunc) {
	own, cancel := context.WithCancel(context.WithoutCancel(ctx))
	stop := context.AfterFunc(ctx, func() {
		limit := time.NewTimer(finishTime)
		defer limit.Stop()
		select {
		case <-limit.C:
			cancel()
		case <-own.Done():
		}
	})
	return own, func() { stop(); cancel() }
}

// Apart starts a command in a session of its own, and so in a process group of
// its own. A Ctrl-C goes to every process of the group in the foreground of a
// terminal, which a command is in with the program that ran it unless it is
// started so. The terminal is not that session's either, so it does not stop
// the command for writing to it (`stty tostop`), as it does stop one that is
// only in another group.
func Apart() *syscall.SysProcAttr { return &syscall.SysProcAttr{Setsid: true} }

// runToItsEnd runs one command of an uninstall that has begun (Finishing).
// Each has the time for itself: one that took all of it leaves the next, the
// supervisor being told that the unit is gone, its own. And each runs apart
// from the terminal (Apart): a Ctrl-C there is for the caller, and does not
// end what goes to its end.
func runToItsEnd(ctx context.Context, runner Runner, argv []string) error {
	own, done := Finishing(ctx)
	defer done()
	return inOwnSession(runner).Run(own, argv[0], argv[1:]...)
}

// inOwnSession is runner with each of its commands started apart from the
// terminal (Apart).
func inOwnSession(runner Runner) Runner {
	if e, ok := runner.(Exec); ok {
		e.apart = true
		return e
	}
	return runner
}

// unloadedByNobody is Uninstall on launchd when there is no plist.
//
// launchd stops a job by its label, and the plist is the only thing that
// says which state directory a job of this label runs. With none, a job that
// is loaded all the same (its plist removed by hand, or loaded from a file
// somewhere else) is one nothing here can tie to the directory in hand, so
// it is not booted out: it is said to be there, with the command that stops
// it, for the person who knows what it is. systemd is asked the same thing
// before an uninstall gets this far (NoUnitElsewhere).
func unloadedByNobody(ctx context.Context, opts Options, p platform, runner Runner) error {
	fmt.Fprintf(opts.Out, "no unit at %s\n", p.unitPath)
	held := probe(ctx, runner, p.loaded)
	if held == unasked {
		return fmt.Errorf("no plist was found at %s, and launchd could not be asked whether it has a job loaded by this label all the same (%s): %w. Nothing was stopped, and nothing was removed", p.unitPath, opts.Label, context.Cause(ctx))
	}
	if held != notLoaded {
		stop := strings.Join(p.deactivate[0], " ")
		return fmt.Errorf("no plist was found at %s, and launchd has a job loaded by this label all the same (%s). Nothing says which state directory that job runs, so it was not stopped, and nothing was removed. If it is this connector's, stop it with `sudo %s`", p.unitPath, opts.Label, stop)
	}
	clearUnits(p.unitPath)
	fmt.Fprintf(opts.Out, "%s is left in place — this stops supervising the connector, it does not un-enrol this machine\n", opts.StateDir)
	return nil
}

// sourceStateDir is the directory the handoff takes the enrollment out of.
//
// The documented flow is `6net join --file` as the person, then `sudo
// 6net install` — and sudo resets HOME on very nearly every system. So
// state.DefaultDir() called inside the install answers with root's config
// directory, and the enrollment the person just earned is not in it: the
// advertised flow would refuse a machine that is in fact enrolled, on its first
// contact with anybody.
//
// $SUDO_USER is sudo's record of who typed it, and the answer is the directory
// state.DefaultDir() would have computed for that account: the same
// precedence, rooted at their home. Two things outrank the guess — an explicit
// --source-state-dir, and $SIXNET_STATE_DIR, which only reaches a command
// through sudo if someone passed it through deliberately.
func sourceStateDir(o Options) (string, error) {
	if o.SourceStateDir != "" {
		return o.SourceStateDir, nil
	}
	invoker := os.Getenv("SUDO_USER")
	if invoker == "" || os.Getenv(o.Product.Resolve().StateDirEnv) != "" {
		return o.Product.UserDir(), nil
	}

	// A name this machine has no account for is a question, not a fallback:
	// reading root's directory instead would report "not enrolled" about a
	// directory nobody was ever going to look in.
	name := o.Product.Resolve().Name
	person, err := o.LookupUser(invoker)
	if err != nil {
		return "", fmt.Errorf(
			"supervise: $SUDO_USER names %q, which this machine has no account for — pass --source-state-dir with the directory `%s join --file` wrote to: %w",
			invoker, name, err)
	}
	if person.HomeDir == "" {
		return "", fmt.Errorf(
			"supervise: $SUDO_USER names %q, which has no home directory — pass --source-state-dir with the directory `%s join --file` wrote to",
			invoker, name)
	}
	return filepath.Join(configDir(o.GOOS, person.HomeDir), o.Product.Resolve().Name), nil
}

// configDir is os.UserConfigDir's answer for a home directory that is not this
// process's, which is the whole trick: os.UserConfigDir reads $HOME, and under
// sudo $HOME is root's. The two branches are exactly what it does per platform.
func configDir(goos, home string) string {
	if goos == "darwin" {
		return filepath.Join(home, "Library", "Application Support")
	}
	// Unix: $XDG_CONFIG_HOME when it is set and absolute, else ~/.config. sudo
	// strips XDG_CONFIG_HOME as a rule, so a value here was passed through on
	// purpose and means what it says.
	if xdg := os.Getenv("XDG_CONFIG_HOME"); filepath.IsAbs(xdg) {
		return xdg
	}
	return filepath.Join(home, ".config")
}

// settleEnrollment settles which enrollment the daemon is going to join on,
// and whether this install has one to put where the daemon will look for it.
// It reads, and writes nothing: what it answers is carried out later, with
// the daemon stopped and the directory held (installStaged). Nil is an
// install with nothing to stage, which leaves both directories as they are.
//
// There are three places material can come from, and they are tried in that
// order: the OVERLAY_* environment, an enrollment already staged for the
// daemon, and the person's state directory. The environment is first because
// it is the one an operator states at the moment of the install — an
// unattended recipe exports what the mint just returned and runs this — and
// the two directories hold whatever was left over from before.
//
// The directories are different on purpose and the gap between them is real:
// `6net join --file` happens as a person and writes into that person's
// config directory, while the daemon runs as root or as `6net` against
// /var/lib. Nothing else in the lifetime of a connector can bridge them —
// `serve` under the supervisor only ever sees its own state directory — so the
// install is the moment, and an install that skipped it would hand the
// supervisor a service that comes up refusing to serve, forever, in a log
// nobody is reading.
func settleEnrollment(opts Options) (*staging, error) {
	daemon := opts.daemons()

	fromEnv, err := environmentOffer(opts)
	if err != nil {
		return nil, err
	}

	// An identity in node.json means the exchange already happened and the
	// enrollment it was bought with was consumed and purged. The only question
	// left is whether anybody is offering this machine a new one.
	//
	// It is read as a file in that directory itself, as what is staged there
	// is below: no link by its name is followed, and what is not a file there
	// is refused (state.Store.LoadNodeInPlace). It is read again once the
	// directory is held (installStaged).
	node, err := daemon.LoadNodeInPlace()
	switch {
	case err == nil:
		return settleReplace(opts, node, fromEnv)
	case errors.Is(err, state.ErrNodeNotAFile):
		return nil, fmt.Errorf("%w. Nothing was written, and nothing was stopped. %s", identityNotAFile(opts, err), putTheIdentityThere)
	case !state.IsNotEnrolled(err):
		return nil, err
	}

	if fromEnv != nil && opts.passesOver(fromEnv.enrollment, theEnvironment) {
		fromEnv = nil
	}
	if fromEnv != nil {
		if err := fromEnv.outdated(opts, ""); err != nil {
			return nil, err
		}
		return &staging{offer: *fromEnv, discard: opts.ReplaceIdentity}, nil
	}

	// Something is already staged where the daemon will look — including the
	// case where the person's state directory is the daemon's. Whether that
	// ends the handoff depends on whether the material is still alive.
	//
	// It is read as a regular file in that directory, and no link is followed
	// (state.Store.LoadStagedEnrollment).
	staged, err := daemon.LoadStagedEnrollment()
	switch {
	case err == nil:
		return settleRestage(opts, staged)
	case errors.Is(err, state.ErrEnrollmentNotAFile):
		return nil, fmt.Errorf("supervise: %w. An install reads what is staged for the daemon from a file in %s itself, and follows no link there. "+
			"Nothing was written, and nothing was stopped. Remove it, and run the install again", err, opts.StateDir)
	case !state.IsNoEnrollment(err):
		return nil, err
	}

	source, err := sourceStateDir(opts)
	if err != nil {
		return nil, err
	}

	enrolling, dir, err := loadSourceEnrollment(opts, source)
	if err != nil {
		if state.IsNoEnrollment(err) {
			if opts.AllowUnenrolled {
				return nil, nil
			}
			return nil, fmt.Errorf(
				"supervise: %w in %s, and no identity in %s — %s, "+
					"or export the OVERLAY_* variables a machine enrollment carries",
				state.ErrNoEnrollment, source, opts.StateDir, joinAgain(opts.Product))
		}
		return nil, err
	}
	// Dead material staged is a unit that comes up refusing to serve, which the
	// supervisor will not restart into. The person's file is left where it is:
	// it is their directory, and `net join` removes its own staging anyway.
	if opts.passesOver(enrolling, source) {
		closeDir(dir)
		return nil, nil
	}
	if !unexpired(enrolling, opts.Now()) {
		closeDir(dir)
		return nil, fmt.Errorf("supervise: the enrollment in %s expired at %s — %s",
			source, enrolling.ExpiresAt, joinAgain(opts.Product))
	}

	return &staging{offer: offer{enrollment: enrolling, from: source, origin: source, dir: dir}, discard: opts.ReplaceIdentity}, nil
}

// identityNotAFile says of an identity that is no regular file in the state
// directory (state.ErrNodeNotAFile) why an install does not go on, and
// putTheIdentityThere what to do about it. What was and was not done by then
// is the caller's to say between them.
func identityNotAFile(opts Options, err error) error {
	return fmt.Errorf("supervise: %w. An install reads the daemon's identity from a file in %s itself, and follows no link there", err, opts.StateDir)
}

const putTheIdentityThere = "Put the identity's own file there in its place, or remove it if it is not this machine's identity, and run the install again"

// closeDir closes a directory loadSourceEnrollment answered, when the
// material read from it is not going to be staged.
func closeDir(d *os.File) {
	if d != nil {
		d.Close()
	}
}

// offer is fresh enrollment material and where an install got it.
type offer struct {
	enrollment state.Enrollment
	// from is the directory the material has to be cleared out of once it has
	// been staged, and is empty when there is nothing to clear: material read
	// out of the environment was never on disk, and material already sitting in
	// the daemon's own directory is where it belongs.
	from string
	// origin is how the summary and the refusal name the source — a path, or
	// the environment.
	origin string
	// dir is the directory from was when the material was read, kept open:
	// the material is cleared through it, and not by from, which is a name
	// the person can make lead somewhere else while the daemon is being
	// stopped (clear). Nil when there is nothing to clear.
	dir *os.File
	// kept says the enrollment's expiry is not one it came with or was given
	// now, but the one its copy staged in the daemon's state directory
	// carries (firstDate). Such a date may have passed.
	kept bool
}

// theEnvironment is the origin of an offer read out of the environment.
const theEnvironment = "the OVERLAY_* environment"

// inPlace says whether the offer is the enrollment that was staged in the
// daemon's state directory before this install began.
func (o offer) inPlace() bool { return o.from == "" && o.origin != theEnvironment }

// stays says where the enrollment is after an install that did not stage it,
// and what to do.
func (o offer) stays(opts Options) string {
	where := "still where it came from, " + o.origin
	if o.inPlace() {
		where = "in the directory this install held, " + opts.StateDir + ", under its own name as before"
	}
	return fmt.Sprintf("The enrollment is %s, alive until %s: run the same command again before then. After that a new enrollment is needed.", where, o.enrollment.ExpiresAt)
}

// outdated is the refusal of an offer whose first date has passed, and nil
// for any other (OutdatedEnrollmentError). nodeID is the node the state
// directory holds the identity of, and "" for none.
func (o offer) outdated(opts Options, nodeID string) error {
	if !o.kept || unexpired(o.enrollment, opts.Now()) {
		return nil
	}
	return &OutdatedEnrollmentError{StateDir: opts.StateDir, NodeID: nodeID, EnrollmentID: o.enrollment.EnrollmentID, ExpiredAt: o.enrollment.ExpiresAt}
}

// usedFor is the refusal of an offer that the daemon's record says was used,
// or may have been, for node, the identity in the state directory, and nil
// for any other (UsedEnrollmentError). The record is read from daemon, the
// store node was read from.
func (o offer) usedFor(opts Options, daemon *state.Store, node state.Node) *UsedEnrollmentError {
	claim, used := daemon.ClaimedWith(node.NodeID, o.enrollment.EnrollmentID)
	if !used {
		return nil
	}
	refusal := &UsedEnrollmentError{
		StateDir:     opts.StateDir,
		NodeID:       node.NodeID,
		EnrollmentID: o.enrollment.EnrollmentID,
		Offered:      o.origin,
		Uncertain:    claim.Uncertain,
	}
	if o.origin != theEnvironment {
		refusal.Copy = filepath.Join(o.origin, "enrollment.json")
	}
	return refusal
}

// close lets go of the directory the offer was read from.
func (o offer) close() {
	if o.dir != nil {
		o.dir.Close()
	}
}

// clear removes the material from where it came, once it has been staged.
//
// It is removed from the directory that was opened when it was read. Between
// that read and this, a daemon was stopped, which takes as long as the daemon
// takes: time enough for the person whose directory it is to rename it away
// and put a link in its place. Removed by name, root would then remove
// enrollment.json from wherever the link led: another device's staged
// enrollment, or the one this install has just staged.
func (o offer) clear() error {
	if o.dir == nil {
		return (&state.Store{Dir: o.from}).ClearEnrollment()
	}
	return state.Opened(o.dir, o.from).ClearEnrollment()
}

// maxSourceEnrollment bounds what root reads out of the person's directory.
// Real material is a few hundred bytes.
const maxSourceEnrollment = 64 << 10

// loadSourceEnrollment reads the material the person staged for this install.
//
// As root it reads a file in a directory the person controls, so it reads it
// warily. Who the person is comes from the directory itself, not from sudo's
// environment: Desk elevates through osascript, which sets no $SUDO_UID. The
// directory must be a real directory, not a symlink, that only its owner can
// write; the file must be a regular file that same account owns, and it is
// opened without following a symlink. A symlink there would have root read,
// and then remove, whatever file the person pointed it at; a FIFO would hang
// the install; a root-owned file hardlinked into the person's directory would
// have root hand over a file the person cannot read. The checks are made on the
// opened descriptor too, so a file swapped between the look and the open is
// refused rather than read.
//
// With the material it answers the directory it read it from, open, and the
// caller's to close (closeDir, offer.close). The file was opened through that
// directory, and is cleared through it once it has been staged (offer.clear):
// so what is read and what is later removed are in one directory, the one
// that was looked at here, whatever its name has come to lead to.
func loadSourceEnrollment(opts Options, source string) (state.Enrollment, *os.File, error) {
	if opts.Euid() != 0 {
		enrollment, err := (&state.Store{Dir: source}).LoadEnrollment()
		if err != nil {
			return state.Enrollment{}, nil, err
		}
		// Not root's read, so nothing here is anybody else's to protect. The
		// directory is kept all the same, so that an unprivileged run clears
		// what it read as root's does. One that cannot be opened is cleared
		// by its name.
		d, _ := os.OpenFile(source, os.O_RDONLY|syscall.O_DIRECTORY, 0)
		return enrollment, d, nil
	}
	none := state.Enrollment{}

	dir, err := os.Lstat(source)
	if errors.Is(err, fs.ErrNotExist) {
		return none, nil, state.ErrNoEnrollment
	}
	if err != nil {
		return none, nil, fmt.Errorf("supervise: reading %s: %w", source, err)
	}
	person, err := sourceOwner(source, dir)
	if err != nil {
		return none, nil, err
	}
	d, err := os.OpenFile(source, os.O_RDONLY|syscall.O_DIRECTORY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return none, nil, fmt.Errorf("supervise: opening %s: %w", source, err)
	}
	keep := false
	defer func() {
		if !keep {
			d.Close()
		}
	}()
	if held, err := d.Stat(); err != nil {
		return none, nil, fmt.Errorf("supervise: reading %s: %w", source, err)
	} else if !os.SameFile(dir, held) {
		return none, nil, fmt.Errorf("supervise: refusing %s: it changed while it was being read", source)
	}

	path := filepath.Join(source, "enrollment.json")
	seen, err := os.Lstat(path)
	if errors.Is(err, fs.ErrNotExist) {
		return none, nil, state.ErrNoEnrollment
	}
	if err != nil {
		return none, nil, fmt.Errorf("supervise: reading %s: %w", path, err)
	}
	if err := ownedBy(path, seen, person); err != nil {
		return none, nil, err
	}

	// Through the directory that was opened, and not by the path again.
	fd, err := openAt(d, "enrollment.json", os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK)
	if err != nil {
		return none, nil, fmt.Errorf("supervise: opening %s: %w", path, err)
	}
	f := os.NewFile(uintptr(fd), path)
	defer f.Close()
	opened, err := f.Stat()
	if err != nil {
		return none, nil, fmt.Errorf("supervise: reading %s: %w", path, err)
	}
	if !os.SameFile(seen, opened) {
		return none, nil, fmt.Errorf("supervise: refusing %s: it changed while it was being read", path)
	}
	if err := ownedBy(path, opened, person); err != nil {
		return none, nil, err
	}

	data, err := io.ReadAll(io.LimitReader(f, maxSourceEnrollment+1))
	if err != nil {
		return none, nil, fmt.Errorf("supervise: reading %s: %w", path, err)
	}
	if len(data) > maxSourceEnrollment {
		return none, nil, fmt.Errorf("supervise: refusing %s: it is larger than any enrollment", path)
	}
	var enrollment state.Enrollment
	if err := json.Unmarshal(data, &enrollment); err != nil {
		return none, nil, fmt.Errorf("supervise: parsing %s: %w", path, err)
	}
	if enrollment.PreauthKey == "" {
		return none, nil, state.ErrNoEnrollment
	}
	keep = true
	return enrollment, d, nil
}

// openAt opens name in the open directory d.
func openAt(d *os.File, name string, flags int) (int, error) {
	for {
		fd, err := unix.Openat(int(d.Fd()), name, flags|unix.O_CLOEXEC, 0)
		if err != unix.EINTR {
			return fd, err
		}
	}
}

// sourceOwner answers whose the person's state directory is, refusing one root
// should not read from: a symlink, anything but a directory, or a directory
// accounts other than its owner can write.
func sourceOwner(source string, info fs.FileInfo) (uint32, error) {
	if !info.IsDir() {
		return 0, fmt.Errorf("supervise: refusing %s: it is not a directory (%v), and root reads only from the person's own", source, info.Mode().Type())
	}
	if info.Mode().Perm()&0o022 != 0 {
		return 0, fmt.Errorf("supervise: refusing %s: accounts other than its owner can write to it (%s)", source, listed(info.Mode()))
	}
	return ownerOf(source, info)
}

// ownedBy refuses a source file root should not read: anything but a regular
// file, or one owned by an account other than the directory's.
func ownedBy(path string, info fs.FileInfo, person uint32) error {
	if !info.Mode().IsRegular() {
		return fmt.Errorf("supervise: refusing %s: it is not a regular file (%v), and root reads only the file the person wrote", path, info.Mode().Type())
	}
	owner, err := ownerOf(path, info)
	if err != nil {
		return err
	}
	if owner != person {
		return fmt.Errorf("supervise: refusing %s: it is owned by uid %d, not uid %d, whose directory it is in", path, owner, person)
	}
	return nil
}

func ownerOf(path string, info fs.FileInfo) (uint32, error) {
	sys, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, fmt.Errorf("supervise: %s has no owner this machine reports", path)
	}
	return sys.Uid, nil
}

func (o offer) staged(stateDir string) string {
	return fmt.Sprintf("took enrollment %s from %s and staged it in %s", o.enrollment.EnrollmentID, o.origin, stateDir)
}

// enrollmentWindow is how long material read out of the environment is taken to
// live when OVERLAY_EXPIRES_AT does not say: ten minutes, which is the mint's
// own window — the pre-auth key it hands over is single-use and expires ten
// minutes after it was minted.
//
// It is a guess about a fact the mint knows, so it errs the only way that is
// safe. Dating the material longer than the key actually lives would make an
// install keep a corpse in preference to material a person could still go and
// earn; dating it shorter would refuse a trio minted moments ago.
const enrollmentWindow = 10 * time.Minute

// mintedVars are the OVERLAY_* variables a mint's own payload spells, which is
// exactly state.Enrollment's JSON. They are how an install tells "no
// environment" from "an environment that went wrong": any one of them set means
// somebody is running the unattended recipe, so a missing sixth is named rather
// than quietly fallen through to a directory nobody pointed this install at.
//
// The two further variables enroll.ReadEnv requires are deliberately not here:
// they are about this machine rather than about the grant, and an install
// answers them itself. See environmentOffer.
var mintedVars = []string{
	enroll.VarEnrollmentID,
	enroll.VarNonce,
	enroll.VarPreauthKey,
	enroll.VarHeadURL,
	enroll.VarExpiresAt,
	enroll.VarGatewayAddr,
	enroll.VarGatewayCA,
}

// environmentOffer reads the enrollment out of the join environment, and
// answers nil when there is no environment to read.
//
// This is the unattended install: `net_machine_enroll` mints a machine's trio,
// the recipe exports it, and `sudo -E 6net install` stages it. Nobody is
// at a browser and nothing was written to a person's directory, so the
// environment is the whole of what this machine has been told.
//
// The lookup enroll.ReadEnv is given is not quite the process's. Two of the
// variables it requires are about this machine rather than about the grant —
// where the identity is kept and what the head calls the node, the pair
// enroll.EnrollmentOptions names for the same reason — and an install knows
// both: the state directory is the one it is installing the daemon against, and
// the hostname is this machine's own. A node reading its own join environment
// has nobody to ask; an install has, and making an operator export them as well
// would be making them say twice what they have already said once.
func environmentOffer(opts Options) (*offer, error) {
	var stated bool
	for _, name := range mintedVars {
		if value, _ := opts.LookupEnv(name); value != "" {
			stated = true
			break
		}
	}
	if !stated {
		return nil, nil
	}

	// An error leaves this empty, which ReadEnv reports as the variable being
	// unset — and OVERLAY_HOSTNAME is then the operator's to supply, which is
	// a better answer than a machine name invented here.
	hostname, _ := os.Hostname()

	env, err := enroll.ReadEnv(func(name string) (string, bool) {
		if value, ok := opts.LookupEnv(name); ok && value != "" {
			return value, true
		}
		switch name {
		case enroll.VarStateDir:
			return opts.StateDir, true
		case enroll.VarHostname:
			return hostname, hostname != ""
		}
		return "", false
	})
	if err != nil {
		return nil, fmt.Errorf("supervise: reading the enrollment out of the environment: %w", err)
	}

	expires, kept, err := expiresAt(opts, env.EnrollmentID)
	if err != nil {
		return nil, err
	}

	return &offer{
		enrollment: state.Enrollment{
			EnrollmentID: env.EnrollmentID,
			PreauthKey:   env.PreauthKey,
			Nonce:        env.Nonce,
			HeadURL:      env.HeadURL,
			ExpiresAt:    expires,
			// Split, never sliced: the address and the port are stored beside
			// each other because an overlay address is IPv6 and "fd06:6e7:…:443"
			// is not an address and a port, it is a typo a parser will accept
			// as something else (enroll.gatewayAddrPort).
			GatewayAddr: env.GatewayAddr.Addr().String(),
			GatewayPort: int(env.GatewayAddr.Port()),
			// The PEM itself: OVERLAY_GATEWAY_CA names a file, and ReadEnv has
			// already read it.
			GatewayCA: env.GatewayCA,
		},
		origin: theEnvironment,
		kept:   kept,
	}, nil
}

// expiresAt is when material read out of the environment stops being worth
// staging.
//
// OVERLAY_EXPIRES_AT is the mint's own answer and is passed through unchanged,
// so the daemon reads exactly what the mothership wrote. A value that is not an
// instant is a refusal rather than a reason to fall back on the default: this
// field is what restage and `serve` both decide on, and inventing ten minutes
// for something somebody typed wrong would be inventing a fuse.
//
// Material with no date of its own is dated ten minutes from now, unless a
// copy of it is staged in this state directory: it then keeps the date that
// copy carries (firstDate), and the same command run again does not give it
// ten minutes more. kept says the date is such a one, which may have passed:
// whoever takes the offer up asks (offer.outdated).
func expiresAt(opts Options, enrollmentID string) (expires string, kept bool, err error) {
	value, _ := opts.LookupEnv(enroll.VarExpiresAt)
	if value == "" {
		fresh := opts.Now().UTC().Add(enrollmentWindow)
		if first, written, dated := firstDate(opts, enrollmentID); dated && first.Before(fresh) {
			return written, true, nil
		}
		return fresh.Format(time.RFC3339), false, nil
	}
	if _, err := time.Parse(time.RFC3339, value); err != nil {
		return "", false, fmt.Errorf(
			"supervise: %s is %q, which is not an RFC 3339 instant — leave it unset and this install "+
				"dates the material %s out, which is the window a mint gives it: %w",
			enroll.VarExpiresAt, value, enrollmentWindow, err)
	}
	return value, false, nil
}

// firstDate is the date an enrollment with no date of its own keeps: the
// expiry of the copy that is staged in this state directory, when that copy
// is the same enrollment. It answers the instant, and the date as it is
// written in that copy.
//
// The key in it is used once and lives ten minutes from its minting, so the
// date of a copy that was staged is no earlier than the key's end, whether
// an install or the mint gave it, and dating the same material afresh would
// only say that it lives longer than it does.
//
// The copy is read as a file in that directory itself, and no link is
// followed (state.Store.LoadStagedEnrollment). Anything that is not a staged
// copy of this enrollment, with a date that can be read, is no first date.
// Nor does a first date ever date the material later than reading it afresh
// would (expiresAt).
//
// Material that was never staged here, or whose staged copy is gone, has no
// first date. A daemon removes the copy once it has an identity for it, and
// keeps it while it has none, so the copy of an enrollment that was refused,
// or never presented, is there to be asked. That one was used is the claims
// record's to say (UsedEnrollmentError), where the daemon keeps a record.
func firstDate(opts Options, enrollmentID string) (first time.Time, written string, dated bool) {
	staged, err := opts.daemons().LoadStagedEnrollment()
	if err != nil || staged.EnrollmentID != enrollmentID {
		return time.Time{}, "", false
	}
	first, err = time.Parse(time.RFC3339, staged.ExpiresAt)
	if err != nil {
		return time.Time{}, "", false
	}
	return first, staged.ExpiresAt, true
}

// OutdatedEnrollmentError is an install refused because the enrollment it was
// given in the environment, with no date of its own, is staged in this state
// directory already, and the date on that copy has passed. It is made by
// reading, before anything is written or stopped, and whether or not the
// install was told to replace an identity: an identity is not discarded for
// material that cannot join. Where the identity that is there was claimed
// with this enrollment, that is the refusal, and not this
// (UsedEnrollmentError).
type OutdatedEnrollmentError struct {
	// StateDir is the daemon's state directory, where the copy is staged.
	StateDir string
	// NodeID is the node this machine is, and empty when the state directory
	// holds no identity.
	NodeID string
	// EnrollmentID is the enrollment's id. Nothing else of it is carried.
	EnrollmentID string
	// ExpiredAt is the date the staged copy carries, as it is written there.
	ExpiredAt string
}

func (e *OutdatedEnrollmentError) Error() string {
	remedy := "Mint a new enrollment for this machine, and run the install with its variables"
	if e.NodeID != "" {
		remedy = fmt.Sprintf("%s holds the identity of node %s: to keep this machine the device it is, unset the OVERLAY_* variables this install was run with, and run the install again. "+
			"To make it a new device, mint a new enrollment for it", e.StateDir, terminal.Text(e.NodeID))
	}
	return fmt.Sprintf("supervise: the enrollment the OVERLAY_* environment offers (%s) is staged in %s already, "+
		"and the date on that copy, %s, has passed. %s is not set, and an enrollment with no date of its own keeps the one its staged copy carries: "+
		"running the same command again does not give it more. Nothing was written, and nothing was stopped. %s",
		terminal.Text(e.EnrollmentID), e.StateDir, terminal.Text(e.ExpiredAt), enroll.VarExpiresAt, remedy)
}

// WouldReplaceError is an install refused because going on would replace the
// identity this machine holds: its state directory has a node, a fresh
// enrollment is on offer, and the install was not told to replace the one with
// the other (Options.ReplaceIdentity).
//
// It is looked for twice, as a used enrollment is (UsedEnrollmentError): by
// reading, before anything is written or stopped, and with the daemon stopped
// and the state directory held (Late), for an identity the daemon earned in
// between.
//
// What it says names the option by what it does. How a person asks for it is
// the calling program's to say, and a program that gives its user no way to
// ask says what they can do instead: the error carries what either needs
// (errors.As).
type WouldReplaceError struct {
	// StateDir is the daemon's state directory, which holds the identity.
	StateDir string
	// NodeID is the node this machine is.
	NodeID string
	// Offered is where the fresh enrollment is, as a sentence names it: a
	// state directory, which is StateDir when it is staged beside the
	// identity, or the environment.
	Offered string
	// ExpiresAt is when the enrollment on offer runs out, as it is written
	// in it. After that it is no offer, and the same install is a reinstall
	// that keeps the identity.
	ExpiresAt string
	// Late is a refusal of the second look. By then the install had written
	// the unit, and had stopped the service if it was running: the error this
	// one is wrapped in says what became of the service. Nothing in the state
	// directory was changed.
	Late bool
}

func (e *WouldReplaceError) Error() string {
	unchanged := ", and nothing was changed"
	if e.Late {
		// What was done follows from whoever looked.
		unchanged = ""
	}
	return fmt.Sprintf(
		"supervise: %s already holds the identity of node %s, and %s offers a fresh enrollment — "+
			"an install will not choose between two identities%s. It discards the node "+
			"this machine is and joins the overlay as the one the new enrollment names only when it is told "+
			"to replace the identity",
		e.StateDir, terminal.Text(e.NodeID), e.Offered, unchanged)
}

// UsedEnrollmentError is an install refused because the enrollment it is
// offered is on record as one the identity this machine holds was claimed
// with: the join that made the identity, or one that gave the device to
// somebody after. It is refused whether or not the install was told to
// replace the identity (Options.ReplaceIdentity).
//
// An enrollment is exchanged once, and a copy of it can outlive the exchange:
// in the person's directory, when the install that staged it could not clear
// it; in the environment, for as long as the variables are set; and beside
// the identity, when the daemon was stopped before it removed it. Put in the
// identity's place, such a copy would leave the machine with neither.
//
// It is looked for twice. The first time is by reading, before anything is
// written or stopped. The second is with the daemon stopped and the state
// directory held (Late), since a daemon that was running at the first may
// have joined with the enrollment after it.
//
// What says so is the record the daemon keeps of how its identity came to be
// held (claims.json in its state directory), which names each enrollment by
// its id. The id is not a secret, and it is all of the enrollment this error
// carries or says, with the terminal's controls taken out of it: it is read
// from a file or a variable, and printed. A record that is not there, cannot
// be read, or is about another node is no record, and refuses nothing
// (state.Store.ClaimedWith). An identity can be older than the record, and
// have none.
type UsedEnrollmentError struct {
	// StateDir is the daemon's state directory, which holds the identity
	// and the record.
	StateDir string
	// NodeID is the node this machine is.
	NodeID string
	// EnrollmentID is the enrollment on offer, by its id.
	EnrollmentID string
	// Offered is where the enrollment is, as a sentence names it: a state
	// directory, or the environment.
	Offered string
	// Copy is the file to delete, and empty for an enrollment in the
	// environment.
	Copy string
	// Uncertain is a record that says the enrollment may have been presented
	// for this identity, and not whether the control plane took it: a claim
	// is written down before its enrollment is presented, and confirmed by
	// the answer.
	Uncertain bool
	// Late is a refusal of the second look. By then the install had written
	// the unit, and had stopped the service if it was running: the error this
	// one is wrapped in says what became of the service. Nothing in the state
	// directory was changed.
	Late bool
}

// remedy is what to do about the refusal.
func (e *UsedEnrollmentError) remedy() string {
	first := "Unset the OVERLAY_* variables this install was run with"
	if e.Copy != "" {
		first = "Delete " + e.Copy
	}
	return first + ", and run the install again: with no enrollment on offer it installs the service and keeps the identity. " +
		"To make this machine a new device, mint a new enrollment for it"
}

func (e *UsedEnrollmentError) Error() string {
	used := "has already been used for the identity that is there"
	record := "names this enrollment as one the identity was claimed with"
	if e.Uncertain {
		used = "may already have been used for the identity that is there"
		record = "says this enrollment may have been presented for it, and not whether the control plane took it"
	}
	said := fmt.Sprintf(
		"supervise: the enrollment %s offers (%s) %s: %s holds node %s, and its record of how that identity came to be held %s. "+
			"An enrollment is exchanged once, so an install that put this one in the identity's place would leave this machine with no identity and an enrollment the control plane refuses",
		e.Offered, terminal.Text(e.EnrollmentID), used, e.StateDir, terminal.Text(e.NodeID), record)
	if e.Late {
		// What was done, and then the remedy, follow from whoever looked.
		return said
	}
	return said + ". Nothing was written, and nothing was stopped. " + e.remedy()
}

// settleReplace is what an install means for a machine that has already
// exchanged.
//
// Nothing on offer is a plain reinstall of the unit: the node keeps the
// identity it earned and neither directory is touched, which is what a second
// `6net install` has always meant. Fresh material on offer is somebody
// re-enrolling this machine, and that has a cost the install will not pay
// quietly — the node the mothership knows stops existing, and every service
// approved for it goes with it. So it is refused unless Options.ReplaceIdentity
// says so out loud, and the refusal names the node that is at stake
// (WouldReplaceError).
//
// With it the answer is a staging that discards the node first. The
// discard is not made here, nor anywhere the daemon still runs: see
// installStaged.
//
// Neither answer is given for an enrollment the identity's own record says
// was used for it: that is refused first, with or without the option
// (UsedEnrollmentError).
func settleReplace(opts Options, node state.Node, fromEnv *offer) (*staging, error) {
	offered, err := offeredEnrollment(opts, fromEnv)
	if err != nil || offered == nil {
		return nil, err
	}

	// Before either answer: an enrollment that was used already for the
	// identity that is here is no offer to replace it with, and no reason
	// to tell anybody to replace it either (UsedEnrollmentError).
	if used := offered.usedFor(opts, opts.daemons(), node); used != nil {
		offered.close()
		return nil, used
	}

	// Nor is material whose time is known to be over: the identity is not
	// discarded for it, and nobody is told they may replace the identity
	// with it (OutdatedEnrollmentError).
	if err := offered.outdated(opts, node.NodeID); err != nil {
		offered.close()
		return nil, err
	}

	if !opts.ReplaceIdentity {
		// The refusal carries what it names, and the directory the offer was
		// read from is not going to be cleared: it is let go of here.
		offered.close()
		return nil, offered.wouldReplace(opts, node)
	}

	return &staging{offer: *offered, discard: true, node: &node}, nil
}

// wouldReplace is the refusal to put the offer in the place of node.
func (o offer) wouldReplace(opts Options, node state.Node) *WouldReplaceError {
	return &WouldReplaceError{
		StateDir:  opts.StateDir,
		NodeID:    node.NodeID,
		Offered:   o.origin,
		ExpiresAt: o.enrollment.ExpiresAt,
	}
}

// offeredEnrollment is the fresh material an install would have to discard this
// machine's identity to use, and nil when there is none. It is the one question
// Options.ReplaceIdentity exists to answer.
//
// The environment first, then the person's directory — the same precedence the
// rest of the handoff runs on. Expired material is not an offer: a trio whose
// ten minutes are gone cannot join anything, so an install that refused on
// account of one would refuse a reinstall over a file nobody has tidied up.
func offeredEnrollment(opts Options, fromEnv *offer) (*offer, error) {
	if fromEnv != nil {
		return fromEnv, nil
	}

	source, err := sourceStateDir(opts)
	if err != nil {
		// Where the person's directory is cannot be worked out. With an
		// identity already in hand that is not a refusal but a reinstall with
		// nothing on offer: the message about $SUDO_USER would be about a
		// directory nobody is asking after.
		return nil, nil
	}
	if opts.rewrites && filepath.Clean(source) == filepath.Clean(opts.StateDir) {
		return opts.offeredInPlace()
	}

	enrolling, dir, err := loadSourceEnrollment(opts, source)
	switch {
	case state.IsNoEnrollment(err):
		return nil, nil
	case err != nil:
		return nil, err
	case !unexpired(enrolling, opts.Now()):
		closeDir(dir)
		return nil, nil
	}

	offered := offer{enrollment: enrolling, from: source, origin: source, dir: dir}
	if filepath.Clean(source) == filepath.Clean(opts.StateDir) {
		// The person's directory is the daemon's: the material is already
		// where the daemon will look and there is nothing to carry across.
		offered.from = ""
		offered.dir = nil
		closeDir(dir)
	}
	return &offered, nil
}

// offeredInPlace is offeredEnrollment of a state directory that comes to root from
// the service user. It is read as what is staged there is, and not as a person's
// directory: an install that was ended part of the way leaves the directory root's
// with that account's file in it. One that cannot be read is no offer and goes with
// the rest, but for an install that was told to replace the identity with it. So is
// one that other accounts may have written.
func (o Options) offeredInPlace() (*offer, error) {
	if info, err := os.Lstat(filepath.Join(o.StateDir, "enrollment.json")); err == nil && info.Mode()&0o022 != 0 && !o.ReplaceIdentity {
		return nil, nil
	}
	staged, err := o.daemons().LoadStagedEnrollment()
	switch {
	case state.IsNoEnrollment(err), err != nil && !o.ReplaceIdentity:
		return nil, nil
	case err != nil:
		return nil, err
	case !unexpired(staged, o.Now()):
		return nil, nil
	}
	return &offer{enrollment: staged, origin: o.StateDir}, nil
}

// settleRestage decides what to do about material already sitting in the
// daemon's state directory, and is the whole of what a second install means.
//
// A preauth key lives ten minutes. Keeping a staged enrollment unexamined
// makes the documented recovery — `serve` says the material expired, the
// person runs `6net join --file` and `sudo 6net install` again —
// silently do nothing: the fresh material stays in the person's directory, the
// dead material stays in the daemon's, and the service never joins. So the
// staged copy is only kept when it is still alive and nothing newer is
// offered; anything else prefers the source's.
func settleRestage(opts Options, staged state.Enrollment) (*staging, error) {
	alive := unexpired(staged, opts.Now())

	source, err := sourceStateDir(opts)
	if err != nil {
		// Where the person's directory is cannot be worked out. That is a
		// refusal when the staged material is dead and there is nothing else
		// to run on, and merely unhelpful when it is alive.
		if alive {
			return nil, nil
		}
		return nil, err
	}

	// The person's state directory can be the daemon's, in which case what is
	// staged is also all that is on offer and there is nothing to carry: a
	// handoff here would clear the file it had just written.
	var offered *offer
	if filepath.Clean(source) != filepath.Clean(opts.StateDir) {
		fresher, dir, err := loadSourceEnrollment(opts, source)
		if err != nil && !state.IsNoEnrollment(err) {
			return nil, err
		}
		if err == nil && !opts.passesOver(fresher, source) && unexpired(fresher, opts.Now()) {
			offered = &offer{enrollment: fresher, from: source, origin: source, dir: dir}
		} else {
			closeDir(dir)
		}
	}

	if offered == nil {
		if alive {
			// Nothing fresher on offer, but what is staged has time on it.
			return nil, nil
		}
		if opts.passesOver(staged, opts.StateDir) {
			return nil, nil
		}
		return nil, &ranOutError{fmt.Errorf(
			"supervise: the staged enrollment in %s expired at %s and %s holds no fresh one — %s",
			opts.StateDir, terminal.Text(staged.ExpiresAt), source, joinAgain(opts.Product))}
	}

	return &staging{offer: *offered, over: true, discard: opts.ReplaceIdentity}, nil
}

// ranOutError is state.ErrNoEnrollment where there is one that has run out.
type ranOutError struct{ error }

func (e *ranOutError) Is(target error) bool { return target == state.ErrNoEnrollment }

// passesOver reports whether an enrollment for a machine with no identity is
// nothing to this install, because it has run out or has less than offerMargin
// left (Options.AllowUnenrolled), and says so.
func (o Options) passesOver(e state.Enrollment, from string) bool {
	if !o.AllowUnenrolled || unexpired(e, o.Now().Add(offerMargin)) {
		return false
	}
	why := "has run out"
	if unexpired(e, o.Now()) {
		why = "is about to run out"
	}
	fmt.Fprintf(o.Out, "found an enrollment in %s that %s (%s), and did not use it\n", terminal.Text(from), why, terminal.Text(e.ExpiresAt))
	return true
}

// unexpired reports whether e still has time on it at now.
//
// An expires_at this connector cannot read counts as dead, on `serve`'s
// reasoning: the mothership writes an ISO 8601 instant on every enrollment, so
// a value that is not one is material this binary does not understand — and
// keeping it in preference to something readable is keeping the one the daemon
// is certain to refuse.
func unexpired(e state.Enrollment, now time.Time) bool {
	expires, err := time.Parse(time.RFC3339, e.ExpiresAt)
	return err == nil && now.Before(expires)
}

// ensureServiceUser makes the account the systemd unit names exist.
//
// getent is the question. Any answer but success is taken as "not there":
// getent exits 2 for a key it cannot find, and a machine with no getent at all
// cannot prove the user exists either. useradd then either creates it or says
// why it could not, which is a better error than anything invented here.
func ensureServiceUser(ctx context.Context, opts Options, runner Runner) error {
	serviceUser := opts.Product.Resolve().ServiceUser
	if err := runner.Run(ctx, "getent", "passwd", serviceUser); err != nil {
		if err := runner.Run(ctx, "useradd", "--system", "--user-group", "--no-create-home", "--shell", "/usr/sbin/nologin", serviceUser); err != nil {
			return fmt.Errorf("supervise: creating the %s service user: %w", serviceUser, err)
		}
	}
	return nil
}

// unloadGrace bounds the wait for launchd to let go of a label it was told to
// boot out. It is longer than launchd gives the daemon to stop before it kills
// it (launchdStopSeconds). A test shortens it.
var unloadGrace = 30 * time.Second

// awaitUnloaded waits until the supervisor no longer holds the label, and says
// whether it got there within unloadGrace. launchd's bootout returns while the
// job it stopped is still exiting, and a bootstrap in that window fails ("5:
// Input/output error") and leaves the label unloaded, with no daemon and
// nothing to start one (T-450).
func awaitUnloaded(ctx context.Context, runner Runner, loaded []string) bool {
	deadline := time.Now().Add(unloadGrace)
	for probe(ctx, runner, loaded) != notLoaded {
		if time.Now().After(deadline) {
			return false
		}
		select {
		case <-ctx.Done():
			return false
		case <-time.After(250 * time.Millisecond):
		}
	}
	return true
}

// awaitStopped waits for launchd to let go of a label it was told to boot out,
// and is an error when it still holds it after that. said is what the bootout
// answered.
//
// bootout returns while the job is still on its way out, and can answer with an
// error while it goes ("Boot-out failed: 36: Operation now in progress"), or
// because the job was not loaded. So what it said is a note, and what counts is
// whether launchd holds the label once it has been waited for (awaitUnloaded). A
// bootout that failed is a stop only where launchd itself says that it does not
// hold the label (saysNotHeld).
//
// The wait is not the caller's to call off. A bootout that was sent is on its way
// whatever becomes of the caller, and the label goes when launchd is done with
// it. So the wait has a context of its own, which the caller's ending does not
// end, and unloadGrace is as long as it lasts, with a question that gets no answer
// too. Nor does a Ctrl-C reach what it asks launchd with: a question that was cut
// short would read as a label that is gone.
func awaitStopped(ctx context.Context, runner Runner, label string, loaded []string, said error) (note string, err error) {
	runner = inOwnSession(runner)
	// A question has a second at least, where a test leaves the wait no time.
	bounded := func() (context.Context, context.CancelFunc) {
		return context.WithTimeout(context.WithoutCancel(ctx), max(unloadGrace, time.Second))
	}
	wait, cancel := bounded()
	defer cancel()
	gone := awaitUnloaded(wait, runner, loaded)
	if gone && said != nil {
		ask, cancel := bounded()
		defer cancel()
		if !saysNotHeld(ask, runner, loaded) {
			return "", fmt.Errorf("%w, and launchd did not say whether it still holds %s", said, label)
		}
	}
	switch {
	case gone && said != nil:
		return fmt.Sprintf("%v; the supervisor let go of %s all the same", said, label), nil
	case gone:
		return "", nil
	case said != nil:
		return "", fmt.Errorf("%w, and the supervisor still holds %s", said, label)
	}
	return "", fmt.Errorf("the supervisor still holds %s %v after it was told to let it go", label, unloadGrace)
}

// saysNotHeld asks launchd about a label it is not thought to hold, and is whether
// it says so itself. A launchctl that cannot be run, or that is refused, fails as
// well, and a bootout that failed for the same reason stopped nothing.
//
// The exit code and the words are both looked for, and either will do, since
// either may change with a release of macOS.
func saysNotHeld(ctx context.Context, runner Runner, loaded []string) bool {
	var page string
	var err error
	if r, ok := runner.(outputRunner); ok {
		page, err = r.Output(ctx, loaded[0], loaded[1:]...)
	} else {
		err = runner.Run(ctx, loaded[0], loaded[1:]...)
	}
	if err == nil {
		return false
	}
	var exit *exec.ExitError
	return errors.As(err, &exit) && exit.ExitCode() == launchctlNotFound ||
		strings.Contains(page+err.Error(), "Could not find")
}

// launchctlNotFound is what `launchctl print` exits with for a label launchd does
// not hold (`Could not find service "io.6net.connector" in domain for system`).
const launchctlNotFound = 113

// activateUnit is shared by daemon and per-user installation. An unloaded
// launchd label can race bootout; activation remains the authoritative result.
func activateUnit(ctx context.Context, runner Runner, p platform, label string, changed, restart bool, out io.Writer) ([][]string, bool, error) {
	// An unchanged unit the supervisor already holds needs no bootstrap —
	// unless it holds it as a job it can no longer spawn, which only a
	// bootout and a fresh bootstrap bring back. See platform.loaded.
	activate := p.activate
	wedged := false
	if !changed && len(p.loaded) > 0 {
		switch probe(ctx, runner, p.loaded) {
		case loadedLive:
			activate = nil
		case loadedWedged:
			wedged = true
			fmt.Fprintf(out, "note: the supervisor holds %s but cannot spawn it (job state = spawn failed); unloading it and bootstrapping it afresh\n", label)
		}
	}

	if changed || wedged {
		for _, argv := range p.unload {
			if err := runner.Run(ctx, argv[0], argv[1:]...); err != nil {
				fmt.Fprintf(out, "note: %v\n", err)
			}
		}
		if len(p.unload) > 0 && len(p.loaded) > 0 && !awaitUnloaded(ctx, runner, p.loaded) {
			fmt.Fprintf(out, "note: the supervisor still holds %s %v after unloading it; bootstrapping anyway\n", label, unloadGrace)
		}
	}

	// The restart is part of the activation and not a step after it: material
	// was staged, the unit changed or the binary it names was replaced, so
	// bringing the daemon up is bringing it up on that material, that unit and
	// that binary. See platform.restart.
	if restart || changed {
		activate = append(append([][]string{}, activate...), p.restart...)
	}

	for _, argv := range activate {
		if err := runner.Run(ctx, argv[0], argv[1:]...); err != nil {
			return nil, false, fmt.Errorf("supervise: activating %s: %w", label, err)
		}
	}

	return activate, wedged, nil
}

// sayFilterFlags says how the unit just written starts the node where the
// overlay ingress filter cannot be installed, and whether that is a change from
// previous, the unit it replaces. A unit is written whole from the flags of the
// install that writes it, so one installed again without a flag has lost it.
func sayFilterFlags(opts Options, unit Unit, previous string) {
	if !opts.Interface || opts.GOOS != "linux" {
		return
	}
	switch {
	case unit.RequireIngressFilter:
		fmt.Fprintf(opts.Out, "the unit runs the node only behind the overlay ingress filter (%s)\n", requireFilterFlag)
	case hasArgument(previous, requireFilterFlag):
		fmt.Fprintf(opts.Out, "WARNING: the unit this replaces ran the node only behind the overlay ingress filter (%s), and this one does not: install with that flag to keep it\n", requireFilterFlag)
	default:
		fmt.Fprintf(opts.Out, "the unit does not require the overlay ingress filter (%s is off)\n", requireFilterFlag)
	}
	switch {
	case unit.AllowUnfilteredInterface:
		fmt.Fprintf(opts.Out, "WARNING: the unit starts the node in interface mode without the overlay ingress filter where it cannot be installed, whatever is known of how it last ran (%s)\n", allowUnfilteredFlag)
	case hasArgument(previous, allowUnfilteredFlag):
		fmt.Fprintf(opts.Out, "the unit this replaces had %s, and this one does not\n", allowUnfilteredFlag)
	}
}

// hasArgument says whether a unit's text has flag among the daemon's
// arguments: as systemd has them on one line, and as launchd has each in a
// string of its own.
func hasArgument(unit, flag string) bool {
	for _, field := range strings.FieldsFunc(unit, func(r rune) bool {
		return r == ' ' || r == '\t' || r == '\n' || r == '<' || r == '>' || r == '"'
	}) {
		if field == flag {
			return true
		}
	}
	return false
}
