package sixnet

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise"
	"github.com/sho/6net/client/internal/sysenv"
	"github.com/sho/6net/client/internal/thisbuild"
	"github.com/sho/6net/client/internal/tsnode"
)

// Service manages the product's system unit. State and log locations come
// from Product, including when the CLI is launched by the supervisor.
type Service struct {
	Product ProductConfig
	Output  io.Writer
	// RequireIngressFilter installs a daemon that refuses to run in interface
	// mode without the overlay ingress filter, in every case, and refuses
	// the install where the filter could not be installed.
	RequireIngressFilter bool
	// AllowUnfilteredInterface installs a daemon that starts in interface
	// mode without the overlay ingress filter where it cannot be installed,
	// whatever is written down of how the node last ran
	// (Client.AllowUnfilteredInterface). With RequireIngressFilter the
	// install is refused.
	AllowUnfilteredInterface bool
	// ExpectHeadURL is the control server that the device in the state directory
	// is to name where the service user has kept it until now and the daemon is to
	// run as root. Install refuses there with supervise.UnconfirmedHeadError where
	// the device names another, and where this is empty. Any other install does not
	// read it (supervise.Options.ExpectHeadURL).
	ExpectHeadURL string
	// Executable answers where the program is that Install places or names in
	// the unit (supervise.Options.Executable), and whose `cleanup
	// --interface` an uninstall of an interface service runs at its end. Empty
	// means the build that is running. On macOS that is told by the code
	// signature, for a program built for one architecture that is not the
	// main executable of an app bundle. Another kind of program names its
	// file here, by an absolute path, and its cleanup is run from where it is.
	Executable func() (string, error)

	// show and property stand in for the machine's systemd, in a test whose
	// unit is a file under a directory of its own (supervise.Options.Show).
	show     func(unit string, properties []string) (string, error)
	property func(unit, property string) (string, error)
	// process stands in for /proc: the command line of the service's daemon
	// (supervise.Options.Process).
	process func(pid int) ([]string, error)
	// seen stands in for /proc/<pid>/root: the state directory as the
	// service's daemon finds it (supervise.Options.Seen).
	seen func(pid int, dir string) (os.FileInfo, error)
	// cleanup stands in for the resolver cleanup after an uninstall, which
	// is this machine's resolver and no test's to restore.
	cleanup func() error

	// held is the state directory a leave holds open, as the system knows
	// it, and absent is a leave whose directory was not there (Of). With
	// neither, the directory is whatever Product's name for it leads to at
	// the moment of asking.
	held   os.FileInfo
	absent bool
	// free asks whether nothing holds the lock on the directory that is
	// held (Of, Probing). holds and kin stand in for the system's lock
	// table and for what it says of a process (supervise.Options.Holds,
	// Kin).
	free  func() (bool, error)
	holds func() []state.HeldDirectory
	kin   func(pid int) (parent int, group string, err error)
	// holders stands in for who the lock table names for the state directory
	// (supervise.Options.Holders).
	holders func(dir string) []int
}

// Of is the service asked about the state directory a departure holds, and
// not about whatever that directory's name leads to when the question is
// put. A leave looks at a directory, may wait on a person, and only then
// asks whether the machine's service is that directory's and removes it:
// with the directory renamed away in between and a link to the service's
// own put in its place, the name says the service is this device's, and the
// service of another device is stopped and removed. So Supervises and
// Uninstall, on what Of returns, compare the service's directory with the
// one that is open, by device and inode. For a departure whose directory
// was not there to open, the service is that directory's only when its unit
// names it letter for letter.
//
// The lock on that directory is asked about as well (Probing): a service
// that is running, whose daemon does not hold the directory the departure
// holds, is not that directory's.
func (s Service) Of(d *Departure) Service {
	s.held, s.absent = d.info, d.absent
	if d.held {
		s.free = d.store.Free
	}
	return s
}

// On is the service asked about a state directory that is held open, as
// the system knows it (state.Store.Info), for a command that holds one
// without a departure: `logout`, which asks whether the service is this
// directory's, waits on the account, and only then removes it.
func (s Service) On(held os.FileInfo) Service {
	s.held, s.absent = held, false
	return s
}

// Probing is the service asked, besides, whether its daemon holds the lock
// on the directory that is held open: free answers whether nothing does
// (state.Store.Free). Supervises and Uninstall refuse a service that is
// running, by every name on the directory in hand, when nothing holds that
// directory and the system's lock table names a process of the service as
// holding another state directory (supervise.ErrDaemonElsewhere). A
// directory that is free is no refusal by itself: a daemon may take no lock.
// Linux asks; a service that is not running is not asked.
func (s Service) Probing(free func() (bool, error)) Service {
	s.free = free
	return s
}

// Unheld asks what the service was given to ask of the directory that is
// held open (Of, Probing): whether nothing holds its lock. probes is false
// for a service that was given nothing to ask.
func (s Service) Unheld() (free, probes bool, err error) {
	if s.free == nil {
		return false, false, nil
	}
	free, err = s.free()
	return free, true, err
}

// Held is the open directory the service is asked about, when Of or On gave
// it one.
func (s Service) Held() os.FileInfo { return s.held }

func (s Service) Installed() bool {
	return supervise.UnitInstalled(runtime.GOOS, "/", s.Product.Resolve().Label)
}

// unit is the installed service's unit, for the package that reads it.
func (s Service) unit(goos, root string) supervise.Options {
	return supervise.Options{Product: s.Product.Resolve(), GOOS: goos, Root: root, Show: s.show, Property: s.property, Process: s.process, Seen: s.seen, Held: s.held, Absent: s.absent, Free: s.free, Holds: s.holds, Kin: s.kin, Holders: s.holders}
}

// CheckOwner prevents a second product taking over the host routes and DNS.
//
// Its refusal carries the exit code Usage: the other product's service is
// installed until somebody uninstalls it, so the same start meets the same
// answer, and the unit `install` writes does not start a daemon again on
// that code. It had none, and a daemon with an interface that met it ended
// with 1 and was started again every two seconds.
func (s Service) CheckOwner() error {
	return s.checkOwner(runtime.GOOS, "/")
}

func (s Service) checkOwner(goos, root string) error {
	for _, label := range []string{DefaultProduct().Label, "ai.gentility.connector"} {
		if label != s.Product.Resolve().Label && supervise.UnitInstalled(goos, root, label) {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("another connector owns this host, uninstall it before switching products"))
		}
	}
	return nil
}

// Supervises reports whether the installed system service is the one that
// runs this state directory: a unit is installed, and the directory it starts
// the daemon on is this product's, by whatever plain path either names it.
//
// The service's directory is read back from its unit. Linux:
// /etc/systemd/system/<name>.service, the word after `--state-dir` in
// ExecStart, and then systemd is asked what it runs, which must be that file
// and nothing more. macOS: /Library/LaunchDaemons/<label>.plist, the string
// after `--state-dir` in ProgramArguments. The two directories are then
// compared by name and by device and inode (supervise.RunsStateDir).
//
// False is both "no service is installed" and "one is, for another
// directory": Installed tells them apart. An error is not knowing which: a
// unit that is there and cannot be read, one this program did not write, one
// systemd does not run as it is written, a unit by this name somewhere
// `install` does not put one (supervise.NoUnitElsewhere), or a directory that
// cannot be looked at. It names the unit file.
func (s Service) Supervises() (bool, error) {
	return s.supervises(runtime.GOOS, "/")
}

func (s Service) supervises(goos, root string) (bool, error) {
	unit := s.unit(goos, root)
	if !supervise.UnitInstalled(goos, root, unit.Product.Label) {
		// None where install puts one. One anywhere else is a service this
		// machine has all the same, and nothing here can read it.
		return false, supervise.NoUnitElsewhere(unit)
	}
	return supervise.RunsStateDir(unit)
}

// CheckTakeable is nil where nothing shows that another program than the installed
// service has the state directory, and state.ErrBusy, with the exit code
// exitcodes.Temporary, where one has: no withdrawal could take the directory with the
// service stopped (supervise.CheckTakeable, which says what each answer means and does
// not mean). It is asked of the directory that is held open, where Of or On gave one.
// Root is answered, and an account that may read the directory.
func (s Service) CheckTakeable(ctx context.Context) error {
	return s.checkTakeable(ctx, runtime.GOOS, "/")
}

func (s Service) checkTakeable(ctx context.Context, goos, root string) error {
	return supervise.CheckTakeable(ctx, s.unit(goos, root))
}

// Supervisor is the machine's installed service, as a device that is being
// withdrawn needs it. Service is one.
//
// One that has a method CheckTakeable(context.Context) error as well, as Service has, is
// asked by Release whether another program has the state directory. One that has none is
// not asked.
type Supervisor interface {
	// Installed reports whether any service of this product is installed.
	Installed() bool
	// Supervises reports whether it runs the state directory in hand.
	Supervises() (bool, error)
	// Uninstall stops and removes it.
	Uninstall(context.Context) error
}

// Release takes the state directory a departure holds out of the installed
// service's hands, before the device in it is withdrawn. It uninstalls the
// service when the service runs that directory, and only then, and reports
// whether it did.
//
// A machine has one installed service and may hold more than one identity:
// the one the service runs, and others in directories of their own, run in
// the foreground or by another program. Withdrawing one of those is no reason
// to stop the machine's service, so a service that runs another directory is
// left as it is, which out is told. That needs no privilege. When the unit
// cannot be read nothing is done, and the error says so: the caller withdraws
// nothing.
//
// Everything asked here is asked of the directory the departure opened when
// the command began, and of nothing its name has come to lead to since: a
// person may have been asked about the device in between, for as long as
// they took to answer. The identity is read through the open directory, and
// service is asked about that directory (Service.Of), which is the caller's
// to see to. A directory that was not there to open has only its name, and
// one that has appeared since is refused: nobody looked at it.
//
// Nor is anything done for a directory the withdrawal would then refuse. The
// device is withdrawn by taking its state directory (state.Exclusive), which
// refuses one that is itself a symbolic link, one that is another account's,
// and one its group or everybody may write in. Each is refused here, as the
// departure found it (state.Hold), before the service is looked at: found
// after the service was gone, it would leave the machine with a device and
// nothing to run it. A link earlier in the path is none of those, and is
// followed.
//
// The same goes for an identity the withdrawal would refuse before it sent
// anything: a node.json that is not one, or that names no control origin
// (enroll.Withdrawable). With the service gone, running leave again would not get
// past either: it is the daemon that is told an origin. So neither is found after
// that.
//
// Nor is the service touched where another program than the service is known to have the
// state directory (Service.CheckTakeable): with the service gone the withdrawal would be
// refused, and the device left with nothing running it. That is state.ErrBusy, with the
// exit code exitcodes.Temporary, and the service runs on.
//
// Where that is not known Release goes on, and the withdrawal finds out at the lock. So
// it is on macOS, which has no table of locks to read: with another program on the
// directory, the service is uninstalled there, the withdrawal is then state.ErrBusy, and
// the device is still on 6net with its key here and nothing running it. Stop that program
// and run the leave again, or install the service again. The same can happen on Linux
// where the lock table does not show the other program, or where that program comes for
// the directory once this has been asked.
//
// uninstalled says whether the service's unit was removed, and that is so
// whenever it was, error or no error. An uninstall that removed the unit and
// then failed, because the supervisor would not stop the daemon, is an
// error that says what was done and what was not, with uninstalled true. So
// is one that found another service's unit at the service's name
// (supervise.OtherUnitError): nothing is withdrawn.
//
// One error is not a reason to stop: a ResolverError, which is the service
// stopped and removed and the system's resolver configuration not restored
// after it. The device is then still to be withdrawn, and a caller goes on
// to withdraw it and returns the ResolverError when it has.
func Release(ctx context.Context, d *Departure, service Supervisor, out io.Writer) (uninstalled bool, err error) {
	switch {
	case d.held:
	case d.absent:
		if _, err := os.Lstat(d.store.Dir); !errors.Is(err, os.ErrNotExist) {
			return false, fmt.Errorf("the state directory, %s, was not there when this command began, and something is there now. Nothing was withdrawn, and nothing was removed. Run leave again", d.store.Dir)
		}
	default:
		return false, fmt.Errorf("%w. Nothing was removed", d.unfit)
	}
	// What the withdrawal would refuse the identity itself for, before it
	// sent anything, as Leave decides it: a staged first join has no node to
	// withdraw.
	if store := d.store; !store.Unexchanged() {
		if err := enroll.Withdrawable(store); err != nil {
			return false, err
		}
	}
	supervises, err := service.Supervises()
	if err != nil {
		return false, fmt.Errorf("%w. Nothing was removed", err)
	}
	if supervises {
		asked, asks := service.(interface{ CheckTakeable(context.Context) error })
		if asks {
			if err := asked.CheckTakeable(ctx); errors.Is(err, state.ErrBusy) {
				return false, fmt.Errorf("%w. Nothing was withdrawn, and nothing was removed: the installed service was not stopped", err)
			}
		}
		if err := service.Uninstall(ctx); err != nil {
			if service.Installed() {
				// Refused before it began, or stopped short of the unit.
				return false, err
			}
			// The unit is gone, whatever else is not.
			var resolver *ResolverError
			if errors.As(err, &resolver) {
				// The service is stopped and removed, and only the
				// resolver is not put back: the device is still the
				// caller's to withdraw, and this is what it ends with.
				return true, resolver
			}
			var unstopped *supervise.StopError
			if errors.As(err, &unstopped) {
				return true, fmt.Errorf("The installed service's unit was removed, and %w.\n"+
					"The daemon may still be running. This machine's identity was kept, and it is still on 6net.\n"+
					"Stop the daemon, then run leave again: it withdraws the machine and deletes its key", err)
			}
			var other *supervise.OtherUnitError
			var short *supervise.OtherUnitFailure
			if errors.As(err, &other) || errors.As(err, &short) {
				// Another service's, and not this one's, was at the service's
				// name: nothing says that the daemon is gone.
				return true, fmt.Errorf("%w.\n"+
					"Nothing was withdrawn. This machine's identity was kept, and it is still on 6net.\n"+
					"See that no daemon runs on the state directory, then run leave again: it withdraws the machine and deletes its key", err)
			}
			return true, Unfinished(err)
		}
		return true, nil
	}
	if service.Installed() && out != nil {
		if d.held && d.store.Held() != nil {
			// The unit's directory is not the one that was opened, and the
			// name this command was given no longer leads to the one that
			// was opened either. Which of the two the service's daemon is
			// on is not known from that: its own directory may be the one
			// that was moved away. So only what is known is said.
			fmt.Fprintf(out, "The state directory's name, %s, leads to another directory now than the one this command opened. The installed service is left as it is.\n", d.store.Dir)
		} else {
			fmt.Fprintln(out, "The installed service runs on another state directory, and is left as it is.")
		}
	}
	return false, nil
}

// Unfinished is what leave says when the installed service has been removed
// and the device was then not withdrawn, which err says why. What a
// withdrawal that fails says of the machine, that nothing was removed from
// it, is true of one that had no service to remove and not of this one, so
// it is said over again here as it now stands.
func Unfinished(err error) error {
	// A leave that withdrew the device and then deleted nothing is not one
	// that left the device on 6net: it is said as it stands, service gone
	// and device withdrawn, with the one thing left to do.
	var withdrawn *errWithdrawnAndKept
	if errors.As(err, &withdrawn) {
		return unfinishedError{cause: err, text: fmt.Sprintf("%v, as the control service was being asked.\n"+
			"The installed service had been stopped and removed by then, and the device that was in the directory has been withdrawn from 6net: it is on 6net no longer, and no service runs it.\n"+
			"Its key and its record are still on this machine, in the directory that was held, which that name no longer leads to. Run leave again on the directory that holds them: that deletes them.", withdrawn.replaced)}
	}
	why := err.Error()
	for _, untrue := range []string{" Nothing was removed from this machine.", " Nothing was removed."} {
		why = strings.ReplaceAll(why, untrue, "")
	}
	why = strings.ReplaceAll(why, "Nothing was withdrawn, and nothing was removed", "Nothing was withdrawn")
	return unfinishedError{cause: err, text: why + "\n" +
		"The installed service had been stopped and removed by then. This machine's identity was kept, and it is still on 6net, with no service running it.\n" +
		"Run leave again to finish: it withdraws the machine and deletes its key. `sudo 6net install` starts the service again instead."}
}

type unfinishedError struct {
	cause error
	text  string
}

func (e unfinishedError) Error() string { return e.text }
func (e unfinishedError) Unwrap() error { return e.cause }

func (s Service) checkState() error {
	if !s.Installed() {
		return nil
	}
	ok, err := supervise.OwnsState(supervise.Options{Product: s.Product})
	if err != nil {
		return err
	}
	if !ok {
		return errors.New("installed service uses a different state directory, specify its --state-dir")
	}
	return nil
}

// Install installs the service and starts it. It needs root. A
// supervise.KeptOutError (errors.As) is an install that is done, whose daemon
// another process keeps out of its state directory.
func (s Service) Install(ctx context.Context, placeBinary string) error {
	if os.Geteuid() != 0 {
		return errors.New("install requires root")
	}
	if err := s.CheckOwner(); err != nil {
		return err
	}
	if err := s.checkState(); err != nil {
		return err
	}
	p := s.Product.Resolve()
	return supervise.Install(ctx, s.installing(p, placeBinary), supervise.Exec{Stderr: s.Output})
}

// installing is the install of this service.
func (s Service) installing(p ProductConfig, placeBinary string) supervise.Options {
	// Accept only the explicitly staged identity. Never import environment
	// enrollment or the invoking user's files into a privileged daemon.
	return supervise.Options{Product: p, Interface: true, PlaceBinary: placeBinary, ExpectHeadURL: s.ExpectHeadURL, SourceStateDir: p.StateDir, Out: s.Output, LookupEnv: func(string) (string, bool) { return "", false },
		RequireIngressFilter: s.RequireIngressFilter, AllowUnfilteredInterface: s.AllowUnfilteredInterface, Executable: s.Executable}
}

func (s Service) Uninstall(ctx context.Context) error {
	return s.uninstall(ctx, runtime.GOOS, "/", os.Geteuid(), supervise.Exec{Stderr: s.Output})
}

func (s Service) uninstall(ctx context.Context, goos, root string, euid int, runner supervise.Runner) error {
	if euid != 0 {
		return errors.New("uninstall requires root")
	}
	// The same question leave and logout ask, answered the same way, so that
	// a directory they found to be the service's is one this then removes,
	// and nothing is stopped that could not be tied to the directory given:
	// not a unit that does not read back, and not one systemd runs from
	// somewhere `install` does not put it, which `systemctl stop` would stop
	// by its name all the same.
	p := s.Product.Resolve()
	ours, err := s.supervises(goos, root)
	if errors.Is(err, supervise.ErrNotBooted) {
		// A machine systemd did not start: the unit is a file and no
		// service, nothing runs under it and nobody can be asked about it.
		// Removing it stops nothing, so the file's own word for which
		// directory it names is enough to remove it by.
		ours, err = supervise.UnitFileNamesStateDir(s.unit(goos, root))
	}
	if err != nil {
		return err
	}
	if !ours && supervise.UnitInstalled(goos, root, p.Label) {
		return errors.New("installed service uses a different state directory, specify its --state-dir")
	}
	iface := supervise.UnitIsInterface(goos, root, p.Label)
	removing := s.unit(goos, root)
	removing.Out = s.Output
	if err := supervise.Uninstall(ctx, removing, runner); err != nil {
		// Beside another unit (supervise.OtherUnitError) no cleanup is run either:
		// that service was left as it was, and the resolver may be its own.
		var unstopped *supervise.StopError
		if iface && errors.As(err, &unstopped) {
			// The cleanup below is for a daemon that is gone, and this one
			// may not be: it is left to whoever stops it.
			return fmt.Errorf("%w. The system's resolver configuration may still need restoring: run `sudo %s cleanup --interface` once the daemon has stopped", err, p.Name)
		}
		return err
	}
	if iface {
		if s.cleanup != nil {
			return s.cleanup()
		}
		return s.cleanUpApart(ctx)
	}
	return nil
}

// ResolverError is an uninstall that stopped and removed the service and
// then did not restore the system's resolver configuration, which an
// interface daemon that did not close may have left pointing at itself.
//
// It is the one error of an uninstall that leaves nothing of the uninstall
// itself undone: the service is gone. A command that had more to do after
// the uninstall, a leave with a device to withdraw or a logout with a key to
// delete, goes on and does it, and ends with this error, so that what it
// says is the last thing said and the command does not exit 0 on a machine
// whose resolver may still be the daemon's.
type ResolverError struct {
	// Product is the program's name, for the command that restores it.
	Product string
	Err     error
}

func (e *ResolverError) Error() string {
	restore := fmt.Sprintf("Run `sudo %s cleanup --interface` to restore it", e.Product)
	if errors.Is(e.Err, thisbuild.ErrUnconfirmed) {
		// That command may be the file that was not confirmed.
		restore = fmt.Sprintf("To restore it, install `%s` again from a source you trust, and run its `cleanup --interface` as root", e.Product)
	}
	return fmt.Sprintf("the installed service was stopped and removed, and the system's resolver configuration was not restored: %v. %s", e.Err, restore)
}
func (e *ResolverError) Unwrap() error { return e.Err }

// cleanUpApart restores the resolver after an uninstall by running this
// program's own `cleanup --interface`, as a process of its own.
//
// The cleanup finds the system's resolver commands through its process's
// PATH and starts them with its process's environment (tsnode.CleanUp), and
// an uninstall, a leave or a logout is root's with a PATH and an
// environment root may not have chosen. Nor can they change their own: a
// leave still has the control service to ask after this, a logout its
// files, and an environment is the whole process's, so one that is swapped
// and put back is read by whatever else the process is doing at either
// moment. So the cleanup is given a process to itself, started with
// sysenv.Env and nothing of this one's, and this process's environment is
// never touched.
//
// The command is the one the unit's ExecStopPost names, which every program
// that installs an interface service therefore has, and it is this program
// that is run: the build that is running, and not whatever is at the path it
// was started from by now (thisbuild.Program). A program that names its file
// (Executable) is run from there.
//
// One that is not that build, that cannot be started, or that fails, is a
// ResolverError.
//
// It is the last of an uninstall that has begun, and is not called off with
// the caller's context (supervise.Finishing), nor by a Ctrl-C, which does not
// reach it (supervise.Apart): the service is gone by then, and nothing else
// would restore the resolver after it.
func (s Service) cleanUpApart(ctx context.Context) error {
	own, done := supervise.Finishing(ctx)
	defer done()
	name := s.Product.Resolve().Name
	program, remove, err := s.program(own, name)
	if errors.Is(err, thisbuild.ErrUnconfirmed) {
		return &ResolverError{Product: name, Err: fmt.Errorf("%w, and it was not run. A program that is a universal binary, or the main executable of an app bundle, has to name its file (Service.Executable)", err)}
	}
	if err != nil {
		return &ResolverError{Product: name, Err: fmt.Errorf("this program could not find itself to run its cleanup: %w", err)}
	}
	defer remove()
	cmd := exec.CommandContext(own, program, "cleanup", "--interface")
	cmd.Env = sysenv.Env()
	cmd.Stdout, cmd.Stderr = s.Output, s.Output
	cmd.SysProcAttr = supervise.Apart()
	if err := cmd.Run(); err != nil {
		return &ResolverError{Product: name, Err: fmt.Errorf("`%s cleanup --interface`: %w", name, err)}
	}
	return nil
}

// program is what cleanUpApart starts, and what to call once it has ended.
func (s Service) program(ctx context.Context, name string) (program string, done func(), err error) {
	if s.Executable != nil {
		program, err = s.Executable()
		if err == nil && !filepath.IsAbs(program) {
			// A bare name would be looked for in the caller's PATH.
			err = fmt.Errorf("Service.Executable answers %q, which is not an absolute path", program)
		}
		return program, func() {}, err
	}
	out := s.Output
	if out == nil {
		out = io.Discard
	}
	return thisbuild.Program(ctx, name, out)
}

// Cleanup restores resolver state after an unclean interface shutdown. It is
// the whole of a `cleanup --interface` command: it leaves this process with
// the program's own environment and not the one it was started in
// (tsnode.CleanUp).
func (s Service) Cleanup() error {
	if err := s.CheckOwner(); err != nil {
		return err
	}
	return tsnode.CleanUp(nil, s.Product)
}
