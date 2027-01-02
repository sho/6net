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
	// ErrUntrustedDirectory is an Install by root refused, before anything is
	// written or stopped, because its state or its log directory is not one
	// the daemon may be given. The error names the path that is wrong and says
	// what is wrong with it. That only root can change a directory means here
	// that it and every directory on the way to it, from / down, are owned by
	// root and writable by nobody else. What is missing at the end
	// of a path is made by the install. A symbolic link on the way is followed
	// when root owns it. The state directory itself may be no link, and an
	// error that is neither of these two says so.
	//
	// On macOS, where the daemon runs as root and has no service user, it is
	// asked of every Install, with Options.Interface or without:
	//
	//   - only root can change the state directory and the log directory, by
	//     their mode or by an access list, on a volume that holds to ownership;
	//   - in them, the service's two log files, the names this library keeps
	//     its state by, and everything under the engine's directory
	//     (`tailscale`) are missing, or are files that root owns and nobody
	//     else can write, with one name, and no links.
	//
	// On Linux it is asked of the state directory, which Install gives to the
	// account the daemon runs as, with the client's own files in it:
	//
	//   - with Options.Interface the daemon runs as root. Only root can change
	//     the directories on the way, and the state directory is missing, or is
	//     root's or the service user's and writable by nobody else. Where
	//     everything the client keeps in it is root's, it is one the daemon starts
	//     on (CheckStart), and the error is that start's own. Where the
	//     directory or any of that is the service user's, all of it is root's or
	//     that account's, `tailscale` is missing or a directory, and what the
	//     install reads there or gives, the identity, an enrollment, the record of
	//     who the device was given to and the lock files, is missing or a plain
	//     file that nobody else can write. What it removes may be anything, and so
	//     may an enrollment beside an identity, which is removed too, unless
	//     Options.ReplaceIdentity has the install read it;
	//   - without it the daemon runs as the service user. The state directory is
	//     that account's already, whatever is above it, or it is missing or
	//     root's, where only root can change it. The same names are missing, or
	//     are root's or the service user's;
	//   - one of those files that has another name as well is refused where it
	//     would be given: any of root's that goes to the service user, and a lock
	//     file that comes to root.
	//
	// A log directory is never refused on Linux. One that is there is left as
	// it is, and one that Install makes is given to the service user where the
	// daemon runs as that account.
	//
	// Any other name in a directory is not looked at, and is the caller's to
	// answer for. Install does not give it with the directory either: it keeps
	// its owner, its mode and its contents, and nothing is said of it.
	//
	// What Install gives the service user with the directory on Linux is the names
	// this library keeps its state by, what it had not finished writing, and
	// everything under `tailscale` and under `accounts`, the 6net command's login.
	// Of those a link, a device and what is a third account's are left, and so is a
	// file with another name as well. Options.Out is told of each that is not the
	// daemon's account's already.
	//
	// Root is given the directory and its lock files, and nothing else. What the
	// client has in it is then made by root: Install reads what it keeps, checks
	// each field of it, and writes it in new files. Those are the identity without
	// the revision it was at, or else an enrollment that waits there, the record of
	// who the device was given to, the keys it joined with, that it was changed
	// from userspace mode, and where a release is told of. The daemon is sent its
	// configuration again, and takes from it the origin, where a device that leaves
	// says so. What the identity, or an enrollment of the service user's, had for
	// one is not kept, so the origin of the first configuration is adopted
	// unchecked: there is nothing to compare it with, and a configuration that
	// names another is refused only from then on. Until the first the device cannot
	// leave. Everything else of the client's there is removed: a login too, which is
	// the service user's and not root's to act as, and Options.Out says so, and
	// names what was dropped. ErrUnfitIdentity is an
	// Install refused for what it was to keep, and UnconfirmedHeadError one that
	// was not told which control server to expect.
	//
	// Where the daemon is to run as the other account than it did, root after
	// the service user or the service user after root, Install stops the service
	// and takes the directory's lock before it gives anything, and writes the
	// unit after. Refused before it gives anything, it leaves the directory and
	// the unit as they were, and starts the service again if it stopped it. From
	// then on a failure leaves the service stopped and gives nothing back, and
	// Install called again goes on from there. Until it has, the unit is the old
	// one. The daemon it runs does not start on a directory that is the other
	// account's, at a boot of the machine either, and root's does not start on
	// one that is root's with something the client keeps in it that is not
	// (sixnet.ErrStateNotRoots). A directory that goes to the service user is
	// root's until the client's files in it are given, and root's daemon starts
	// on it until then. An enrollment the install brings there is not staged by
	// then. One that is staged in the directory already keeps its name
	// throughout (Options.ReplaceIdentity).
	//
	// Nothing is mended: a directory that is a third account's is refused and
	// not taken over. No option turns it off. CheckDirectories asks the same
	// beforehand.
	ErrUntrustedDirectory = internal.ErrUntrustedDirectory
	// ErrDirectoryUnread is the same Install refused, before anything is
	// written or stopped, because something on the way to one of the
	// directories, or in it, could not be looked at, because a symbolic link
	// on the way leads nowhere, because the system takes the path to another
	// place than its names lead to one by one, or on Linux because the service
	// user could not be looked up (Options.Account). From CheckDirectories it
	// is no answer, and not a pass: an account that is not root cannot look
	// into a directory that is root's alone.
	ErrDirectoryUnread = internal.ErrDirectoryUnread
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
	// ErrUnitNotAFile is an Install or a PlanInstall refused, before anything is
	// written or stopped, because something other than a regular file is at the
	// path of the service's file: a link, whatever it leads to, a pipe, a
	// directory, a device or a socket. The error names what is there, where a
	// link leads, and what puts it right. On Linux a link to /dev/null is
	// ErrUnitMasked and one that leads nowhere ErrUnitLeadsNowhere. Any of the
	// three is also an Install that found at its write what came to be there
	// while it ran. That is left as it is, and the error says what was done by
	// then.
	//
	// It is the error of UnitStateDir, RunsStateDir and OwnsState as well, where
	// what is there cannot be read as a file. None of them waits for it.
	ErrUnitNotAFile = internal.ErrUnitNotAFile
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
	// the unit). It is also any Install by root on Linux refused as early because a
	// drop-in sets User to another account than the one the daemon is to run as, or
	// cannot be read to see that it does not. The error names the drop-in.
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
	// ErrUnfitIdentity is an Install with Options.Interface refused on Linux
	// because the identity, or the enrollment, that the service user has kept in
	// the state directory cannot be kept: it is not a plain file, or a field of it
	// is not one an install takes over, which the error names, or the system did
	// not let it be read (errors.Is finds the system's error). A field is taken over
	// as this library writes it, but for a gateway on this machine, which is a
	// development one. An enrollment also has to name what the daemon joins with: an
	// https control server with no path, or an http one on loopback, a gateway and
	// its certificates. It is made before
	// anything is written or stopped, or, where that account changed it while the
	// install ran, with the daemon stopped and before the client's files are
	// changed: the service is then started again. The error says what to do: the
	// machine is enrolled again, but for what the system did not let be read and for
	// a record of who the device was given to that cannot be read.
	ErrUnfitIdentity = internal.ErrUnfitIdentity
	// ErrPlanNeedsRoot is a PlanInstall by another account than root, with the exit
	// code exitcodes.Usage. Another account's Install does not do what root's does.
	ErrPlanNeedsRoot = internal.ErrPlanNeedsRoot
	// ErrNoIPv6 is an Install with Options.Interface refused on a Linux system whose
	// IPv6 cannot be used, for a daemon that has yet to join. It is made before
	// anything is written or stopped, with the head not asked, and carries the exit
	// code exitcodes.Usage. Make the system's IPv6 usable and install again, or run
	// the node in userspace mode. A daemon that has its identity is installed, and
	// comes up once there is IPv6. What the daemon's own first join is refused with is
	// sixnet.ErrNoIPv6.
	ErrNoIPv6 = internal.ErrNoIPv6
	// ErrTakeableUnknown is a CheckTakeable that could not tell whether another program
	// has the state directory. On a system that has no table of locks, as macOS, it is
	// errors.ErrUnsupported as well.
	ErrTakeableUnknown = internal.ErrTakeableUnknown
)

type (
	Options    = internal.Options
	Unit       = internal.Unit
	Runner     = internal.Runner
	Exec       = internal.Exec
	StopError  = internal.StopError
	Activation = internal.Activation
	// OtherUnitError is an Uninstall on Linux that found the service's name to be another
	// unit's: systemd has it as that one's, whatever is at the service's path, or systemd
	// does not say and there is a link to another unit there, which is a link to a file by
	// another name in a directory systemd loads units from, or through a link by such a
	// name there. Its text says which it found, and calls Unit another service only where
	// such a link leads to it. It is returned last, when the rest was done: what was at
	// the path is removed, and a systemd that runs has read its units again. Unit, which
	// is never empty, names the other unit, which was neither stopped nor disabled. Where
	// systemd's answer does not tell this service from another, Unit is the name it has,
	// which may be that of this service's own file, kept elsewhere. It is no StopError,
	// and a caller tells it with errors.As.
	//
	// What it says of this service depends on Unconfirmed:
	//
	//   - false: systemd had the service's name as one of Unit's, and knew no process
	//     by it that is not Unit's. A daemon of this service that was running when
	//     systemd came to read the name that way is one it may know no longer, and then no
	//     command to systemd reaches it, or may have as Unit's, and then a stop of Unit
	//     stops it too. Where the system's lock table names a process for the state
	//     directory, the error's text names it.
	//   - true: systemd did not say whose the name is, or does not run, and Unit is the
	//     name of the file the link led to. The service by this name may still be running.
	//
	// Where what is at the path cannot be removed or systemd cannot be told, that failure is the
	// error, and not this one.
	OtherUnitError = internal.OtherUnitError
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
	// UnconfirmedHeadError is an Install with Options.Interface refused on Linux
	// because root's daemon would run on an identity, or on an enrollment, that the
	// service user has kept until now, and the control server it names is not the
	// one in Options.ExpectHeadURL, or that is empty. The control server says who
	// the device's peers are and what its routes are, so a person, or a program
	// that knows the address, says which it is. The case of the
	// scheme and of the host, slashes at the end, and the port where it is the
	// scheme's own (443, or 80 for http) make no difference. Everything else does:
	// the letters of a path, and a dot after the host's name.
	//
	// It carries the address that is named (errors.As), for a program that asks
	// and calls Install again with it. It is made before anything is written or
	// stopped, or, where that account changed the address while the install ran,
	// with the daemon stopped (Late): the service is then started again.
	//
	// HeadURL and NodeID are what the service user's files name, and HeadURL is
	// written the one way there is for that control server, which is how the install
	// keeps it: the scheme and the host in lower case, and nothing of what makes no
	// difference. Each was
	// checked first and is printable ASCII with no space, so it may be printed as it
	// is; a file with anything else in them is ErrUnfitIdentity, which does not
	// repeat the value. That says nothing of whose address it is: have the person
	// compare it with one they were given elsewhere. StateDir and Expected are the
	// caller's own, as it gave them. Error cleans them all.
	//
	// An enrollment out of the install's environment, or out of a directory that is
	// not the service user's, is not asked about.
	UnconfirmedHeadError = internal.UnconfirmedHeadError
	// KeptOutError is an Install that did all it does, and whose daemon does not run
	// because a process that is not the service's has the lock on its state
	// directory (errors.As).
	//
	// Install returns it on Linux alone, and after everything else: the unit is
	// written, the service is enabled and started, and all of that is said on
	// Options.Out, its last line included. Nothing of it is undone, and nothing is
	// left to do but to end that process: systemd starts the daemon again until it
	// has the directory. So it is not state.ErrBusy to errors.Is, which is an Install
	// that changed nothing, and it has no exit code of its own (exitcodes.Of):
	// `6net install` ends with exitcodes.NotRunning.
	//
	// It is what the system's lock table said at the end of a short check. The same
	// process was named at every look of its last part, and no process of the service
	// had the directory at any look, or its lock file at every look of that part. It
	// may be out of date when it is read. It is not made where nobody is named, as for
	// a daemon that is slow to start, one that takes no lock, and one that ended for a
	// reason of its own. Where the table, or
	// whose a process is, could not be read, Options.Out says so. So no error is not
	// a daemon that runs.
	KeptOutError = internal.KeptOutError
	// KeptOutHolder is one process a KeptOutError names: the one that took the lock.
	// Where that has ended (Ended), another has what it opened, and the lock with it.
	// UID is -1 and Command "" where they are not known. A process names itself:
	// control and format characters are replaced in Command.
	KeptOutHolder = internal.KeptOutHolder
	// Starting is what Options.BeforeStart is told of the install that calls
	// it.
	//
	// BeforeStart is for a program that keeps files of its own beside the
	// client's in the state directory, which have to be the daemon's account's
	// before the daemon starts. Install calls it once, in every install that
	// comes so far, at one place: after the state directory and the client's own
	// files in it are the daemon's account's and an enrollment is staged, where
	// there is one, and before the unit is written and before any `systemctl
	// enable`, `start` or `restart`, or `launchctl bootstrap` or `kickstart`. An
	// install that is refused before that place does not call it, and no other
	// starts the service by the unit it had.
	//
	// To is what Options say: the service user on Linux without
	// Options.Interface, and root otherwise. From is decided as the install
	// begins, before anything is given, by the first of these that holds:
	//
	//   - the other account, where a daemon has left something in the state
	//     directory and the directory, or any of what a daemon leaves there, is
	//     that account's. An enrollment and the lock file are not among that;
	//   - the other account, where the unit file that is installed runs the
	//     daemon as it (User=, and root without one). The file is read and no
	//     drop-in of it is;
	//   - To, where a daemon has left something there, or there is a unit file;
	//   - "", where there is neither: nothing shows that a daemon of the client's
	//     has run on the directory. Files of the program's own can be there all
	//     the same, and whose they are is for the function to look at.
	//
	// Those two are all it is read from: the files first, and then the unit
	// file's own User=. Neither systemd nor a process is asked. Where a drop-in
	// sets User=, the daemon may have run as another account than From says.
	//
	// An install that is run again after one that failed, or was killed, in the
	// function is told the same From and To: the directory is To's by then, and
	// the unit file is the old one. With no unit file, as after an uninstall, it
	// is not: the files are To's, and nothing says any more that they were not.
	//
	// So the function brings the program's files to To every time, whatever From
	// says.
	//
	// Stopped says that no daemon of the service runs and that the install holds
	// the directory's lock. It is so wherever From is the other account, wherever
	// Install stages an enrollment, and wherever it gives To the directory or
	// something in it that the daemon opens, as one that root made for the
	// service user. One that was missing, and that Install makes with nothing to
	// stage, is given with nothing stopped, unless From is the other account.
	// Otherwise the service is as it was found, and a daemon of
	// To's may be running on the directory: it is restarted after, if the unit or
	// the binary changed.
	//
	// Dir is the state directory, open for reading. It is for the time of the
	// call only, and the install closes it. Where Stopped is true it is the
	// directory the install holds. Otherwise the install holds nothing: it is the
	// one by the directory's name as the function is called, and a program that
	// has to keep others out of its files takes a lock of its own. The function
	// reaches the program's files through Dir (openat, fchownat and the like),
	// and not by a path: what the path leads to can change under it.
	//
	// A process of the service user's that is not the service's may be running all
	// the while, and what the program keeps in the directory is that account's to
	// change until the function has given it. Going to root, the function gives a
	// directory of its own first, and then looks in it for links and for files with
	// another name, which are not given. Going to the service user, that account can
	// rename and replace what is in the state directory by then. Either way the
	// function changes what it has opened, follows no link, and gives no file that
	// has another name.
	//
	// Where Stopped is true the function has two minutes, on a context that does
	// not end with the caller's. Otherwise the context is the caller's. An error
	// ends the install. Where Stopped is true the service is left stopped, with
	// its unit as it was, and what was given and staged stays so. Otherwise the
	// service is not touched. The error Install answers wraps it and says to run the
	// install again, which goes on with what was staged, and calls the function
	// again. That is so for the same call with the same enrollment, and for one
	// with no enrollment on offer. A panic is not caught: the
	// directory is let go, and nothing is started.
	//
	// The function calls none of Install, Uninstall and PrepareDirectories.
	Starting = internal.Starting

	// InstallPlan is what an Install would do to the service (PlanInstall). Way is
	// what it does, and Service whether there is anything for it to interrupt. Reasons
	// are all there are for a Way that is not InstallLeaves, in the order of the
	// constants.
	//
	// A later release may add a reason, a way or an answer for the service. Go by Way
	// for a reason you do not know. Take a Way you do not know for one that stops the
	// service, and a Service you do not know for one that is up: Interrupts does.
	//
	// The plan beside an error is empty, and Interrupts is true of it: do not go by a
	// plan that came with an error.
	//
	// String is the plan as a sentence for a person, and no text to go by.
	InstallPlan = internal.InstallPlan
	// InstallWay is what an Install does to the service.
	InstallWay = internal.InstallWay
	// InstallReason is a reason for an Install to restart or to stop the service. A later
	// release may add one: a caller goes by Way for a reason it does not know.
	InstallReason = internal.InstallReason
	// ServiceNow is whether the service is up.
	ServiceNow = internal.ServiceNow
)

const (
	// InstallLeaves stops nothing, and starts the service if it is down.
	InstallLeaves = internal.InstallLeaves
	// InstallRestarts writes the unit, or the binary, and restarts the service.
	InstallRestarts = internal.InstallRestarts
	// InstallStops stops the service, holds the state directory while it changes it,
	// and starts the service. Options.BeforeStart is told Stopped in this case and in
	// no other.
	InstallStops = internal.InstallStops

	// ReasonEnrollment is an enrollment to stage, in place of an identity or not. It
	// stops the service.
	ReasonEnrollment = internal.ReasonEnrollment
	// ReasonAccount is a state directory, or something in it, that has to become
	// another account's, or a unit that runs the daemon as the other one: the file, what
	// systemd has loaded of it, or what the daemon that runs was started by. It stops
	// the service.
	ReasonAccount = internal.ReasonAccount
	// ReasonUnit is a unit whose text changes. By itself it restarts the service.
	ReasonUnit = internal.ReasonUnit
	// ReasonNotLoaded is, on Linux, a unit that has changed since systemd loaded it, or a
	// drop-in of it that has. Which of them is not known. By itself it restarts the
	// service.
	ReasonNotLoaded = internal.ReasonNotLoaded
	// ReasonDaemon is, on Linux, a daemon that was started with another command than the
	// unit's, or as an account that is neither root nor the service user. By itself it
	// restarts the service.
	ReasonDaemon = internal.ReasonDaemon
	// ReasonBinary is Options.PlaceBinary with other bytes than the file there has, or
	// with no plain file there. By itself it restarts the service.
	ReasonBinary = internal.ReasonBinary
	// ReasonUnspawned is a service that launchd holds and has given up starting, on
	// macOS. Install loads it afresh. It is a reason only where nothing stops the
	// service and its unit does not change.
	ReasonUnspawned = internal.ReasonUnspawned

	// ServiceUp is a service that runs, or is on its way to it: between two starts, or
	// held by launchd.
	ServiceUp = internal.ServiceUp
	// ServiceDown is a service that does not run, or is not installed. systemd says so
	// too for a moment while the service is restarted.
	ServiceDown = internal.ServiceDown
	// ServiceUnknown is a service that systemd or launchd did not answer for.
	ServiceUnknown = internal.ServiceUnknown
)

// Install installs and activates the connector's system service unit.
//
// A state directory that is itself a symbolic link is refused before anything
// is written or stopped, as the daemon refuses one. The directory is looked at
// again once it is locked, and before the service is started.
//
// An install that stages an enrollment, that changes the account the daemon runs
// as (ErrUntrustedDirectory), or that gives that account something in the
// directory that the daemon opens (Starting.Stopped), stops the service and has
// it to start again.
// The session the program runs in may arrive by way of that service, and end with
// it, so a program that calls this from a terminal ignores a hangup and a closed
// pipe first (SIGHUP and SIGPIPE), as `6net install` does.
//
// Any other install stops nothing, and starts the service if it is not running.
// It restarts one that is running where the text of its unit changed or
// Options.PlaceBinary put in other bytes, and leaves it alone otherwise. On Linux it
// restarts one as well whose unit or drop-ins have changed since systemd loaded
// them, and one whose daemon was started with another command than the unit's, or as a
// third account: what an install that did not come to its end leaves, and a drop-in that
// was edited and not loaded. A daemon that runs as the other account of the two is
// stopped first. An install straight after has nothing to do. The command is compared with
// the unit's file, and not where a drop-in sets ExecStart, nor where the process runs
// another file than the one at the unit's path, which its program may have started in its
// place. An account is counted only where systemd started the daemon as it. A systemd may
// have every unit as changed once another one was enabled and not loaded: the service is
// then restarted once, for nothing of its own.
//
// A binary that was replaced at the same path in another way is not noticed, and restarts
// nothing. Nor is one that Options.PlaceBinary put there by an install that ended before
// the restart: the daemon runs the one from before until the service is restarted.
//
// On Linux it looks for a short while after that who has the lock on the state
// directory, and is done as soon as the daemon has it (KeptOutError). It waits the
// whole of that while for a daemon that takes no lock, or that does not come up.
//
// On Linux a service's file that is itself a mount point is refused, and the error matches
// EBUSY. Do not take EBUSY for an install that changed nothing. The refusal made before
// anything is written or stopped says "is itself a mount point" and that nothing was
// stopped. Where /proc cannot be read, or the mount was made on the file by another path to
// its directory, it is not found then, and the file fails to be replaced later, when the
// service may be stopped: that matches EBUSY as well, and says neither.
func Install(ctx context.Context, opts Options, runner Runner) error {
	return internal.Install(ctx, opts, runner)
}

// PlanInstall says what Install would do to the service, called now by the same program
// with the same options and environment, and does none of it. It is for a program that
// is to say, or to ask, before a service is interrupted (InstallPlan.Interrupts).
//
// It writes, makes, gives, stops and starts nothing, takes no lock, does not call
// Options.BeforeStart, and says nothing on Options.Out. It may be asked beside a daemon
// that runs. One thing it may do for a moment: where an interface daemon has no identity
// yet, or Options.ReplaceIdentity is set, on a Linux system that has no rule for IPv6, it
// adds one and takes it out again, as Install does, to find whether the system's IPv6 can
// be used. Options.CheckIPv6 is asked in its place where it is set.
//
// On Linux a service's file that is itself a mount point is refused with an error that
// matches EBUSY. Where the mount is not found (Install) there is a plan, and EBUSY from
// the Install that follows may then come after the service was stopped.
//
// Only root is answered (ErrPlanNeedsRoot).
//
// A plan speaks of the service of the label and the product in opts, and of no other. A
// service under another label that runs the same state directory is another program to
// it, as it is to Install: a plan that leaves or restarts the service, or finds it down,
// says nothing of that one, and a plan that would stop the service is refused as busy
// where that one is known to have the directory.
//
// What Install refuses before it has decided what to do, PlanInstall refuses with the
// same error and an empty plan. Where the install would stop the service, and on Linux
// the system's lock table shows that another program than the service has the state
// directory, or that another waits for its lock, that is state.ErrBusy. A file that cannot
// be read is an error too, and no file that another program has a lease on is waited for.
// With an error the plan is the empty one, which says nothing of the service and must not
// be read as InstallLeaves. Ask again before the install.
//
// A plan is as of the moment it is made, and Install decides again. Install may still
// refuse after one, for what it finds only by doing it: whether a first install can link
// a file in the directory the service's file goes in, whether the kernel takes the overlay
// ingress filter, whether the state directory can be locked and is free, whether the
// service's daemon has another one (ErrDaemonElsewhere), and whether the copy of the
// binary is the program that runs.
//
// On macOS the plan, like Install, goes by the service's file alone, and not by what the
// daemon that runs was started with: after an install that ended between writing the file
// and loading it, the next one finds nothing changed.
func PlanInstall(ctx context.Context, opts Options, runner Runner) (InstallPlan, error) {
	return internal.PlanInstall(ctx, opts, runner)
}

// CheckTakeable says whether another program than the installed service is known to have
// the state directory, Options.StateDir or the product's. It is for a program that is
// about to stop the service and then needs the directory for itself, as one that
// withdraws the device does, or one that installs for another account. Options are those
// the service is installed with, of which it reads the product, Label, StateDir and GOOS,
// and Held.
//
// It reads the system's lock table, asks systemd for the service's process, and reads
// /proc. It takes no lock, and writes, starts and stops nothing. A daemon of the service
// that runs is not taken as the one that has the directory: what counts is whom the table
// names.
//
//   - nil: the table names nobody for the directory or for its lock file, or only
//     processes of the service that end with it.
//   - state.ErrBusy, with the exit code exitcodes.Temporary: it names a process that is
//     none of the service's, which the error names too. A shared lock counts, and so does
//     one that the calling process has itself, which is state.ErrHeldHere as well. Where
//     the service has no process, or there is no service, every process is another. One
//     that only waits for a lock there counts too: it has the directory as soon as the
//     service lets go.
//   - ErrTakeableUnknown: a lock whose process the table does not name, a process that
//     may be the service's, one that the service's daemon started and that has left the
//     service's control group, which stopping the service need not end, a table that
//     cannot be read, or a systemd that does not answer while the table names somebody.
//     macOS has no such table, so there this is the answer for every directory, and
//     errors.ErrUnsupported as well: only taking the lock tells.
//   - fs.ErrNotExist: there is no such directory. state.ErrLinkedDir: it is named by a
//     symbolic link. Any other error is the system's, about the directory: an account that
//     may not read it is told so (fs.ErrPermission). Root is answered whoever's it is.
//
// The answer is a reading, as of that moment, and nil is no promise. A program may come
// for the directory right after, and one may have it that the table does not show: one in
// another process namespace, one on another machine that shares the file system, any at
// all on a file system that reports another device for a file than the one it is locked
// by, such as btrfs, and, asked inside a container, a lock whose taker has ended and
// handed on what it opened. A program that must be sure still has to take the directory.
func CheckTakeable(ctx context.Context, opts Options) error {
	return internal.CheckTakeable(ctx, opts)
}

// Uninstall stops supervision and removes the unit without removing identity state.
//
// On Linux systemd is asked first what unit it has by the service's name. Where that is
// another unit, or the answer does not tell this service from another, nothing is stopped
// or disabled by the name: what is at the unit's path is removed, systemd reads its units
// again, and the error is an *OtherUnitError. A daemon of this service may then be left
// running, and the error names the process that holds the state directory where the
// system's lock table does.
//
// Where the name is this service's, or systemd does not say, it goes by what is at the
// unit's path:
//
//   - A regular file, a link to a file kept outside the directories systemd loads units
//     from, or a link that leads nowhere: the service is stopped, then disabled, the path
//     is removed, and systemd reads its units again. A stop that is refused is a
//     *StopError. A disable that fails after it is a line in Options.Out.
//     Where that file has the name of an installed unit, no disable is run, which would
//     be one of that unit too: the link that enabled the service is removed from
//     multi-user.target.wants, and one a person made for another target is not.
//   - A directory: the same. One that is not empty cannot be removed, which is the error
//     once the service is stopped and disabled.
//   - A link to another unit, also one that is itself a link: the link is removed and
//     systemd reads its units again. The other unit is neither stopped nor disabled, and
//     the error is an *OtherUnitError. Where systemd still has this service under its own
//     name, it is stopped first, and that is no error.
//   - Nothing: nothing is stopped.
//
// What a link leads to is never removed or changed. A link that cannot be followed ends
// it with nothing stopped and nothing removed, and so does a unit file that is itself a
// mount point, which cannot be removed: that error matches EBUSY, and says "is itself a
// mount point" and that nothing was stopped. Do not take EBUSY for an uninstall that
// changed nothing. Where /proc cannot be read, or the mount was made on the file by another
// path to its directory, it is not found then, and the removal fails after the service is
// stopped and disabled: that matches EBUSY as well, and says neither.
//
// A removal that fails is the error. Where the stop was refused before it, that error
// matches *StopError too.
//
// Uninstall does not restore the system's resolver configuration. The unit does, in its
// ExecStopPost, when systemd stops an interface service it has the unit of, and so does
// sixnet.Service.Uninstall, after the service. A program that calls this one for an
// interface service runs its own `cleanup --interface`, or sixnet.Service.Cleanup, when
// the daemon is gone.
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

// CheckDirectories says whether Install, run by root with these options, would
// take the state and log directories they name. It is the check Install makes
// itself, so a program may ask it before it fetches an enrollment that would
// run out, and need not ask it at all. It reads what is there and changes
// nothing, and anybody may ask. Options.StateDir, LogDir, Label, Product and
// GOOS are what it goes by, and on Linux Interface and Account, with the
// defaults Install has for them.
//
// ErrUntrustedDirectory is a directory Install would refuse, and says why.
// ErrDirectoryUnread is no answer: something could not be looked at, and
// nothing that could be was wrong. Install asks again, as root. Nil is an
// answer about the directories as they are now.
func CheckDirectories(opts Options) error { return internal.CheckDirectories(opts) }

// CheckStart says whether the daemon would refuse its state directory at its
// start: what sixnet.Client.Run answers of the directory, with nothing started.
// It answers for a daemon with an interface (Options.Interface), for root, on
// Linux. Anywhere else, and for a directory that is not there, it is nil.
//
// A program that updates its own binary asks it with the new one, before it
// restarts the daemon, and runs Install only where it refuses: Install gives
// root the directory. Nil means that the start will not refuse the directory.
// The look is the daemon's own. It takes no lock and makes and writes nothing,
// and may be asked while a daemon runs on the directory.
//
// The directory is Options.StateDir, or the product's, made plain as Install
// makes it. An error is the start's own, with the same exit code: the first three
// have exitcodes.Usage, which says not to start the daemon again before somebody
// has mended the directory. It is one of:
//
//   - sixnet.ErrStateNotRoots: the directory is not root's, or something the
//     client keeps in it is not, or may be written by more than root, or is not
//     the plain file or the directory the client makes by that name. It is a
//     state.NotRootsError (errors.As), which says which. Where it is the
//     directory itself, the error is a state.OtherOwnerError too;
//   - state.ErrOpenDir: its group, or everybody, may write in the directory;
//   - state.ErrLinkedDir: the directory is named by a symbolic link;
//   - an error with no name of its own, for a path that is not absolute or is
//     the root;
//   - the system's own error, for a directory that could not be looked at.
//
// It asks nothing else that a start can end on: whether another program holds
// the directory (state.ErrBusy), whether its file system takes locks
// (state.ErrNoLocks), whether its lock file is one the client made
// (state.LockFileError), whether another daemon has the interface, or what the
// engine's state holds (sixnet.ErrEngineState).
func CheckStart(opts Options) error { return internal.CheckStart(opts) }

// PrepareDirectories makes the daemon's state and log directories and gives
// them to the account the daemon runs as, as Install does and by the same code,
// for a program that has to write in them before it can call Install. It is run
// by root. It needs no enrollment, writes no unit, and neither reads nor
// touches a service.
//
// On Linux without Options.Interface the daemon runs as the service user, and
// where there is no such account PrepareDirectories makes it, as Install does:
// it runs getent and then useradd with runner. A failure of that wraps the
// runner's error, and is neither of the two errors below. Nothing else is run.
//
// The options are those of CheckDirectories, and Out. The directories are
// looked at first, and one that CheckDirectories would refuse is refused with
// the same error, with no account and no directory made and nothing given. Then:
//
//   - the state directory is made where there is none, with mode 0711
//     whatever the umask, and on Linux is given to the daemon's account with the
//     client's own files in it, as ErrUntrustedDirectory says. One of those that
//     the caller wrote there as root, an enrollment for one, is the daemon's
//     from then on. A file by another name is left as it is. The mode of one
//     that is there is not changed;
//   - but a directory that a daemon of the other account has run on, or runs on,
//     is left as it is: Install gives it, with the daemon stopped, and a line on
//     Options.Out says so. For a daemon that is to run as root that is one that
//     is the service user's, or has something the daemon opens in it that is.
//     For the service user's daemon it is one with something of root's in it
//     that a daemon leaves there, which an enrollment alone is not, and one of
//     root's that a program holds the lock of;
//   - and nothing is removed. What Install removes of the service user's in a
//     directory of root's, a login or a file that was not written to its end, is
//     left to it, and a line on Options.Out says so;
//   - the log directory is made where there is none (mode 0755). On Linux one
//     it made is given to the service user where the daemon runs as that
//     account, with that mode whatever the umask, and one that was there is
//     left as it is.
//
// What was left as it was of the client's own, and is not the daemon's account's
// already, is said on Options.Out, a line each: what is a third account's (a
// directory once, and not what is in it), a symbolic link, a device and a file
// with another name as well. So is a log directory that was there. In the state
// directory the first 20 are named, and one line after them says how many more
// there are.
//
// What is right already is not touched, so it can be called again, beside a
// daemon that runs: a file that is open or locked is given like any other, and
// a name that goes meanwhile is skipped. Where it fails part-way, other than by
// refusing a path, the error says so, and it is to be called again. On macOS
// the daemon is root, and nothing is given.
func PrepareDirectories(ctx context.Context, opts Options, runner Runner) error {
	return internal.PrepareDirectories(ctx, opts, runner)
}
