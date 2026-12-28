package sixnet

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise"
	"github.com/sho/6net/client/internal/tsnode"
)

// Service manages the product's system unit. State and log locations come
// from Product, including when the CLI is launched by the supervisor.
type Service struct {
	Product ProductConfig
	Output  io.Writer
}

func (s Service) Installed() bool {
	return supervise.UnitInstalled(runtime.GOOS, "/", s.Product.Resolve().Label)
}

// CheckOwner prevents a second product taking over the host routes and DNS.
func (s Service) CheckOwner() error {
	return s.checkOwner(runtime.GOOS, "/")
}

func (s Service) checkOwner(goos, root string) error {
	for _, label := range []string{DefaultProduct().Label, "ai.gentility.connector"} {
		if label != s.Product.Resolve().Label && supervise.UnitInstalled(goos, root, label) {
			return errors.New("another connector owns this host, uninstall it before switching products")
		}
	}
	return nil
}

// Supervises reports whether the installed system service is the one that
// runs this state directory: a unit is installed, and the directory it starts
// the daemon on is this product's, by whatever path either names it.
//
// The service's directory is read back from its unit. Linux:
// /etc/systemd/system/<name>.service, the word after `--state-dir` in
// ExecStart. macOS: /Library/LaunchDaemons/<label>.plist, the string after
// `--state-dir` in ProgramArguments. The two directories are then compared as
// real paths, with symbolic links resolved, and by device and inode
// (supervise.RunsStateDir).
//
// False is both "no service is installed" and "one is, for another
// directory": Installed tells them apart. An error is not knowing which: a
// unit that is there and cannot be read, one this program did not write, or a
// directory that cannot be looked at. It names the unit file.
func (s Service) Supervises() (bool, error) {
	return s.supervises(runtime.GOOS, "/")
}

func (s Service) supervises(goos, root string) (bool, error) {
	p := s.Product.Resolve()
	if !supervise.UnitInstalled(goos, root, p.Label) {
		return false, nil
	}
	return supervise.RunsStateDir(supervise.Options{Product: p, GOOS: goos, Root: root})
}

// Supervisor is the machine's installed service, as a device that is being
// withdrawn needs it. Service is one.
type Supervisor interface {
	// Installed reports whether any service of this product is installed.
	Installed() bool
	// Supervises reports whether it runs the state directory in hand.
	Supervises() (bool, error)
	// Uninstall stops and removes it.
	Uninstall(context.Context) error
}

// Release takes a state directory out of the installed service's hands, before
// the device in it is withdrawn. It uninstalls the service when the service
// runs that directory, and only then, and reports whether it did.
//
// A machine has one installed service and may hold more than one identity:
// the one the service runs, and others in directories of their own, run in
// the foreground or by another program. Withdrawing one of those is no reason
// to stop the machine's service, so a service that runs another directory is
// left as it is, which out is told. That needs no privilege. When the unit
// cannot be read nothing is done, and the error says so: the caller withdraws
// nothing.
//
// Nor is anything done for a directory the withdrawal would then refuse. The
// device is withdrawn by taking its state directory (state.Exclusive), which
// refuses one that is itself a symbolic link, one that is another account's,
// and one its group or everybody may write in. Each is refused here, by the
// same check (state.Fit), before the service is looked at: found after the
// service was gone, it would leave the machine with a device and nothing to
// run it. A link earlier in the path is none of those, and is followed.
//
// What cannot be asked beforehand is whether the directory is free. The
// service's own daemon holds it until the service is stopped.
func Release(ctx context.Context, dir string, service Supervisor, out io.Writer) (uninstalled bool, err error) {
	if err := state.Fit(dir); err != nil {
		return false, fmt.Errorf("%w. Nothing was removed", err)
	}
	supervises, err := service.Supervises()
	if err != nil {
		return false, fmt.Errorf("%w. Nothing was removed", err)
	}
	if supervises {
		if err := service.Uninstall(ctx); err != nil {
			return false, err
		}
		return true, nil
	}
	if service.Installed() && out != nil {
		fmt.Fprintln(out, "The installed service runs on another state directory, and is left as it is.")
	}
	return false, nil
}

// Unfinished is what leave says when the installed service has been removed
// and the device was then not withdrawn, which err says why. What a
// withdrawal that fails says of the machine, that nothing was removed from
// it, is true of one that had no service to remove and not of this one, so
// it is said over again here as it now stands.
func Unfinished(err error) error {
	why := err.Error()
	for _, untrue := range []string{" Nothing was removed from this machine.", " Nothing was removed."} {
		why = strings.ReplaceAll(why, untrue, "")
	}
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
	// Accept only the explicitly staged identity. Never import environment
	// enrollment or the invoking user's files into a privileged daemon.
	opts := supervise.Options{Product: p, Interface: true, PlaceBinary: placeBinary, SourceStateDir: p.StateDir, Out: s.Output, LookupEnv: func(string) (string, bool) { return "", false }}
	return supervise.Install(ctx, opts, supervise.Exec{Stderr: s.Output})
}

func (s Service) Uninstall(ctx context.Context) error {
	return s.uninstall(ctx, runtime.GOOS, "/", os.Geteuid(), supervise.Exec{Stderr: s.Output})
}

func (s Service) uninstall(ctx context.Context, goos, root string, euid int, runner supervise.Runner) error {
	if euid != 0 {
		return errors.New("uninstall requires root")
	}
	// The same question leave and logout ask, answered the same way, so that
	// a directory they found to be the service's is one this then removes.
	p := s.Product.Resolve()
	if supervise.UnitInstalled(goos, root, p.Label) {
		ours, err := s.supervises(goos, root)
		if err != nil {
			return err
		}
		if !ours {
			return errors.New("installed service uses a different state directory, specify its --state-dir")
		}
	}
	iface := supervise.UnitIsInterface(goos, root, p.Label)
	if err := supervise.Uninstall(ctx, supervise.Options{Product: p, GOOS: goos, Root: root, Out: s.Output}, runner); err != nil {
		return err
	}
	if iface {
		return s.Cleanup()
	}
	return nil
}

// Cleanup restores resolver state after an unclean interface shutdown.
func (s Service) Cleanup() error {
	if err := s.CheckOwner(); err != nil {
		return err
	}
	return tsnode.CleanUp(nil, s.Product)
}
