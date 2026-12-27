package sixnet

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"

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
// runs this state directory: a unit is installed, and the state directory it
// starts the daemon on is this product's.
//
// Linux: /etc/systemd/system/<name>.service, whose ExecStart is
// `<binary> serve --state-dir DIR --interface`. macOS:
// /Library/LaunchDaemons/<label>.plist, whose ProgramArguments hold
// `--state-dir` and then DIR. The directory is compared as it is written, and
// again with the redundant parts of the path taken out. A symbolic link to the
// service's directory is another directory here.
//
// False is both "no service is installed" and "one is, for another
// directory": Installed tells them apart. An error is a unit that is there
// and cannot be read, so that which it is cannot be said.
func (s Service) Supervises() (bool, error) {
	return s.supervises(runtime.GOOS, "/")
}

func (s Service) supervises(goos, root string) (bool, error) {
	p := s.Product.Resolve()
	if !supervise.UnitInstalled(goos, root, p.Label) {
		return false, nil
	}
	dirs := []string{p.StateDir}
	if clean := filepath.Clean(p.StateDir); clean != p.StateDir {
		dirs = append(dirs, clean)
	}
	for _, dir := range dirs {
		owns, err := supervise.OwnsState(supervise.Options{Product: p, GOOS: goos, Root: root, StateDir: dir})
		if err != nil {
			return false, fmt.Errorf("the installed service's unit cannot be read, so which state directory it runs on is not known: %w", err)
		}
		if owns {
			return true, nil
		}
	}
	return false, nil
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
// runs that directory, and only then.
//
// A machine has one installed service and may hold more than one identity:
// the one the service runs, and others in directories of their own, run in
// the foreground or by another program. Withdrawing one of those is no reason
// to stop the machine's service, so a service that runs another directory is
// left as it is, which out is told. That needs no privilege. When the unit
// cannot be read nothing is done, and the error says so: the caller withdraws
// nothing.
func Release(ctx context.Context, service Supervisor, out io.Writer) error {
	supervises, err := service.Supervises()
	if err != nil {
		return fmt.Errorf("%w. Nothing was removed", err)
	}
	if supervises {
		return service.Uninstall(ctx)
	}
	if service.Installed() && out != nil {
		fmt.Fprintln(out, "The installed service runs on another state directory, and is left as it is.")
	}
	return nil
}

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
	if os.Geteuid() != 0 {
		return errors.New("uninstall requires root")
	}
	if err := s.checkState(); err != nil {
		return err
	}
	p := s.Product.Resolve()
	iface := supervise.UnitIsInterface(runtime.GOOS, "/", p.Label)
	if err := supervise.Uninstall(ctx, supervise.Options{Product: p, Out: s.Output}, supervise.Exec{Stderr: s.Output}); err != nil {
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
