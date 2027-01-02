// Package state persists 6net node identity, staged enrollments, status
// snapshots, and private network check observations with atomic writes and
// restrictive file permissions.
package state

import internal "github.com/sho/6net/client/internal/state"

const (
	// NoRevision marks that no config document has been applied yet (-1, since
	// revision 0 is a valid document).
	NoRevision = internal.NoRevision

	// TSNetDir is the subdirectory inside a state directory where tsnet keeps
	// its own node key state.
	TSNetDir = internal.TSNetDir

	// FaultOwner is a thing that belongs to another account than root. An
	// install (supervise.Install) gives it to root.
	FaultOwner = internal.FaultOwner
	// FaultWritable is a thing of root's that its group or others may write to.
	FaultWritable = internal.FaultWritable
	// FaultKind is a thing that is not what the client makes by that name: a
	// link, whoever owns it and wherever it leads, a pipe, or a directory in the
	// name of a file, say. It is removed by hand.
	FaultKind = internal.FaultKind
)

var (
	ErrNotEnrolled  = internal.ErrNotEnrolled
	ErrNoEnrollment = internal.ErrNoEnrollment
	ErrNoStatus     = internal.ErrNoStatus

	// ErrBusy is a state directory that something else holds: another
	// program that is running the device in it, or a command that is
	// changing its identity. Everything that brings a node up on a state
	// directory takes the directory first and keeps it until the node is
	// down (sixnet.Client.Run, join.Run, egress.RunRelay, egress.RunProxy,
	// embedded.Join and embedded.Rejoin, and the gateway), so two of them
	// never run one identity at once, and each answers a directory that is
	// taken with this (errors.Is). Nothing waits for the directory.
	//
	// The error they answer with also carries the exit code
	// exitcodes.Temporary (exitcodes.Of), which is what the 6net binaries
	// exit with. What an application does with it is the application's:
	// say that the device is already running, or try again later.
	//
	// An application that holds the directory itself, for an embedded node
	// it has not closed, gets the same error from a second Join or Rejoin,
	// and that one is ErrHeldHere as well: a node that ended holds its
	// directory until Close. From sixnet.Client.Run ErrBusy is another
	// program's hold alone.
	ErrBusy = internal.ErrBusy

	// ErrHeldHere is a state directory that this same program holds: for a
	// node it has not closed, for one that is closed and whose engine is not
	// down yet, or for a call on the directory that has not returned. No
	// other program has to be stopped. Close the node, and try again in this
	// same program: the directory is let go as soon as the engine is down. An
	// engine that never is keeps it until the program ends.
	//
	// From sixnet.Client.Run it is not ErrBusy, so a program that ends where
	// another one has its directory does not end for itself. From everything
	// else that takes a directory it is ErrBusy too. Its exit code is
	// exitcodes.Temporary either way.
	ErrHeldHere = internal.ErrHeldHere

	// ErrNoLocks is a state directory on a file system that does not take
	// the lock, so that whether it is held cannot be told. It is not
	// ErrBusy, and trying again does not help: the error carries the exit
	// code exitcodes.Usage (exitcodes.Of), which the 6net binaries exit
	// with and which the unit `6net install` writes does not start the
	// daemon again on. An application says so to its operator and stops.
	ErrNoLocks = internal.ErrNoLocks

	// ErrOpenDir is a state directory that its group, or everybody, may
	// write in. The daemon and the commands take none, and nor does a node
	// with an interface that root brings up on Linux. sixnet.Client.Run
	// returns it with exitcodes.Usage: only a person can mend it, so do not
	// restart on it.
	ErrOpenDir = internal.ErrOpenDir
	// ErrLinkedDir is a state directory named by a symbolic link, which the
	// daemon and the commands do not follow. sixnet.Client.Run returns it
	// with exitcodes.Usage, as it does ErrOpenDir.
	ErrLinkedDir = internal.ErrLinkedDir
)

type (
	// HeldDirError is a state directory that is locked while its lock file
	// (`.lock`, in the directory) is free: the holder is a 6net from before
	// the lock was a file, a current 6net whose lock file was removed while
	// it ran, or another program that has the directory open and has locked
	// it. It is ErrBusy to errors.Is, and carries the exit code
	// exitcodes.Temporary like any held directory; its own text says which
	// case this is, and names the process the system's lock table gives as
	// the one that took the directory's lock, where it gives one (PID,
	// Command, UID; Linux). That process may have handed the directory on and
	// ended, so it is a place to look and not a holder. Command has the
	// terminal's controls taken out of it. UID is -1 where it is not known.
	//
	// Root's daemon on Linux (sixnet.Client.Run) passes a holder over that can
	// be no 6net, where the lock file decides for the directory (the client's
	// README). It ends with a HeldDirError where it finds later that the holder
	// may be an older 6net, or that the lock file is gone or another one.
	HeldDirError = internal.HeldDirError
	// LockFileError is a state directory whose lock file is not one 6net
	// made: a link, something that is not a regular file, a file its group
	// or everybody may open, one that is neither the directory owner's,
	// root's, nor the running account's, or one the running account may not
	// open. It carries the exit code exitcodes.Usage, and nothing is started
	// again for it.
	LockFileError = internal.LockFileError
	// OtherOwnerError is a state directory that belongs to another account
	// (UID) than the one the program runs as (errors.As). sixnet.Client.Run
	// returns it with exitcodes.Usage in interface mode. In userspace mode it
	// has no exit code, and a restart can mend it: until a volume is mounted,
	// the directory in its place is root's.
	OtherOwnerError = internal.OtherOwnerError
	// NotRootsError is sixnet.ErrStateNotRoots, with the first thing the start
	// is refused for (errors.As): its Path, what is wrong with it (Fault), the
	// account it belongs to (UID) and, for FaultWritable and FaultKind, its
	// Mode. Where the thing is the state directory itself the error is an
	// OtherOwnerError too.
	//
	// Path is as it was found, and under `tailscale` may be a name another
	// account chose: put it through sixnet.SanitizeTerminal before a terminal
	// has it. Error has done so.
	NotRootsError = internal.NotRootsError
	// NotRootsFault is what is wrong with the thing a NotRootsError names:
	// FaultOwner, FaultWritable or FaultKind.
	NotRootsFault = internal.NotRootsFault

	Store               = internal.Store
	Node                = internal.Node
	Enrollment          = internal.Enrollment
	Status              = internal.Status
	OrgStatus           = internal.OrgStatus
	ServiceStatus       = internal.ServiceStatus
	EgressStatus        = internal.EgressStatus
	EnrollmentsStatus   = internal.EnrollmentsStatus
	UDPProbe            = internal.UDPProbe
	PeerPath            = internal.PeerPath
	NetCheck            = internal.NetCheck
	OriginMismatchError = internal.OriginMismatchError
)

// New returns a Store rooted at dir (or DefaultDir when dir is empty).
func New(dir string) *Store {
	if dir == "" {
		dir = DefaultDir()
	}
	return &Store{Dir: dir}
}

// DefaultDir returns the default per-user state directory for 6net.
func DefaultDir() string { return internal.DefaultDir() }

// IsNotEnrolled reports whether err means no node credential is stored.
func IsNotEnrolled(err error) bool { return internal.IsNotEnrolled(err) }

// IsNoEnrollment reports whether err means no staged enrollment is stored.
func IsNoEnrollment(err error) bool { return internal.IsNoEnrollment(err) }

// IsNoStatus reports whether err means no daemon status snapshot has been written.
func IsNoStatus(err error) bool { return internal.IsNoStatus(err) }

// ValidateGateway verifies that address is inside the 6net overlay range and
// port is a valid TCP port (1..65535).
func ValidateGateway(address string, port int) error {
	return internal.ValidateGateway(address, port)
}
