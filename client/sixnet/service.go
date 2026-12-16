package sixnet

import (
	"context"
	"errors"
	"io"
	"os"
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
