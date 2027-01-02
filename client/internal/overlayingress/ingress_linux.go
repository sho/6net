//go:build linux

package overlayingress

import (
	"errors"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/nftables"
	"github.com/google/nftables/binaryutil"
	"github.com/google/nftables/expr"
	"github.com/google/nftables/userdata"
	"github.com/mdlayher/netlink"
	"golang.org/x/sys/unix"
)

// Supported says whether this system has the filter at all.
const Supported = true

const (
	tablePrefix = "overlay_ingress_"
	chainName   = "prerouting"
	// outChain is where what this machine sends or forwards is judged.
	outChain = "postrouting"

	// ownerChain holds the mark that makes a table ours: one rule that
	// matches nothing and carries ownerTag as its comment. No hook reaches
	// the chain. A table of our name without it is somebody else's, and is
	// never changed or deleted. It is a chain because the netlink library
	// can write and read back a rule's comment, and not a table's.
	ownerChain = "owner"
	ownerTag   = "written and removed by the overlay client that owns this interface; what is added here is lost"

	// probePrefix begins the name of the table Check writes and removes for an
	// interface. No interface's own table has such a name.
	probePrefix = "overlay_probe_"

	// ownedPrefix begins the name of an interface's second table: the same
	// rules again, in a table that belongs to this process's socket. See
	// writeOwned. No interface's first table has such a name.
	ownedPrefix = "overlay_owned_"

	// ownedLine parts, in a filter as the kernel gave it back, the first
	// table from the second.
	ownedLine = "and in the table this process owns:"

	// resubscribeAfter is how long watch waits before asking the kernel for
	// its changes again, after the kernel stopped saying them.
	resubscribeAfter = time.Second

	// drainAtMost is how many waiting events one check answers for.
	drainAtMost = 256

	// settle is the least time between two checks that the kernel's word
	// brought on. The first change is checked at once; what follows it
	// within settle is checked once, when settle is over. So a stream of
	// changes to the table costs a bounded number of checks a second, and
	// the rules are still back within settle of being removed.
	settle = 20 * time.Millisecond

	// loopbackIndex is the loopback interface's index, in every network
	// namespace (the kernel's LOOPBACK_IFINDEX).
	loopbackIndex = 1

	// tableOwned is the kernel's NFT_TABLE_F_OWNER: the table belongs to the
	// socket that made it.
	tableOwned = 0x2
)

// kernelTimeout is how long one exchange with the kernel may take. See
// exchange.
var kernelTimeout = 5 * time.Second

// pollEvery is how often the rules are checked whatever the kernel has said.
// See watch.
var pollEvery = 30 * time.Second

// retryEvery is how often a filter that could not be installed is tried
// again. See Retry.
var retryEvery = time.Second

// startPatience is how long Install waits out a refusal that may pass, and
// startRetry how long it leaves between two attempts. See Install.
var (
	startPatience = 10 * time.Second
	startRetry    = 100 * time.Millisecond
)

// tableOwners says whether the second table, the one with an owner, is
// written where the kernel has table owners. A test turns it off to run what
// a kernel without them runs.
var tableOwners = true

// probeRange stands in for the overlay's range in the table Check writes. It
// is the range set aside for discarding (RFC 6666): the probe's rules are in
// the kernel for a moment, hooked as the filter's are, and drop nothing a
// machine wants.
var probeRange = netip.MustParsePrefix("100::/64")

// lockDirs are where the lock is kept: the first that takes it.
var lockDirs = []string{"/run", "/var/run"}

// Each rule carries its purpose as its comment, which is how `nft list
// ruleset` shows it and how inspect knows the rules are still ours.
const (
	tagLoopback = "this machine to itself"
	tagTun      = "the overlay interface"
	tagTo       = "to the overlay, from another interface"
	tagFrom     = "from the overlay, on another interface"
	tagLater    = "a fragment that is not the first, in which no more can be read"
	tagAboutTo  = "an ICMPv6 error about a packet to the overlay, from another interface"
	tagAboutBy  = "an ICMPv6 error about a packet from the overlay, from another interface"
	tagWhole    = "not in fragments, and so judged by the rules above"
	tagOther    = "a first fragment of something that is not ICMPv6"
	tagAsks     = "a first fragment of ICMPv6 that is not an error"
	tagAboutCut = "a first fragment that is an ICMPv6 error, or that ends before it can be told"

	tagOutLoopback = "to this machine itself"
	tagOutTun      = "leaving by the overlay interface"
	tagLeaving     = "for the overlay, leaving by another interface"
)

// counts are what the rules that drop have counted: packets to the overlay,
// packets from it and ICMPv6 errors about either, that arrived on another
// interface; and packets for the overlay that were leaving by another.
type counts [4]uint64

// What a table of our name is found to be.
type found int

const (
	// asInstalled is our table with the rules as they were written.
	asInstalled found = iota
	// gone is no table of that name.
	gone
	// changed is our table, by its mark, with other rules than ours.
	changed
	// foreign is a table of that name without our mark. It is somebody
	// else's unless this program is known to have written a table of that
	// name: see kept.
	foreign
	// ownedLost is the first table as installed, and the second gone or not
	// as it was written.
	ownedLost
)

func (f found) String() string {
	switch f {
	case asInstalled:
		return "its rules are in place"
	case gone:
		return "its table is gone"
	case changed:
		return "its rules are not the ones installed"
	case ownedLost:
		return "the table this process owns is not as it was written"
	default:
		return "the table of its name has lost its mark"
	}
}

// errNoAnswer is an exchange with the kernel that was given up on.
var errNoAnswer = errors.New("the kernel did not answer in time")

// errNoTables is a kernel that has no nf_tables: it said so when asked for
// its tables. There is then no table here at all. A kernel that would not
// say, or did not answer, is not this.
var errNoTables = errors.New("this kernel has no nf_tables")

// Filter is the rules for one overlay interface, kept in place until Close.
type Filter struct {
	tun     string
	overlay netip.Prefix
	logf    func(string, ...any)

	done     chan struct{}
	stopped  chan struct{}
	closing  sync.Once
	closeErr error

	mu       sync.Mutex
	base     counts // drops counted by rules that have since been replaced
	last     counts // drops the current rules had counted when last read
	restored uint64
	health   string // empty while the rules are in place; why not, when not
	watcher  func(State)
	// held is what the filter holds from its first installation on, and nil
	// until then: see Retry. canon is the table as the kernel gave it back
	// when it was last written, which is what it is compared with afterwards.
	held  *kept
	canon []string
	// lacking is why the filter is in place with one of its two tables, where
	// it is and the kernel has both to give: the first refused, for a lock
	// another process holds or a table of its name that is somebody else's,
	// or the second. Nil where the filter is whole.
	lacking error
	// wasIn says the rules have been in place at some time.
	wasIn bool
	// unread counts the checks in a row in which the kernel would not say
	// what it holds. lost says the filter is known to be out and not coming
	// back by itself: no table of it is in force and it could not be put
	// back, or unread has reached unreadLimit.
	unread int
	lost   bool
	// above is a descriptor of the overlay interface's own file, numbered
	// above the socket that owns the second table, and tunFD the descriptor
	// it was copied from, once holding says Hold has been given one.
	holding      bool
	above, tunFD int
}

// unreadLimit is how many checks in a row may go unanswered before a filter
// that cannot be read counts as lost.
const unreadLimit = 3

// Install puts the rules in place for the interface named tun and the
// overlay's range, replacing any a previous process of ours left, and keeps
// them there until Close. The interface need not exist yet: the rules name
// it, so they can be in place before it holds an address.
//
// logf is where the filter says what an operator has to read: each time the
// rules are found missing or changed, whether they could be put back, and
// when they are in place again.
//
// An error wraps ErrUnavailable, and nothing is installed or changed. A table
// of the same name that does not carry this package's mark, where this
// program has written none of that name, is such an error: it is somebody
// else's, and is left as it is. So is another process already keeping the
// filter for tun (ErrBusy).
//
// A refusal that may pass is waited out before Install returns it, for as
// long as startPatience: the lock held by another process, which is a
// preflight for the moment it takes, and a request the kernel did not answer.
// Install is called before the overlay interface is made, so that interface
// is not there while it waits; logf is told that it is waiting.
func Install(tun string, overlay netip.Prefix, logf func(string, ...any)) (*Filter, error) {
	if tun == "" || len(tun) >= unix.IFNAMSIZ {
		return nil, fmt.Errorf("overlayingress: %q is not an interface name", tun)
	}
	if !overlay.IsValid() || !overlay.Addr().Is6() || overlay.Addr().Is4In6() {
		return nil, fmt.Errorf("overlayingress: %s is not an IPv6 range", overlay)
	}
	if logf == nil {
		logf = func(string, ...any) {}
	}
	overlay = overlay.Masked()

	f := &Filter{
		tun: tun, overlay: overlay, logf: logf,
		done: make(chan struct{}), stopped: make(chan struct{}),
	}
	if err := f.takeInTime(); err != nil {
		return nil, fmt.Errorf("%w: %w", ErrUnavailable, err)
	}
	f.wasIn = true
	f.sayLacking("")
	go f.watch()
	return f, nil
}

// takeInTime is take, tried again while what refuses it may pass and
// startPatience has not run out.
func (f *Filter) takeInTime() error {
	until, said := time.Now().Add(startPatience), false
	for {
		err := f.take()
		if err == nil || !mayPass(err) || !time.Now().Before(until) {
			return err
		}
		if !said {
			said = true
			f.logf("the overlay ingress filter is not in place yet (%v); waiting up to %v for it, with no overlay interface until then", err, startPatience)
		}
		time.Sleep(startRetry)
	}
}

// mayPass says whether err, from installing the filter, is one that the next
// attempt may not meet: the lock held, or the kernel not answering.
func mayPass(err error) bool {
	return errors.Is(err, ErrBusy) || errors.Is(err, errNoAnswer)
}

// Retry returns a Filter for after Install has refused with why: it is not
// installed, says so with why as its reason, and tries again every retryEvery
// until it is, as Install would. From then on it is as any other. What it
// has to say goes to logf: each new reason it cannot be installed, and that
// it is in place when it is.
//
// It is for a node that starts without the filter because it must start: a
// refusal that came of one unanswered request, or of the lock being held for
// the moment a Check takes, is not then how the node runs until it is
// restarted.
func Retry(tun string, overlay netip.Prefix, logf func(string, ...any), why error) *Filter {
	if logf == nil {
		logf = func(string, ...any) {}
	}
	f := &Filter{
		tun: tun, overlay: overlay.Masked(), logf: logf, health: reasonOf(why),
		done: make(chan struct{}), stopped: make(chan struct{}),
		lost: true,
	}
	go f.watch()
	return f
}

// Hold keeps the overlay interface there until after the filter's second
// table is gone, in a process that is killed. tun is the interface's own
// file, the one that makes it and whose closing removes it.
//
// The second table goes when the socket that owns it is released, and the
// interface when its file is. A process that ends without closing either
// has its descriptors closed by the kernel, lowest number first, and each
// file's release is queued on the ending task (fput, as task work) and run
// newest first (task_work_run). So the file whose last descriptor has the
// highest number is released first. Hold makes that the
// interface's. It keeps a descriptor of its own for tun's file, numbered
// above the owning socket's, and moves it above again whenever that socket
// is opened anew, before a table is written from it. So with the second table
// alone, too, the filter is there for as long as the interface is.
//
// That order is how the kernel works and nothing it promises: a root test
// checks it on the kernel it is run on.
//
// The interface is there for as long as that descriptor is open, whoever
// else has closed tun: Close closes it, before it removes anything. An error
// is a descriptor that could not be had, and nothing is then held.
func (f *Filter) Hold(tun *os.File) error {
	if f == nil || tun == nil {
		return nil
	}
	conn, err := tun.SyscallConn()
	if err != nil {
		return fmt.Errorf("overlayingress: the overlay interface's file: %w", err)
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	select {
	case <-f.done:
		return errors.New("overlayingress: the filter is closed")
	default:
	}
	least := 0
	if f.held != nil && f.held.sock != nil {
		owner, err := f.held.sock.fd()
		if err != nil {
			return fmt.Errorf("overlayingress: the descriptor of the socket that owns the second table: %w", err)
		}
		least = owner + 1
	}
	from, above := -1, -1
	var dupErr error
	if err := conn.Control(func(fd uintptr) {
		from = int(fd)
		above, dupErr = unix.FcntlInt(fd, unix.F_DUPFD_CLOEXEC, least)
	}); err != nil {
		return fmt.Errorf("overlayingress: the overlay interface's file: %w", err)
	}
	if dupErr != nil {
		return fmt.Errorf("overlayingress: a second descriptor for the overlay interface: %w", dupErr)
	}
	if f.holding {
		unix.Close(f.above)
	}
	f.holding, f.above, f.tunFD = true, above, from
	return nil
}

// raise moves the descriptor Hold keeps above owner, the descriptor of a
// socket that is about to own the second table. Called with f.mu held, or
// before f is anybody else's.
func (f *Filter) raise(owner int) error {
	if !f.holding || f.above > owner {
		return nil
	}
	above, err := unix.FcntlInt(uintptr(f.above), unix.F_DUPFD_CLOEXEC, owner+1)
	if err != nil {
		return fmt.Errorf("a descriptor for the overlay interface above the owning socket's: %w", err)
	}
	unix.Close(f.above)
	f.above = above
	return nil
}

// Descriptors are the numbers Hold is about, for whoever wants to see them:
// the descriptor tun was given as, the socket that owns the second table,
// and the one kept above it. Each is -1 where there is none.
func (f *Filter) Descriptors() (tun, owner, above int) {
	if f == nil {
		return -1, -1, -1
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	tun, owner, above = -1, -1, -1
	if f.held != nil && f.held.sock != nil {
		if fd, err := f.held.sock.fd(); err == nil {
			owner = fd
		}
	}
	if f.holding {
		tun, above = f.tunFD, f.above
	}
	return tun, owner, above
}

// reasonOf is err without this package's words for a filter that cannot be
// installed, which whoever repeats it has said.
func reasonOf(err error) string {
	if err == nil {
		return "it has not been installed yet"
	}
	return strings.TrimPrefix(err.Error(), ErrUnavailable.Error()+": ")
}

// take takes the lock and, under it, installs the first table; and installs
// the second, which needs neither the lock nor the first table's name, where
// the kernel has table owners. With no table in place the filter holds
// nothing and has changed nothing. With one of the two it is installed, and
// lacking says why the other is not there: see complete.
func (f *Filter) take() error {
	held := &kept{barred: errNotAsked, raise: f.raise}
	if err := held.reach(f.tun); err != nil {
		return err
	}
	canon, lacking, err := installTable(held, f.tun, f.overlay)
	if err != nil {
		held.release()
		return err
	}
	f.held, f.canon, f.lacking = held, canon, lacking
	return nil
}

// errNotAsked is the lock not yet asked for.
var errNotAsked = errors.New("the filter's lock has not been taken")

// reach takes the lock for tun where k is barred for want of it and, having
// taken it, removes what a Check that was interrupted left behind. Without
// the lock k stays barred from the first table, and says why. An error is
// the leftover not removed, and k is then left without the lock.
func (k *kept) reach(tun string) error {
	if k.barred == nil {
		return nil
	}
	lock, err := holdLock(tun)
	if err != nil {
		k.barred = err
		return nil
	}
	k.lock, k.barred = lock, nil
	if err := removeTable(k, probeName(tun)); err != nil {
		letGo(k.lock)
		k.lock, k.barred = nil, err
		return err
	}
	return nil
}

// Watch has fn called with the filter's state after each change in it: the
// rules found missing or changed, put back, or not. One fn at a time; nil
// stops the calls. fn is called from the filter's own goroutine.
func (f *Filter) Watch(fn func(State)) {
	if f == nil {
		return
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.watcher = fn
}

// State reads the rules and their counters from the kernel.
func (f *Filter) State() State {
	if f == nil {
		return State{}
	}
	f.mu.Lock()
	defer f.mu.Unlock()

	if f.held == nil {
		return f.stateLocked(f.health)
	}
	counted, is, err := readTable(f.tun, f.canon)
	switch {
	case err != nil:
		return f.stateLocked("its rules cannot be read: " + err.Error())
	case is != asInstalled:
		// The watcher puts them back; until it has, this is the truth.
		return f.stateLocked(is.String())
	}
	f.last = counted
	return f.stateLocked("")
}

// stateLocked is the State with reason as why the rules are not in place.
func (f *Filter) stateLocked(reason string) State {
	state := State{
		Installed: reason == "", Reason: reason, Lost: reason != "" && f.lost,
		ToOverlay: f.base[0] + f.last[0], FromOverlay: f.base[1] + f.last[1],
		AboutOverlay: f.base[2] + f.last[2], Leaving: f.base[3] + f.last[3],
		Restored: f.restored,
	}
	if state.Installed {
		state.Tables = tablesOf(f.canon)
		if f.lacking != nil {
			state.Lacking = f.lacking.Error()
		}
	}
	return state
}

// tablesOf says which of the filter's two tables canon holds.
func tablesOf(canon []string) string {
	switch first, second := parts(canon); {
	case len(second) == 0:
		return TablesFirst
	case len(first) == 0:
		return TablesOwned
	}
	return TablesBoth
}

// parts is a filter as the kernel gave it back, as its first table and its
// second: either is empty where the filter is without it.
func parts(canon []string) (first, second []string) {
	if i := slices.Index(canon, ownedLine); i >= 0 {
		return canon[:i:i], canon[i+1:]
	}
	return canon, nil
}

// Close stops keeping the rules in place and removes them. It does that once:
// every call, and every caller of several at once, returns when the rules are
// gone, with the same error if they could not be removed.
func (f *Filter) Close() error {
	if f == nil {
		return nil
	}
	f.closing.Do(func() {
		close(f.done)
		<-f.stopped
		f.mu.Lock()
		defer f.mu.Unlock()
		// First: with this closed the interface is gone, where whoever made
		// it has closed it, and only then is anything of the filter removed.
		if f.holding {
			unix.Close(f.above)
			f.holding = false
		}
		if f.held == nil {
			// Never installed: there is nothing of this filter's to remove.
			return
		}
		// Nothing is deleted without the lock: a filter that never had it
		// wrote no first table, and whatever has that name is not its own.
		if f.held.lock != nil {
			if f.closeErr = removeTable(f.held, tableName(f.tun)); errors.Is(f.closeErr, errNoTables) {
				// The kernel's nf_tables went, and the table with it.
				f.closeErr = nil
			}
			if f.closeErr == nil {
				f.held.disown()
			}
		}
		// Last: until here no other process may take the tables for its own.
		// The second table goes with its owner's socket, here.
		f.held.release()
	})
	return f.closeErr
}

// Remove deletes the rules a process of ours left for the interface named
// tun, and the table a Check that was interrupted left. A table that is not
// there is not an error, and neither is one of that name that is somebody
// else's: it is left alone. Nor is a kernel that says it has no nf_tables:
// there is then no table.
//
// Nothing is deleted without the lock. While a process is keeping the filter
// for tun, Remove returns ErrBusy. Where the lock cannot be had for another
// reason, or the kernel does not say what it holds, Remove returns that as an
// error unless it could see that nothing of ours is there.
func Remove(tun string) error {
	lock, err := holdLock(tun)
	if errors.Is(err, ErrBusy) {
		return err
	}
	if err != nil {
		ours, lookErr := leftover(tun)
		if errors.Is(lookErr, errNoTables) || (lookErr == nil && !ours) {
			return nil
		}
		return fmt.Errorf("the overlay ingress filter for %s was not removed: %w", tun, errors.Join(err, lookErr))
	}
	held := &kept{lock: lock}
	defer held.release()
	for _, name := range []string{probeName(tun), tableName(tun), ownedName(tun)} {
		err := remove(held, name)
		if errors.Is(err, errNoTables) {
			return nil
		}
		if name == ownedName(tun) && errors.Is(err, unix.EPERM) {
			// A table with an owner goes with its owner, and the kernel has
			// just said that this one's is alive: a process that could not
			// have the lock, or one that is not ours. It is not a leftover.
			continue
		}
		if err != nil {
			return fmt.Errorf("the overlay ingress filter for %s was not removed: %w", tun, err)
		}
	}
	held.disown()
	return nil
}

// leftover says whether a table of ours for tun is in the kernel, without
// changing anything.
func leftover(tun string) (bool, error) {
	x := begin()
	for _, name := range []string{tableName(tun), probeName(tun), ownedName(tun)} {
		is, _, err := look(x, name)
		if err != nil {
			return false, x.answered(err)
		}
		if is != gone && is != foreign {
			return true, nil
		}
	}
	return false, nil
}

// Check says whether a filter for the interface named tun could be installed
// here, without installing it. It needs what Install needs and finds out the
// same way: it takes the filter's lock, and under it writes a table with this
// package's mark, the filter's own chains on the filter's own hooks and the
// filter's own rules, reads it back and removes it. That table has a name of
// its own and probeRange in place of the overlay's, so it is never the
// filter, and while it is there it drops only what the filter drops whatever
// the range is: an ICMPv6 error in fragments. An error wraps ErrUnavailable.
//
// A filter that a running process is keeping is not an error: it is
// installed. A table a Check was interrupted in the middle of is replaced by
// the next Check, and removed by the next Install or Remove.
//
// The probe is the filter's first table, which is the whole filter on every
// kernel that has nf_tables. The second, which has an owner where the kernel
// has table owners, is the same rules and is not probed.
func Check(tun string) error {
	if tun == "" || len(tun) >= unix.IFNAMSIZ {
		return fmt.Errorf("overlayingress: %q is not an interface name", tun)
	}
	lock, err := holdLock(tun)
	if errors.Is(err, ErrBusy) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("%w: %w", ErrUnavailable, err)
	}
	held := &kept{lock: lock}
	defer held.release()

	x := begin()
	filter, _, err := look(x, tableName(tun))
	wasOurs := held.ours()
	if err == nil && filter == foreign && !wasOurs {
		err = errForeign(tableName(tun))
	}
	if err != nil {
		return fmt.Errorf("%w: %w", ErrUnavailable, x.answered(err))
	}
	probe := probeName(tun)
	if err = write(x, held, probe, tun, probeRange); err == nil {
		var is found
		_, _, is, err = inspectTable(x, probe, nil)
		if err == nil && is != asInstalled {
			err = fmt.Errorf("the kernel took the rules and does not hold them as written: %v", is)
		}
	}
	if err = errors.Join(x.answered(err), remove(held, probe)); err != nil {
		return fmt.Errorf("%w: %w", ErrUnavailable, err)
	}
	if !wasOurs && filter == gone {
		// Nothing of ours is left: the names are nobody's again.
		held.disown()
	}
	return nil
}

// hold takes the lock that says this process is keeping the filter for tun,
// until it is let go (letGo) or the process ends. It is a file only root can
// open, so nobody else can hold it against us.
func hold(tun string) (*os.File, error) {
	var first error
	for _, dir := range lockDirs {
		path := filepath.Join(dir, tableName(tun)+".lock")
		file, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
		if err != nil {
			if first == nil {
				first = err
			}
			continue
		}
		if err := unix.Flock(int(file.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
			file.Close()
			if errors.Is(err, unix.EWOULDBLOCK) {
				return nil, ErrBusy
			}
			return nil, fmt.Errorf("locking %s: %w", path, err)
		}
		return file, nil
	}
	return nil, fmt.Errorf("no lock for the filter: %w", first)
}

// letGo lets go of the lock on the open file lock, and closes it. Closing it alone is not
// enough: a command that is being started has it open until it runs, and the lock with it.
func letGo(lock *os.File) {
	unix.Flock(int(lock.Fd()), unix.LOCK_UN)
	lock.Close()
}

// kept is what a process holds while the tables of one interface's name are
// its to write: the lock and, where the kernel has table owners, the socket
// the filter's second table belongs to.
//
// The lock's file also says whether this program has written a table of that
// name, in this network namespace and since the machine started, which is
// for as long as the kernel can still hold one. Where the file says so, a
// table of that name is this program's whatever it holds. Without that, a
// table without a mark is somebody else's.
type kept struct {
	lock *os.File
	// barred is why this process does not have the lock, where it does not.
	// The first table is then not its to write, and nothing is its to delete.
	barred error
	// sock owns the filter's second table, and owning names that table once
	// it does. Both are zero where the kernel has no table owners, which
	// plain records, and in a process that only checks or removes.
	sock   *socket
	owning string
	plain  bool
	// raise is told the descriptor of a socket that is about to own the
	// second table, before anything is written from it: Filter.Hold. Nil in
	// a process that holds no interface.
	raise func(owner int) error
}

// mine says whether a table named name, found to be is, is this program's to
// replace or to delete. One with the mark is. So is one this process's socket
// owns, whatever it holds. One of the first table's name or the probe's that
// has no mark is where the lock's file says this program wrote it. One of the
// second table's name that has no mark never is: the kernel removed ours when
// the process that owned it ended, so what is there is somebody else's
// whatever the file says.
func (k *kept) mine(name string, is found) bool {
	switch {
	case is != foreign:
		return true
	case k != nil && k.owning != "" && k.owning == name:
		return true
	case strings.HasPrefix(name, ownedPrefix):
		return false
	}
	return k.ours()
}

// drop closes the socket, and with it removes whatever table that socket
// owns: after a request on it that was refused or not answered, nothing of
// this process's is then left under the second table's name half made.
func (k *kept) drop() {
	k.sock.close()
	k.sock, k.owning = nil, ""
}

// ownedNote is what the lock's file holds once a table has been written:
// that, the network namespace it was written in, since the lock is a file and
// a table is a namespace's, and the boot it was written in, since a table
// does not outlive one and a file may where /run is not kept in memory. It is
// empty where either cannot be told, and nothing is then recorded or taken as
// recorded.
//
// The namespace is named by the kernel's link for it and by its cookie, a
// number no other namespace has had since the machine started: a record is
// believed only for the namespace that wrote it. A kernel before Linux 5.14
// has no cookie, and there the link alone names the namespace.
func ownedNote() string {
	namespace, err := os.Readlink("/proc/self/ns/net")
	if err != nil {
		return ""
	}
	if cookie, ok := netnsCookie(); ok {
		namespace += fmt.Sprintf(" cookie %d", cookie)
	}
	boot, err := os.ReadFile("/proc/sys/kernel/random/boot_id")
	if err != nil || len(strings.TrimSpace(string(boot))) == 0 {
		return ""
	}
	return "written by this program in " + namespace + " since boot " + strings.TrimSpace(string(boot)) + "\n"
}

// netnsCookie is the kernel's cookie for the network namespace this process
// is in, and whether the kernel has one to give (SO_NETNS_COOKIE, Linux
// 5.14). It is read from a socket, which is of the namespace it was made in.
// Held in a variable so a test can say what the kernel answered.
var netnsCookie = func() (uint64, bool) {
	fd, err := unix.Socket(unix.AF_UNIX, unix.SOCK_DGRAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return 0, false
	}
	defer unix.Close(fd)
	cookie, err := unix.GetsockoptUint64(fd, unix.SOL_SOCKET, unix.SO_NETNS_COOKIE)
	return cookie, err == nil
}

// ours says whether this program is known to have written a table of the
// lock's name in this network namespace.
func (k *kept) ours() bool {
	if k == nil || k.lock == nil {
		return false
	}
	note := ownedNote()
	said := make([]byte, len(note)+1)
	n, _ := k.lock.ReadAt(said, 0)
	return note != "" && string(said[:n]) == note
}

// own records that a table is about to be written.
func (k *kept) own() error {
	if k == nil || k.lock == nil {
		return nil
	}
	note := ownedNote()
	if note == "" {
		return nil
	}
	if err := k.lock.Truncate(0); err != nil {
		return fmt.Errorf("recording that the table is this program's: %w", err)
	}
	if _, err := k.lock.WriteAt([]byte(note), 0); err != nil {
		return fmt.Errorf("recording that the table is this program's: %w", err)
	}
	return nil
}

// disown records that no table of ours is left.
func (k *kept) disown() {
	if k != nil && k.lock != nil {
		k.lock.Truncate(0)
	}
}

// release closes the socket, and with it removes a table that socket owns,
// and gives up the lock.
func (k *kept) release() {
	if k == nil {
		return
	}
	k.drop()
	if k.lock != nil {
		letGo(k.lock)
		k.lock = nil
	}
}

// socket is one netlink socket kept open: the one a table is written from
// and so, where the kernel has table owners, the only one it can be changed
// or removed from, until it is closed and the table goes with it.
type socket struct {
	c  *nftables.Conn
	nl *netlink.Conn
}

func openSocket() (*socket, error) {
	s := &socket{}
	c, err := nftables.New(nftables.AsLasting(), nftables.WithSockOptions(func(nl *netlink.Conn) error {
		s.nl = nl
		return nil
	}))
	if err != nil {
		return nil, err
	}
	s.c = c
	return s, nil
}

func (s *socket) close() {
	if s != nil {
		s.c.CloseLasting()
	}
}

// fd is the socket's descriptor.
func (s *socket) fd() (int, error) {
	conn, err := s.nl.SyscallConn()
	if err != nil {
		return -1, err
	}
	fd := -1
	if err := conn.Control(func(n uintptr) { fd = int(n) }); err != nil {
		return -1, err
	}
	return fd, nil
}

// within gives the socket x's deadline, after discarding whatever an
// exchange that was given up on left unread in it.
func (s *socket) within(x exchange) error {
	if err := s.nl.SetDeadline(time.Now().Add(2 * time.Millisecond)); err != nil {
		return err
	}
	for range 64 {
		if _, err := s.nl.Receive(); errors.Is(err, os.ErrDeadlineExceeded) {
			break
		}
	}
	return s.nl.SetDeadline(x.until)
}

// send sends a batch and waits for the kernel to acknowledge each request in
// it, or to refuse one, which refuses them all.
func (s *socket) send(batch []netlink.Message) error {
	sent, err := s.nl.SendMessages(batch)
	if err != nil {
		return err
	}
	awaited := 0
	for _, m := range sent {
		if m.Header.Flags&netlink.Acknowledge != 0 {
			awaited++
		}
	}
	for awaited > 0 {
		replies, err := s.nl.Receive()
		if err != nil {
			return err
		}
		awaited -= max(len(replies), 1)
	}
	return nil
}

// watch puts the rules back when something removes or changes them: `nft
// flush ruleset`, a firewall manager reloading a file that begins with one, a
// person.
//
// The kernel is asked to say when any nftables object changes, and the filter
// is checked when a change names its first table: at once for the first, and
// once more when settle is over for whatever followed, so the rules are back
// soon after being removed, and a stream of changes costs a bounded number of
// checks. Changes to other tables are heard and cost no check. The filter is
// also checked every pollEvery whatever the kernel has said, which is the
// longest the first table's rules can be missing where the kernel cannot be
// asked. When the kernel stops saying, it is asked again after
// resubscribeAfter, and at every check after that until it answers.
//
// The second table, where there is one, cannot be changed by another
// process, and is in force for as long as the first is being put back.
func (f *Filter) watch() {
	defer close(f.stopped)

	// A filter that has yet to be installed is tried again every retryEvery,
	// and has nothing to listen for until then. So is the table a filter is
	// in place without, for as long as it is.
	retry := time.NewTicker(retryEvery)
	defer retry.Stop()
	for !f.isHeld() {
		select {
		case <-f.done:
			return
		case <-retry.C:
			f.reconcile()
		}
	}

	tick := time.NewTicker(pollEvery)
	defer tick.Stop()

	name := tableName(f.tun)
	var sub *subscription
	defer func() { sub.close() }()
	listen := func() { sub = subscribe() }
	listen()
	// Whatever happened between Install and the subscription is seen here.
	f.reconcile()

	var again, settled <-chan time.Time
	pending := false
	for {
		var events <-chan *nftables.MonitorEvent
		if sub != nil {
			events = sub.events
		}
		select {
		case <-f.done:
			return

		case event, ok := <-events:
			if !ok || event.Type == nftables.MonitorEventTypeOOB {
				// The kernel stopped saying, perhaps having said less than
				// happened. Check now, and ask again shortly.
				sub.close()
				sub = nil
				again = time.After(resubscribeAfter)
			} else if !sub.drain(name, about(event, name)) {
				// One change is many events, and they are all in the kernel
				// before the first is heard: one check answers for the lot,
				// and none is needed where none of them names the table.
				continue
			}
			if settled != nil {
				pending = true
				continue
			}
			f.reconcile()
			settled = time.After(settle)

		case <-settled:
			settled = nil
			if pending {
				pending = false
				f.reconcile()
				settled = time.After(settle)
			}

		case <-retry.C:
			if f.isLacking() || f.isOut() {
				f.reconcile()
			}

		case <-again:
			again = nil
			listen()
			f.reconcile()

		case <-tick.C:
			if sub == nil {
				again = nil
				listen()
			}
			f.reconcile()
		}
	}
}

// isHeld says whether the filter has been installed, and so holds its lock.
func (f *Filter) isHeld() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.held != nil
}

// isOut says whether the filter was found out of place and is not yet back:
// it is then looked at again every retryEvery, and not only when the kernel
// says something changed.
func (f *Filter) isOut() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.health != ""
}

// isLacking says whether the filter is in place with one table of its two.
func (f *Filter) isLacking() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.lacking != nil
}

// subscription is the kernel saying what changes in nftables.
type subscription struct {
	conn   *nftables.Conn
	events chan *nftables.MonitorEvent
}

// subscribe returns nil where the kernel cannot be asked.
func subscribe() *subscription {
	// A connection of our own, kept open: see close.
	conn, err := nftables.New(nftables.AsLasting())
	if err != nil {
		return nil
	}
	events, err := conn.AddMonitor(nftables.NewMonitor(nftables.WithMonitorEventBuffer(64)))
	if err != nil {
		conn.CloseLasting()
		return nil
	}
	return &subscription{conn: conn, events: events}
}

// about says whether event may be a change to the table named name: one to
// that table, to a chain or a rule in it, or one that could not be read. A
// set, an element or an object is none: the table has none, and adding one
// changes nothing its rules do.
func about(event *nftables.MonitorEvent, name string) bool {
	if event.Error != nil {
		return true
	}
	switch what := event.Data.(type) {
	case *nftables.Table:
		return what == nil || what.Name == name
	case *nftables.Chain:
		return what == nil || what.Table == nil || what.Table.Name == name
	case *nftables.Rule:
		return what == nil || what.Table == nil || what.Table.Name == name
	}
	return false
}

// drain takes the events already waiting, up to drainAtMost of them: a stream
// of changes that never pauses must not keep the check, or Close, waiting. It
// says whether any of them, or the one before them, was about the table
// named name.
func (s *subscription) drain(name string, already bool) bool {
	for range drainAtMost {
		select {
		case event, ok := <-s.events:
			if !ok {
				return true
			}
			already = already || event.Type == nftables.MonitorEventTypeOOB || about(event, name)
		default:
			return already
		}
	}
	return already
}

// close ends the subscription and closes its socket. The library's monitor
// closes the socket only if it was not the one to see an error on it, so the
// socket is ours, and closing it is what ends the monitor's goroutine.
func (s *subscription) close() {
	if s == nil {
		return
	}
	s.conn.CloseLasting()
	// That goroutine may be waiting to send; let it finish.
	go func() {
		for range s.events {
		}
	}()
}

// reconcile reads the rules and, if they are gone or changed, installs them
// again. It says each change in the filter's state to logf and to the
// watcher.
func (f *Filter) reconcile() {
	state, tell := f.reconcileLocked()
	if tell != nil {
		tell(state)
	}
}

func (f *Filter) reconcileLocked() (State, func(State)) {
	f.mu.Lock()
	defer f.mu.Unlock()

	select {
	case <-f.done:
		return State{}, nil
	default:
	}

	was, wasLacking, wasLost, putBack := f.health, f.lackingLocked(), f.lost, false
	if f.held == nil {
		// Never installed: tried as Install tried it. Until it is, there is
		// no table of it.
		if err := f.take(); err != nil {
			f.health, f.lost = reasonOf(err), true
		} else {
			f.health, f.lost, f.unread = "", false, 0
		}
		return f.saidLocked(was, wasLacking, wasLost, putBack)
	}
	counted, is, err := readTable(f.tun, f.canon)
	switch {
	case err != nil:
		// Not known to be gone: nothing is replaced, and nothing counted is
		// given up. Not lost either, until the kernel has not said for
		// unreadLimit checks running.
		f.health = "its rules cannot be read: " + err.Error()
		f.unreadLocked()
	case is == asInstalled:
		f.last = counted
		f.health, f.lost, f.unread = "", false, 0
		if f.lacking != nil {
			// The table it is without, tried again; the one that is there
			// is not written again for it.
			f.held.reach(f.tun)
			if canon, lacking, err := completeTable(f.held, f.tun, f.overlay, f.canon); err == nil {
				f.canon, f.lacking = canon, lacking
			}
		}
	default:
		// Gone, changed, or without its mark: this process wrote the table
		// and holds the lock, so whatever is there under its name is its
		// own, and is replaced.
		f.held.reach(f.tun)
		canon, lacking, again := installTable(f.held, f.tun, f.overlay)
		if again != nil {
			f.health = fmt.Sprintf("%v, and it could not be put back: %v", is, again)
			// Lost where neither table is in force as it was written. One
			// of the two may be: the first gone and the second, which no
			// other process can touch, where it was.
			switch n, err := tablesInForce(f.tun, f.canon); {
			case err != nil:
				f.unreadLocked()
			case n == 0:
				f.lost, f.unread = true, 0
			default:
				f.lost, f.unread = false, 0
			}
			break
		}
		f.canon, f.lacking = canon, lacking
		f.lost, f.unread = false, 0
		// The counters went with the rules that were replaced; keep what
		// they had reached, now that there are new ones counting from zero.
		for i := range f.base {
			f.base[i] += f.last[i]
		}
		f.last = counts{}
		f.restored++
		f.health = ""
		putBack = true
		f.logf("the overlay ingress filter was put back: %v", is)
	}
	return f.saidLocked(was, wasLacking, wasLost, putBack)
}

// unreadLocked counts a check the kernel did not answer: the filter is lost
// once unreadLimit of them have followed one another.
func (f *Filter) unreadLocked() {
	if f.unread++; f.unread >= unreadLimit {
		f.lost = true
	}
}

// inForce counts the filter's tables that are in force as canon has them:
// each asked for by itself, where read gives up at the first that is not.
func inForce(tun string, canon []string) (int, error) {
	x := begin()
	first, second := parts(canon)
	n := 0
	for name, want := range map[string][]string{tableName(tun): first, ownedName(tun): second} {
		if len(want) == 0 {
			continue
		}
		_, _, is, err := inspectTable(x, name, want)
		if err != nil {
			return 0, x.answered(err)
		}
		if is == asInstalled {
			n++
		}
	}
	return n, nil
}

// lackingLocked is why the filter is in place with one table of its two, and
// empty where it is whole or not in place at all.
func (f *Filter) lackingLocked() string {
	if f.health != "" || f.held == nil || f.lacking == nil {
		return ""
	}
	return f.lacking.Error()
}

// sayLacking says to logf that the filter is in place with one table of its
// two, or that it has both again, where that is not what was: wasLacking.
func (f *Filter) sayLacking(wasLacking string) {
	switch lacking := f.lackingLocked(); {
	case lacking == wasLacking:
	case lacking != "":
		f.logf("WARNING: the overlay ingress filter is in place with %s: %s. The other is tried again every %v", tablesSaid(tablesOf(f.canon)), lacking, retryEvery)
	case f.health == "":
		f.logf("the overlay ingress filter has both its tables")
	}
}

// tablesSaid is which of its tables a filter is in place with, in words.
func tablesSaid(tables string) string {
	switch tables {
	case TablesOwned:
		return "its second table only, the one this process owns"
	case TablesFirst:
		return "its first table only"
	}
	return "both its tables"
}

// saidLocked says a change in the filter's health, from was, and in which of
// its tables it has, from wasLacking, to logf, and returns the state and whom
// to tell of it; nobody, where nothing changed.
func (f *Filter) saidLocked(was, wasLacking string, wasLost, putBack bool) (State, func(State)) {
	defer f.sayLacking(wasLacking)
	switch {
	case f.health == was && f.lackingLocked() == wasLacking && !putBack:
		if f.lost != wasLost {
			// The same words, and now known to be lost, or no longer: the
			// watcher is told, and logf has nothing new to hear.
			return f.stateLocked(f.health), f.watcher
		}
		return State{}, nil
	case f.health != "" && f.health != was:
		f.logf("WARNING: the overlay ingress filter is not in place: %s", f.health)
	case f.health == "" && was != "" && !putBack && f.wasIn:
		f.logf("the overlay ingress filter is in place again")
	case f.health == "" && was != "" && !putBack:
		f.logf("the overlay ingress filter is in place")
	}
	f.wasIn = f.wasIn || f.health == ""
	return f.stateLocked(f.health), f.watcher
}

// What the filter reaches the kernel and its lock with, held in variables so
// a test can say what they answered.
var (
	readTable     = read
	tablesInForce = inForce
	installTable  = install
	completeTable = complete
	removeTable   = remove
	holdLock      = hold
)

func tableName(tun string) string { return tablePrefix + tun }

func ownedName(tun string) string { return ownedPrefix + tun }

func probeName(tun string) string { return probePrefix + tun }

func errForeign(name string) error {
	return fmt.Errorf("a table named %s already exists and is not this program's; it was left alone", name)
}

// exchange is one conversation with the kernel, and the moment it is given up
// on. Every socket opened for it has that moment as its deadline, so a wait
// for the kernel ends there whatever the kernel does, and the socket is closed
// behind it. The next exchange opens sockets of its own: one that was given up
// on leaves nothing that a later one waits for or shares.
//
// It matters because the netlink library waits for one acknowledgement for
// each command in a batch, and a kernel that refuses a batch whole sends one
// for all of it. A kernel without nf_tables does exactly that.
type exchange struct{ until time.Time }

func begin() exchange { return exchange{until: time.Now().Add(kernelTimeout)} }

// conn is a connection whose sockets, one for each request, give up at the
// exchange's deadline.
func (x exchange) conn() (*nftables.Conn, error) {
	return nftables.New(nftables.WithSockOptions(x.deadline))
}

func (x exchange) deadline(socket *netlink.Conn) error { return socket.SetDeadline(x.until) }

// answered is err, named as errNoAnswer when it is the deadline that ended
// the exchange.
func (x exchange) answered(err error) error {
	if err == nil || errors.Is(err, errNoAnswer) {
		return err
	}
	if errors.Is(err, os.ErrDeadlineExceeded) || !time.Now().Before(x.until) {
		return fmt.Errorf("%w: %w", errNoAnswer, err)
	}
	return err
}

// install writes the filter for tun: its first table, in place of the one of
// ours that is there, where held has the lock; and the second, which has an
// owner, where the kernel has table owners. The second needs neither the lock
// nor the first table's name, so it is written whether or not the first was.
// Each is read back. What the kernel then holds decides, and not what it said
// of the writing: an acknowledgement can be lost, and a table that is there
// as written is installed.
//
// It returns the filter as the kernel gave it back, for comparing with later.
// An error is no table in place. With one in place and not the other, on a
// kernel that has both to give, the filter is installed and lacking is why
// the other is not there.
func install(held *kept, tun string, overlay netip.Prefix) (canon []string, lacking, err error) {
	return put(held, tun, overlay, nil)
}

// complete writes the table that have, a filter in place, is without, and
// leaves the one it has as it is. It returns as install does.
func complete(held *kept, tun string, overlay netip.Prefix, have []string) (canon []string, lacking, err error) {
	return put(held, tun, overlay, have)
}

// put writes whichever of the filter's two tables have does not hold.
func put(held *kept, tun string, overlay netip.Prefix, have []string) ([]string, error, error) {
	first, second := parts(have)
	var firstErr, secondErr error
	if len(first) == 0 {
		if first, firstErr = putFirst(held, tun, overlay); errors.Is(firstErr, errNoTables) {
			return nil, nil, firstErr
		}
	}
	if len(second) == 0 {
		if second, secondErr = putSecond(held, tun, overlay); errors.Is(secondErr, errNoTables) {
			return nil, nil, secondErr
		}
	}
	switch {
	case len(first) == 0 && len(second) == 0 && secondErr != nil:
		return nil, nil, fmt.Errorf("%w; and the table this process would own was not made: %w", firstErr, secondErr)
	case len(first) == 0 && len(second) == 0:
		return nil, nil, firstErr
	case len(first) == 0:
		return append([]string{ownedLine}, second...), firstErr, nil
	case len(second) == 0:
		// With no error, a kernel that has no table owners: the first table
		// is the whole filter there.
		return first, secondErr, nil
	}
	return append(append(first[:len(first):len(first)], ownedLine), second...), nil, nil
}

// putFirst writes the filter's first table and reads it back.
func putFirst(held *kept, tun string, overlay netip.Prefix) ([]string, error) {
	if held != nil && held.barred != nil {
		return nil, held.barred
	}
	x := begin()
	wrote := x.answered(write(x, held, tableName(tun), tun, overlay))
	if errors.Is(wrote, errNoTables) {
		return nil, wrote
	}
	x = begin()
	_, shapes, is, err := inspectTable(x, tableName(tun), nil)
	if err == nil && is == asInstalled && shapes[0] != flagsLine(0) {
		// With an owner, and so somebody else's to change and not ours.
		is = changed
	}
	if err := installed(wrote, is, x.answered(err)); err != nil {
		return nil, err
	}
	return shapes, nil
}

// putSecond writes the filter's second table, the one with an owner, and
// reads it back. It returns nothing and no error where the kernel has no
// table owners.
func putSecond(held *kept, tun string, overlay netip.Prefix) ([]string, error) {
	x := begin()
	wrote := x.answered(writeOwned(x, held, tun, overlay))
	if held == nil || held.owning == "" {
		return nil, wrote
	}
	x = begin()
	_, shapes, is, err := inspectTable(x, ownedName(tun), nil)
	if err == nil && is == asInstalled && shapes[0] != flagsLine(tableOwned) {
		is = changed
	}
	if err := installed(wrote, is, x.answered(err)); err != nil {
		return nil, err
	}
	return shapes, nil
}

// installed is what an attempt to write the table came to: what the kernel
// said of the writing, then what it was found to hold, or why that could not
// be read.
func installed(wrote error, is found, read error) error {
	switch {
	case read == nil && is == asInstalled:
		return nil
	case wrote != nil:
		return wrote
	case read != nil:
		return read
	}
	return fmt.Errorf("the kernel took the rules and does not hold them as written: %v", is)
}

// remove deletes the table named name if it is ours. As with install, what
// the kernel then holds decides.
func remove(held *kept, name string) error {
	x := begin()
	err := x.answered(erase(x, held, name))
	if err == nil || errors.Is(err, errNoTables) {
		return err
	}
	if is, _, lookErr := look(begin(), name); lookErr == nil && (is == gone || !held.mine(name, is)) {
		return nil
	}
	return err
}

// read is the table for tun as the kernel holds it: what it is and, when it
// is as installed, what the rules that drop have counted. An error is the
// kernel not saying, which is not the table being gone.
//
// canon is the rules as the kernel gave them back when they were written. A
// table whose rules are no longer those is changed, whatever comments and
// verdicts they carry.
func read(tun string, canon []string) (counts, found, error) {
	x := begin()
	counted, _, is, err := inspectFilter(x, tun, canon, false)
	return counted, is, x.answered(err)
}

// The rest speaks to the kernel inside an exchange.

// look says whose the table named name is: gone, foreign, or asInstalled for
// one that carries our mark, whatever else it holds, with its chains. The
// first request is a single one, which a kernel without nf_tables refuses at
// once and with an error, where a batch would be waited on.
func look(x exchange, name string) (found, []*nftables.Chain, error) {
	c, err := x.conn()
	if err != nil {
		return gone, nil, err
	}
	tables, err := c.ListTablesOfFamily(nftables.TableFamilyIPv6)
	if err != nil {
		if lacksTables(err) {
			return gone, nil, fmt.Errorf("%w: %w", errNoTables, err)
		}
		return gone, nil, fmt.Errorf("listing nftables tables: %w", err)
	}
	var table *nftables.Table
	for _, t := range tables {
		if t.Name == name {
			table = t
		}
	}
	if table == nil {
		return gone, nil, nil
	}
	table.Family = nftables.TableFamilyIPv6
	// The kernel says a table's flags in network byte order, and the library
	// reads them in the machine's.
	table.Flags = binaryutil.BigEndian.Uint32(binaryutil.NativeEndian.PutUint32(table.Flags))

	all, err := c.ListChainsOfTableFamily(nftables.TableFamilyIPv6)
	if err != nil {
		return gone, nil, fmt.Errorf("listing nftables chains: %w", err)
	}
	var chains []*nftables.Chain
	var owner *nftables.Chain
	for _, ch := range all {
		if ch.Table == nil || ch.Table.Name != name {
			continue
		}
		ch.Table = table
		chains = append(chains, ch)
		if ch.Name == ownerChain {
			owner = ch
		}
	}
	if owner == nil {
		return foreign, nil, nil
	}
	marks, err := c.GetRules(table, owner)
	if err != nil {
		return gone, nil, fmt.Errorf("reading the table's mark: %w", err)
	}
	if !isMark(marks) {
		return foreign, nil, nil
	}
	return asInstalled, chains, nil
}

// lacksTables says whether err, from asking for the tables, is the kernel
// saying it has no nf_tables: no netlink family for netfilter at all, or none
// of its subsystems answering to that name. Not being allowed to ask, and
// not being answered, are other errors.
func lacksTables(err error) bool {
	for _, none := range []unix.Errno{unix.EINVAL, unix.EOPNOTSUPP, unix.EPROTONOSUPPORT, unix.EAFNOSUPPORT} {
		if errors.Is(err, none) {
			return true
		}
	}
	return false
}

// isMark says whether rules are the owner chain's one rule.
func isMark(rules []*nftables.Rule) bool {
	if len(rules) != 1 {
		return false
	}
	tag, _ := userdata.GetString(rules[0].UserData, userdata.TypeComment)
	return tag == ownerTag
}

// inspectFilter is the filter for tun as the kernel holds it: its first
// table, unless canon is a filter that is in place without it, and, where
// owned says there is one or canon holds one, its second table, which must
// have its owner. The two count the same packets between them, whichever the
// kernel asks first, so what they have counted is added; and the filter
// itself is the first table, ownedLine, and the second.
func inspectFilter(x exchange, tun string, canon []string, owned bool) (counts, []string, found, error) {
	first, second := parts(canon)
	owned = owned || len(second) != 0
	var counted counts
	var shapes []string
	if canon == nil || len(first) != 0 {
		var is found
		var err error
		counted, shapes, is, err = inspectTable(x, tableName(tun), first)
		if err != nil || is != asInstalled {
			return counts{}, nil, is, err
		}
		if shapes[0] != flagsLine(0) {
			// With an owner, and so somebody else's to change and not ours.
			return counts{}, nil, changed, nil
		}
	}
	if !owned {
		return counted, shapes, asInstalled, nil
	}
	more, twin, is, err := inspectTable(x, ownedName(tun), second)
	if err != nil {
		return counts{}, nil, is, err
	}
	if is != asInstalled || twin[0] != flagsLine(tableOwned) {
		return counts{}, nil, ownedLost, nil
	}
	for i := range counted {
		counted[i] += more[i]
	}
	return counted, append(append(shapes, ownedLine), twin...), asInstalled, nil
}

// flagsLine is how a table's flags are written in what inspectTable returns.
func flagsLine(flags uint32) string { return fmt.Sprintf("table flags %#x", flags) }

// inspectTable is the table named name as the kernel holds it: one of ours
// that is in force, with the filter's two chains on their hooks and the
// filter's rules in them; what those have counted; and the table itself: its
// flags, and then each rule as shapesOf gives it. Where canon is given, a
// table that is not canon's is changed.
func inspectTable(x exchange, name string, canon []string) (counts, []string, found, error) {
	is, chains, err := look(x, name)
	if err != nil || is != asInstalled {
		return counts{}, nil, is, err
	}
	hooked := func(chain string, hook *nftables.ChainHook) *nftables.Chain {
		for _, ch := range chains {
			if ch.Name == chain && ch.Hooknum != nil && *ch.Hooknum == *hook &&
				ch.Priority != nil && *ch.Priority == *nftables.ChainPriorityRaw &&
				// The filter returns what it lets through, so what then
				// becomes of it is the chain's policy.
				ch.Type == nftables.ChainTypeFilter && ch.Policy != nil && *ch.Policy == nftables.ChainPolicyAccept {
				return ch
			}
		}
		return nil
	}
	in, out := hooked(chainName, nftables.ChainHookPrerouting), hooked(outChain, nftables.ChainHookPostrouting)
	// A table with a flag set that is not its owner's is one we did not
	// write: dormant, its chains are on no hook at all, whatever they say.
	if len(chains) != 3 || in == nil || out == nil || in.Table.Flags&^tableOwned != 0 {
		return counts{}, nil, changed, nil
	}
	c, err := x.conn()
	if err != nil {
		return counts{}, nil, gone, err
	}
	var found [2][]*nftables.Rule
	for i, chain := range []*nftables.Chain{in, out} {
		if found[i], err = c.GetRules(chain.Table, chain); err != nil {
			return counts{}, nil, gone, fmt.Errorf("reading the table's rules: %w", err)
		}
	}
	counted, ok := inspect(found[0], found[1])
	// Whether the table has an owner is part of what it is: one that had
	// and has none is not as it was written.
	shapes := []string{flagsLine(in.Table.Flags)}
	shapes = append(shapes, shapesOf(chainName, found[0])...)
	shapes = append(shapes, shapesOf(outChain, found[1])...)
	if !ok || (canon != nil && !slices.Equal(shapes, canon)) {
		return counts{}, nil, changed, nil
	}
	return counted, shapes, asInstalled, nil
}

// shapesOf is each of a chain's rules as text: every expression in it and
// every field of each, but for what a counter has counted. Two rules that
// read alike here do the same thing.
func shapesOf(chain string, rules []*nftables.Rule) []string {
	shapes := make([]string, 0, len(rules))
	for _, r := range rules {
		var b strings.Builder
		b.WriteString(chain)
		for _, e := range r.Exprs {
			if _, counter := e.(*expr.Counter); counter {
				b.WriteString(" counter")
				continue
			}
			fmt.Fprintf(&b, " %T%+v", e, e)
		}
		shapes = append(shapes, b.String())
	}
	return shapes
}

// write puts the table named name in the kernel with our mark, and the two
// chains and their rules for tun and overlay. A table of ours that is there
// is replaced. A table that is not ours is an error, and is not touched.
//
// The table has no owner, and watch keeps it. It is still there when this
// process has been killed, which is why it is written wherever the kernel has
// table owners too: see writeOwned.
func write(x exchange, held *kept, name, tun string, overlay netip.Prefix) error {
	is, _, err := look(x, name)
	if err != nil {
		return err
	}
	if is == foreign && !held.ours() {
		return errForeign(name)
	}
	// From here a table of this name is ours, whatever becomes of it.
	if err := held.own(); err != nil {
		return err
	}
	c, err := x.conn()
	if err != nil {
		return err
	}
	// Whole and in one transaction: there is no moment with half of it, or
	// with none.
	t := &nftables.Table{Family: nftables.TableFamilyIPv6, Name: name}
	if is != gone {
		c.DelTable(t)
	}
	c.AddTable(t)
	fill(c, t, tun, overlay)
	return c.Flush()
}

// writeOwned writes the filter's second table for tun: the same mark, chains
// and rules as the first, in a table that belongs to held's socket. It does
// nothing where the kernel has no table owners (before Linux 5.12), which
// held then records, or where held is not to have one.
//
// Nothing but that socket can change or remove such a table, and `nft flush
// ruleset` passes it by. So while another process's change to the first
// table is being put back, the second is in force.
//
// The kernel removes it when the socket closes, which is when this process
// ends, however it ends. It may do that before it removes the process's
// overlay interface: the kernel promises no order between the two. The first
// table, beside it, stays until the next start replaces it.
//
// A table the socket already owns keeps its place and has its chains and
// rules replaced in one transaction. A table of that name the socket does
// not own is deleted and made again with an owner in one transaction, and
// filled in the next.
func writeOwned(x exchange, held *kept, tun string, overlay netip.Prefix) error {
	if !tableOwners || held == nil || held.plain {
		return nil
	}
	name := ownedName(tun)
	is, chains, err := look(x, name)
	if err != nil {
		return err
	}
	if !held.mine(name, is) {
		return errForeign(name)
	}
	if held.sock == nil {
		sock, err := openSocket()
		if err != nil {
			return err
		}
		if held.raise != nil {
			// Before anything is this socket's: the interface is to outlive
			// it in a process that is killed.
			owner, err := sock.fd()
			if err == nil {
				err = held.raise(owner)
			}
			if err != nil {
				sock.close()
				return err
			}
		}
		held.sock = sock
	}
	sock := held.sock
	if err := sock.within(x); err != nil {
		held.drop()
		return err
	}
	t := &nftables.Table{Family: nftables.TableFamilyIPv6, Name: name}
	if is == asInstalled && held.owning == name {
		sock.c.FlushTable(t)
		for _, chain := range chains {
			sock.c.DelChain(chain)
		}
	} else {
		if beforeOwned != nil {
			beforeOwned()
		}
		err := sock.send(tableBatch(name, is != gone, tableOwned))
		switch {
		case err == nil:
			held.owning = name
			ownersSeen.Store(true)
		case lacksOwners(err) && !ownersSeen.Load() && !appeared(x, name, is):
			held.drop()
			held.plain = true
			return nil
		case lacksOwners(err):
			// Not a kernel without table owners: a table of that name
			// with no owner, made since it was looked for, which the kernel
			// will not give one. Somebody else's.
			held.drop()
			return errForeign(name)
		default:
			// Whether or not the kernel made the table, it is not left
			// there half made: it goes with the socket.
			held.drop()
			if errors.Is(err, unix.EPERM) {
				return fmt.Errorf("a table named %s belongs to another process that is running; it was left alone: %w", name, err)
			}
			return fmt.Errorf("making the table this process owns: %w", err)
		}
	}
	fill(sock.c, t, tun, overlay)
	return sock.c.Flush()
}

// lacksOwners says whether err, from making a table with an owner, may be the
// kernel saying it knows no such flag: before Linux 5.12 it has none. It
// says the same of a table that is there already and has no owner, which it
// will not give one: writeOwned tells the two apart.
func lacksOwners(err error) bool {
	return errors.Is(err, unix.EOPNOTSUPP) || errors.Is(err, unix.EINVAL)
}

// ownersSeen says this kernel has given this process a table with an owner
// at some time, and so is not one without table owners whatever it answers
// afterwards.
var ownersSeen atomic.Bool

// beforeOwned is called, where a test sets it, just before the second table
// is asked for.
var beforeOwned func()

// appeared says whether a table named name is there now that was not when it
// was looked for and found to be was. One that cannot be asked after is
// taken to be there: a kernel is not written down as having no table owners
// on an answer that was not had.
func appeared(x exchange, name string, was found) bool {
	if was != gone {
		return false
	}
	is, _, err := look(x, name)
	return err != nil || is != gone
}

// tableBatch is one transaction that makes the IPv6 table named name with
// flags, after deleting the one that is there where drop says so. It is
// written out here because the netlink library writes every table with no
// flags at all.
func tableBatch(name string, drop bool, flags uint32) []netlink.Message {
	edge := func(kind netlink.HeaderType) netlink.Message {
		return netlink.Message{
			Header: netlink.Header{Type: kind, Flags: netlink.Request},
			Data:   []byte{unix.AF_UNSPEC, unix.NFNETLINK_V0, 0, unix.NFNL_SUBSYS_NFTABLES},
		}
	}
	request := func(kind int, create netlink.HeaderFlags, attributes ...netlink.Attribute) netlink.Message {
		// Marshalling fails only for an attribute too long to carry, which a
		// table's name, an interface's with a prefix, is not.
		data, _ := netlink.MarshalAttributes(attributes)
		return netlink.Message{
			Header: netlink.Header{
				Type:  netlink.HeaderType(unix.NFNL_SUBSYS_NFTABLES<<8 | kind),
				Flags: netlink.Request | netlink.Acknowledge | create,
			},
			Data: append([]byte{unix.NFPROTO_IPV6, unix.NFNETLINK_V0, 0, 0}, data...),
		}
	}
	named := netlink.Attribute{Type: unix.NFTA_TABLE_NAME, Data: []byte(name + "\x00")}
	batch := []netlink.Message{edge(unix.NFNL_MSG_BATCH_BEGIN)}
	if drop {
		batch = append(batch, request(unix.NFT_MSG_DELTABLE, 0, named))
	}
	batch = append(batch, request(unix.NFT_MSG_NEWTABLE, netlink.Create, named,
		netlink.Attribute{Type: unix.NFTA_TABLE_FLAGS, Data: binaryutil.BigEndian.PutUint32(flags)}))
	return append(batch, edge(unix.NFNL_MSG_BATCH_END))
}

// fill queues on c the table's mark, its two chains and their rules.
func fill(c *nftables.Conn, t *nftables.Table, tun string, overlay netip.Prefix) {
	owner := c.AddChain(&nftables.Chain{Name: ownerChain, Table: t})
	c.AddRule(&nftables.Rule{
		Table: t, Chain: owner,
		UserData: userdata.AppendString(nil, userdata.TypeComment, ownerTag),
	})
	accept := nftables.ChainPolicyAccept
	chain := c.AddChain(&nftables.Chain{
		Name:     chainName,
		Table:    t,
		Type:     nftables.ChainTypeFilter,
		Hooknum:  nftables.ChainHookPrerouting,
		Priority: nftables.ChainPriorityRaw,
		Policy:   &accept,
	})
	out := c.AddChain(&nftables.Chain{
		Name:     outChain,
		Table:    t,
		Type:     nftables.ChainTypeFilter,
		Hooknum:  nftables.ChainHookPostrouting,
		Priority: nftables.ChainPriorityRaw,
		Policy:   &accept,
	})
	arriving, leaving := rules(t, chain, out, tun, overlay)
	for _, r := range append(arriving, leaving...) {
		c.AddRule(r)
	}
}

// erase deletes the table named name if it is ours: from the socket that
// owns it, where held's does, and otherwise as any process would, which the
// kernel refuses for a table another process owns.
func erase(x exchange, held *kept, name string) error {
	is, _, err := look(x, name)
	if err != nil || is == gone || !held.mine(name, is) {
		return err
	}
	t := &nftables.Table{Family: nftables.TableFamilyIPv6, Name: name}
	if held != nil && held.sock != nil && held.owning == name {
		if err := held.sock.within(x); err != nil {
			return err
		}
		held.sock.c.DelTable(t)
		if err := held.sock.c.Flush(); err != nil {
			return err
		}
		held.owning = ""
		return nil
	}
	c, err := x.conn()
	if err != nil {
		return err
	}
	c.DelTable(t)
	return c.Flush()
}

// rules are the two chains' rules, in order: eleven for what arrives, in
// chain, and three for what leaves, in out.
func rules(t *nftables.Table, chain, out *nftables.Chain, tun string, overlay netip.Prefix) (arriving, leaving []*nftables.Rule) {
	// The interface name as the kernel compares it: the whole fixed-size
	// field, zero-filled.
	name := make([]byte, unix.IFNAMSIZ)
	copy(name, tun)

	// The loopback interface itself, by its index, which is the same in
	// every network namespace.
	loopback := binaryutil.NativeEndian.PutUint32(loopbackIndex)

	const (
		sourceOffset      = 8  // in an IPv6 header
		destinationOffset = 24 // in an IPv6 header
		addressLen        = 16
		// An ICMPv6 error is eight bytes of its own and then the packet it
		// is about, from that packet's IPv6 header on.
		quotedOffset = 8
		// ICMPv6 types below this are errors; the rest are informational.
		firstInformational = 128
	)
	network := overlay.Masked().Addr().As16()
	mask := make([]byte, addressLen)
	for i := 0; i < overlay.Bits(); i++ {
		mask[i/8] |= 0x80 >> (i % 8)
	}
	// An address at offset from base, in the overlay's range: counted and
	// dropped.
	inOverlay := func(base expr.PayloadBase, offset uint32) []expr.Any {
		return []expr.Any{
			&expr.Payload{DestRegister: 1, Base: base, Offset: offset, Len: addressLen},
			&expr.Bitwise{SourceRegister: 1, DestRegister: 1, Len: addressLen, Mask: mask, Xor: make([]byte, addressLen)},
			&expr.Cmp{Op: expr.CmpOpEq, Register: 1, Data: network[:]},
			&expr.Counter{},
			&expr.Verdict{Kind: expr.VerdictDrop},
		}
	}
	// ICMPv6, whatever extension headers come before it, and its type. The
	// kernel says neither of a packet whose headers it cannot follow to the
	// end, and a rule that asks then matches nothing.
	icmp := func(op expr.CmpOp, then ...expr.Any) []expr.Any {
		return append([]expr.Any{
			&expr.Meta{Key: expr.MetaKeyL4PROTO, Register: 1},
			&expr.Cmp{Op: expr.CmpOpEq, Register: 1, Data: []byte{unix.IPPROTO_ICMPV6}},
			&expr.Payload{DestRegister: 1, Base: expr.PayloadBaseTransportHeader, Offset: 0, Len: 1},
			&expr.Cmp{Op: op, Register: 1, Data: []byte{firstInformational}},
		}, then...)
	}
	tagged := func(in *nftables.Chain, tag string, exprs ...expr.Any) *nftables.Rule {
		return &nftables.Rule{
			Table: t, Chain: in, Exprs: exprs,
			UserData: userdata.AppendString(nil, userdata.TypeComment, tag),
		}
	}
	rule := func(tag string, exprs ...expr.Any) *nftables.Rule { return tagged(chain, tag, exprs...) }
	// By the interface a packet arrived on or is leaving by, which is the
	// overlay's by its name and loopback by its index: out of the chain.
	passes := func(in *nftables.Chain, tag string, key expr.MetaKey, data []byte) *nftables.Rule {
		return tagged(in, tag,
			&expr.Meta{Key: key, Register: 1},
			&expr.Cmp{Op: expr.CmpOpEq, Register: 1, Data: data},
			&expr.Verdict{Kind: expr.VerdictReturn},
		)
	}
	arriving = []*nftables.Rule{
		passes(chain, tagLoopback, expr.MetaKeyIIF, loopback),
		passes(chain, tagTun, expr.MetaKeyIIFNAME, name),
		rule(tagTo, inOverlay(expr.PayloadBaseNetworkHeader, destinationOffset)...),
		rule(tagFrom, inOverlay(expr.PayloadBaseNetworkHeader, sourceOffset)...),
		// The rules after this read the transport header, and a fragment
		// that is not the first has none: the kernel would read whatever
		// stands where one would be. Such a fragment has been judged by its
		// addresses, above, and leaves here. The offset is thirteen bits of
		// the fragment header's second pair of bytes.
		rule(tagLater,
			&expr.Exthdr{DestRegister: 1, Type: unix.IPPROTO_FRAGMENT, Offset: 2, Len: 2, Op: expr.ExthdrOpIpv6},
			&expr.Bitwise{SourceRegister: 1, DestRegister: 1, Len: 2, Mask: []byte{0xff, 0xf8}, Xor: []byte{0, 0}},
			&expr.Cmp{Op: expr.CmpOpNeq, Register: 1, Data: []byte{0, 0}},
			&expr.Verdict{Kind: expr.VerdictReturn},
		),
		rule(tagAboutTo, icmp(expr.CmpOpLt, inOverlay(expr.PayloadBaseTransportHeader, quotedOffset+destinationOffset)...)...),
		rule(tagAboutBy, icmp(expr.CmpOpLt, inOverlay(expr.PayloadBaseTransportHeader, quotedOffset+sourceOffset)...)...),
		// The two above need the quoted packet's addresses, which a first
		// fragment may not hold, and need the packet to say it is ICMPv6,
		// which a first fragment may not do either. An ICMPv6 error is never
		// longer than the smallest MTU there is (RFC 4443, 2.4), and a first
		// fragment holds all its headers (RFC 8200, 4.5). So of first
		// fragments, the last four rules let through what is known not to be
		// an ICMPv6 error, and drop the rest unread; the other fragments of
		// what is dropped are then never put together.
		rule(tagWhole,
			&expr.Exthdr{DestRegister: 1, Type: unix.IPPROTO_FRAGMENT, Offset: 0, Len: 1, Op: expr.ExthdrOpIpv6, Flags: unix.NFT_EXTHDR_F_PRESENT},
			&expr.Cmp{Op: expr.CmpOpEq, Register: 1, Data: []byte{0}},
			&expr.Verdict{Kind: expr.VerdictReturn},
		),
		rule(tagOther,
			&expr.Meta{Key: expr.MetaKeyL4PROTO, Register: 1},
			&expr.Cmp{Op: expr.CmpOpNeq, Register: 1, Data: []byte{unix.IPPROTO_ICMPV6}},
			&expr.Verdict{Kind: expr.VerdictReturn},
		),
		rule(tagAsks, icmp(expr.CmpOpGte, &expr.Verdict{Kind: expr.VerdictReturn})...),
		rule(tagAboutCut, &expr.Counter{}, &expr.Verdict{Kind: expr.VerdictDrop}),
	}
	// What this machine sends or forwards to the overlay's range goes into
	// the overlay interface, or to this machine itself, or nowhere, whatever
	// route it was given.
	leaving = []*nftables.Rule{
		passes(out, tagOutLoopback, expr.MetaKeyOIF, loopback),
		passes(out, tagOutTun, expr.MetaKeyOIFNAME, name),
		tagged(out, tagLeaving, inOverlay(expr.PayloadBaseNetworkHeader, destinationOffset)...),
	}
	return arriving, leaving
}

// inspect says whether arriving and leaving are the two chains' rules, in
// order, each ending in the verdict it was given, and what those that drop
// have counted.
func inspect(arriving, leaving []*nftables.Rule) (counts, bool) {
	type want struct {
		tag     string
		verdict expr.VerdictKind
		counts  int // which of counts it adds to, or -1
	}
	var counted counts
	for _, chain := range []struct {
		found []*nftables.Rule
		want  []want
	}{
		{arriving, []want{
			{tagLoopback, expr.VerdictReturn, -1},
			{tagTun, expr.VerdictReturn, -1},
			{tagTo, expr.VerdictDrop, 0},
			{tagFrom, expr.VerdictDrop, 1},
			{tagLater, expr.VerdictReturn, -1},
			{tagAboutTo, expr.VerdictDrop, 2},
			{tagAboutBy, expr.VerdictDrop, 2},
			{tagWhole, expr.VerdictReturn, -1},
			{tagOther, expr.VerdictReturn, -1},
			{tagAsks, expr.VerdictReturn, -1},
			{tagAboutCut, expr.VerdictDrop, 2},
		}},
		{leaving, []want{
			{tagOutLoopback, expr.VerdictReturn, -1},
			{tagOutTun, expr.VerdictReturn, -1},
			{tagLeaving, expr.VerdictDrop, 3},
		}},
	} {
		if len(chain.found) != len(chain.want) {
			return counts{}, false
		}
		for i, r := range chain.found {
			want := chain.want[i]
			tag, _ := userdata.GetString(r.UserData, userdata.TypeComment)
			if tag != want.tag || len(r.Exprs) == 0 {
				return counts{}, false
			}
			verdict, isVerdict := r.Exprs[len(r.Exprs)-1].(*expr.Verdict)
			if !isVerdict || verdict.Kind != want.verdict {
				return counts{}, false
			}
			for _, e := range r.Exprs {
				if counter, isCounter := e.(*expr.Counter); isCounter && want.counts >= 0 {
					counted[want.counts] += counter.Packets
				}
			}
		}
	}
	return counted, true
}
