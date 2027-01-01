// Package supervise renders and manages launchd and systemd service units for
// 6net connectors and companion user units.
package supervise

import (
	"context"
	"io"

	internal "github.com/sho/6net/client/internal/supervise"
)

const DefaultLabel = internal.DefaultLabel

var (
	ErrPlaceBinaryPath      = internal.ErrPlaceBinaryPath
	ErrBinaryAndPlaceBinary = internal.ErrBinaryAndPlaceBinary
	// ErrUntrustedBinary is an Install by root refused, before anything is
	// written or stopped, because the daemon would run as root from a binary
	// another account could replace: one that is not a regular file root owns
	// and nobody else can write, or that is in a directory of which the same
	// is not true, all the way up. It is asked wherever the daemon runs as
	// root, which is every Install on macOS, with Options.Interface or
	// without, and an Install with Options.Interface on Linux. Install from a
	// path that only root can change, or have a copy placed at one with
	// Options.PlaceBinary. A binary that is missing, or cannot be read, is
	// refused too, with the system's own error and not this one.
	ErrUntrustedBinary = internal.ErrUntrustedBinary
	// ErrUnconfirmed is an Install with Options.PlaceBinary refused, with
	// nothing placed and nothing stopped, because the copy made of this
	// program could not be confirmed as the build that is running: its file is
	// another by now, or it is a universal binary or the main executable of an
	// app bundle, which names its file with Options.Executable and is then
	// never refused so. Only macOS answers it: Linux has the running build in
	// hand whatever became of its file.
	ErrUnconfirmed = internal.ErrUnconfirmed
	// ErrUnitMasked is an Install refused, before anything is written,
	// because the unit is masked: the first file by its name that systemd
	// would read is a link to /dev/null or an empty file, wherever that
	// file is and whether or not systemd has read it, or systemd has the
	// unit as masked. The error names the mask and says what takes it away.
	ErrUnitMasked = internal.ErrUnitMasked
	// ErrUnitLeadsNowhere is an Install refused, before anything is written
	// or stopped, because the first file by the unit's name that systemd
	// would read is a link that leads nowhere: systemd enables no unit by
	// that name while the link is there. The error names the link.
	ErrUnitLeadsNowhere = internal.ErrUnitLeadsNowhere
	// ErrUnitElsewhere is an Install with an enrollment to stage refused,
	// before anything is written or stopped, because the service that is
	// installed runs the daemon on another state directory than the one the
	// install was given.
	ErrUnitElsewhere = internal.ErrUnitElsewhere
	// ErrUnitDropIn is an Install with an enrollment to stage refused,
	// before anything is written or stopped, because a drop-in of the unit
	// sets ExecStart, or cannot be read to see that it sets none (systemd
	// would start what the drop-in says, whatever the unit says), or because
	// one of the unit's own is a link that leads nowhere, a directory, or a
	// file with a section heading that does not end (systemd would not enable
	// the unit). The error names the drop-in.
	ErrUnitDropIn = internal.ErrUnitDropIn
	// ErrDaemonElsewhere is an Install with an enrollment to stage refused,
	// before anything of the installation is written or stopped, because
	// nothing holds the state directory the install was given and the
	// system's lock table names a process of the installed service as
	// holding another, which the error names. A service whose daemon the
	// table shows on no other directory is not refused. Linux only.
	ErrDaemonElsewhere = internal.ErrDaemonElsewhere
	// ErrJoinBegun is an Install with Options.ReplaceIdentity refused because
	// the state directory holds no identity yet, the enrollment on offer is
	// staged there already, and a daemon has begun to join with it. It is
	// made before anything is written or stopped, or, when the join began
	// while the install ran, with the daemon stopped and before the state
	// directory is changed: the service is then started again.
	ErrJoinBegun = internal.ErrJoinBegun
)

type (
	Options    = internal.Options
	Unit       = internal.Unit
	Runner     = internal.Runner
	Exec       = internal.Exec
	StopError  = internal.StopError
	Activation = internal.Activation
	// WouldReplaceError is an Install refused because going on would replace
	// the identity the machine holds, and Options.ReplaceIdentity was not
	// set. Its text names no command-line flag: a program that gives its
	// user one says so itself, from what the error carries (errors.As).
	// One made with the daemon stopped, for an identity it earned while the
	// install ran, says so (Late).
	WouldReplaceError = internal.WouldReplaceError
	// UsedEnrollmentError is an Install refused because the enrollment it
	// is offered was used already for the identity the machine holds, by
	// the daemon's own record of it, or may have been. It is refused with
	// or without Options.ReplaceIdentity, and carries which copy to delete
	// (errors.As). It is made before anything is written or stopped, or,
	// when the daemon joined with the enrollment while the install ran,
	// with the daemon stopped and before the state directory is changed
	// (Late): the service is then started again.
	UsedEnrollmentError = internal.UsedEnrollmentError
	// OutdatedEnrollmentError is an Install refused because the enrollment
	// in its environment carries no date, a copy of it is staged in the
	// state directory, and the date on that copy has passed. It is refused
	// before anything is written, and carries the node the machine is, if
	// it is one (errors.As).
	OutdatedEnrollmentError = internal.OutdatedEnrollmentError
)

// Install installs and activates the connector's system service unit.
//
// A state directory that is itself a symbolic link is refused before anything
// is written or stopped, as the daemon refuses one. The directory is looked at
// again once it is locked, and before the service is started.
func Install(ctx context.Context, opts Options, runner Runner) error {
	return internal.Install(ctx, opts, runner)
}

// Uninstall stops supervision and removes the unit without removing identity state.
func Uninstall(ctx context.Context, opts Options, runner Runner) error {
	return internal.Uninstall(ctx, opts, runner)
}

// Activate runs the supervisor activation state machine for a companion unit
// (such as a per-user launchd agent or systemd --user service).
func Activate(ctx context.Context, runner Runner, a Activation, changed, restart bool, out io.Writer) error {
	return internal.Activate(ctx, runner, a, changed, restart, out)
}

// RenderLaunchd renders the macOS launchd daemon plist for u.
func RenderLaunchd(u Unit) (string, error) { return internal.RenderLaunchd(u) }

// RenderSystemd renders the Linux systemd service unit for u.
func RenderSystemd(u Unit) (string, error) { return internal.RenderSystemd(u) }

// UnitInstalled reports whether the connector unit for label exists under root on goos.
func UnitInstalled(goos, root, label string) bool { return internal.UnitInstalled(goos, root, label) }

// UnitIsInterface reports whether the installed unit runs in interface mode.
func UnitIsInterface(goos, root, label string) bool {
	return internal.UnitIsInterface(goos, root, label)
}

// OwnsState reports whether the installed unit runs against opts.StateDir.
func OwnsState(opts Options) (bool, error) { return internal.OwnsState(opts) }

// UnitStateDir reads back from the installed unit the state directory it
// starts the daemon on. A unit this package did not write is an error.
func UnitStateDir(opts Options) (string, error) { return internal.UnitStateDir(opts) }

// RunsStateDir reports whether the installed unit starts the daemon on
// opts.StateDir, by whatever path either names that directory. On Linux
// systemd is asked what it runs, and the answer must be the unit as it is
// written (Options.Show).
func RunsStateDir(opts Options) (bool, error) { return internal.RunsStateDir(opts) }

// NoUnitElsewhere is nil when the machine has no unit by this product's name
// other than where Install puts one, and an error that says where it is when
// it has. A caller that found no unit installed asks it before it concludes
// that the machine has no service.
func NoUnitElsewhere(opts Options) error { return internal.NoUnitElsewhere(opts) }

// CheckPlacement verifies that every directory above path is safe for root to
// place a supervised binary under.
func CheckPlacement(path string) error { return internal.CheckPlacement(path) }
