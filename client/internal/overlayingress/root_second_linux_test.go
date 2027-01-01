//go:build linux && interface_root

package overlayingress

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/google/nftables"
	"github.com/google/nftables/expr"
	"golang.org/x/sys/unix"
)

// These are the root tests for a filter that has one of its two tables: the
// second where the first is refused, and the first where the second's name is
// not this process's to take. And for whose a table is across namespaces.

// ownersHere says whether a filter installed here has a second table: this
// kernel has table owners, and the suite was not asked to run without them.
func ownersHere(t *testing.T) bool {
	t.Helper()
	if !tableOwners {
		return false
	}
	s, err := openSocket()
	if err != nil {
		t.Fatal(err)
	}
	defer s.close()
	if err := s.within(begin()); err != nil {
		t.Fatal(err)
	}
	err = s.send(tableBatch("overlay_test_owners", false, tableOwned))
	if err != nil && !lacksOwners(err) {
		t.Fatalf("asking the kernel for a table with an owner: %v", err)
	}
	return err == nil
}

// withoutOwners has a test run as on a kernel that has no table owners.
func withoutOwners(t *testing.T) {
	t.Helper()
	was := tableOwners
	tableOwners = false
	t.Cleanup(func() { tableOwners = was })
}

// lines collects what a filter says.
type lines struct {
	sync.Mutex
	said []string
}

func (l *lines) logf(format string, args ...any) {
	l.Lock()
	defer l.Unlock()
	l.said = append(l.said, fmt.Sprintf(format, args...))
}

func (l *lines) has(part string) bool {
	l.Lock()
	defer l.Unlock()
	for _, line := range l.said {
		if strings.Contains(line, part) {
			return true
		}
	}
	return false
}

// streamedThrough sends the neighbour's stream at the node's overlay address
// for so long and returns how many datagrams were sent and how many arrived.
func streamedThrough(t *testing.T, got *atomic.Int64, during time.Duration) (sent int, through int64) {
	t.Helper()
	time.Sleep(50 * time.Millisecond)
	got.Store(0)
	sent = streaming(t, during)()
	time.Sleep(100 * time.Millisecond)
	return sent, got.Load()
}

// untilTables waits for the filter to have these tables.
func untilTables(t *testing.T, filter *Filter, tables string, within time.Duration) time.Duration {
	t.Helper()
	start := time.Now()
	for filter.State().Tables != tables {
		if time.Since(start) > within {
			t.Fatalf("after %v the filter is %+v, want it with tables %q", within, filter.State(), tables)
		}
		time.Sleep(5 * time.Millisecond)
	}
	return time.Since(start)
}

// Where the kernel has table owners and a table of the first's name is
// somebody else's, the filter is in place at once with its second table, which
// needs no name but its own, and says so. Nothing for the overlay address
// arrives, and somebody else's table is as it was. When that table goes, the
// first is written and the filter has both.
//
// On a kernel without table owners the filter is refused, as
// TestATableThatIsNotOursIsLeftAlone shows.
func TestTheSecondTableIsInForceWhereTheFirstsNameIsTaken(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	setUp(t)
	if !ownersHere(t) {
		t.Skip("no table owners here (Linux before 5.12, or the suite run without them): the filter is its first table, and is refused")
	}
	got := counted(t, streamPort)
	if sent := streaming(t, 200*time.Millisecond)(); got.Load() == 0 {
		t.Fatalf("the rig delivers none of %d datagrams when no filter is written", sent)
	}

	c, err := nftables.New()
	if err != nil {
		t.Fatal(err)
	}
	theirs := c.AddTable(&nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName(tunName)})
	chain := c.AddChain(&nftables.Chain{Name: "theirs", Table: theirs})
	c.AddRule(&nftables.Rule{Table: theirs, Chain: chain, Exprs: []expr.Any{&expr.Counter{}}})
	if err := c.Flush(); err != nil {
		t.Fatal(err)
	}
	before := listing()

	var said lines
	start := time.Now()
	filter, err := Install(tunName, range48, said.logf)
	if err != nil {
		t.Fatalf("Install beside somebody else's table of the first name: %v", err)
	}
	defer filter.Close()
	took := time.Since(start)
	state := filter.State()
	if !state.Installed || state.Tables != TablesOwned || !strings.Contains(state.Lacking, "not this program's") || took > time.Second {
		t.Fatalf("after %v: %+v, want installed at once with the second table only, the first's name being somebody else's", took, state)
	}
	if !said.has("in place with its second table only") || !said.has("not this program's") {
		t.Errorf("said %q, want that it has its second table only and why", said.said)
	}
	if !strings.Contains(listing(), before) {
		t.Fatalf("somebody else's table was changed:\n%s\nit was:\n%s", listing(), before)
	}

	sent, through := streamedThrough(t, got, time.Second)
	state = filter.State()
	t.Logf("%d datagrams sent at the overlay address with the second table only: %d arrived; %+v", sent, through, state)
	if through != 0 || state.ToOverlay == 0 {
		t.Errorf("%d of %d datagrams for the overlay address arrived, and %d were counted as refused; want none and some", through, sent, state.ToOverlay)
	}
	if _, ok := fromNeighbour(t, "tcp", neighbourLAN.String(), netip.AddrPortFrom(nodeOverlay, tcpOverlayPort).String(), ""); ok {
		t.Error("the neighbour reached the overlay address through the second table alone")
	}
	if !strings.Contains(listing(), before) {
		t.Fatalf("somebody else's table was changed:\n%s\nit was:\n%s", listing(), before)
	}

	// Their table gone, the name is free: the first is written, and the
	// second is not written again for it.
	had := state.ToOverlay
	c, _ = nftables.New()
	c.DelTable(theirs)
	if err := c.Flush(); err != nil {
		t.Fatal(err)
	}
	t.Logf("both tables %v after somebody else's was removed", untilTables(t, filter, TablesBoth, 5*time.Second).Round(time.Millisecond))
	if state := filter.State(); !state.Installed || state.Lacking != "" || state.Restored != 0 || state.ToOverlay < had {
		t.Errorf("with both: %+v, want nothing lacking, nothing put back, and what was counted kept", state)
	}
	if !said.has("has both its tables") {
		t.Errorf("said %q, want that it has both its tables", said.said)
	}
	if err := filter.Close(); err != nil {
		t.Fatal(err)
	}
	if out := listing(); out != "" {
		t.Fatalf("something is left after Close:\n%s", out)
	}
}

// A node that has its second table only, because the first table's name is
// somebody else's, is the case in which nothing is left behind a process that
// is killed: the second table goes with its socket. So the overlay interface
// has to go first, and it does, whatever order the process came to hold the
// two in. The filter keeps a descriptor of the interface's own file numbered
// above its socket's (Filter.Hold), an ending process is let go of from its
// highest number down, and an interface is gone when the last descriptor of
// its file is.
//
// Each round is a node killed while datagrams are sent to its overlay address.
// The orders are a node's own, the interface's file opened before the socket,
// the interface's file at a number freed below the socket's, and the socket
// opened anew above where the interface's file was being kept. Nothing arrives
// in any of them.
//
// The rig is shown to measure this first, with a process that does not call
// Hold.
func TestTheSecondTableIsThereForAsLongAsAKilledNodesInterface(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	if !ownersHere(t) {
		t.Skip("no table owners here (Linux before 5.12, or the suite run without them): there is no second table, and the first being refused the filter is")
	}
	got := counted(t, streamPort)

	// The rig delivers it when no filter is written, on a socket that is not
	// bound to the overlay address.
	bare := keeper(t, "bare")
	if sent := streaming(t, 200*time.Millisecond)(); got.Load() == 0 {
		t.Fatalf("the rig delivers none of %d datagrams when no filter is written", sent)
	}
	bare.Process.Kill()
	bare.Wait()

	// Somebody else's table of the first's name, for as long as the test
	// runs: every node here has its second table only.
	c, err := nftables.New()
	if err != nil {
		t.Fatal(err)
	}
	theirs := c.AddTable(&nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName(tunName)})
	chain := c.AddChain(&nftables.Chain{Name: "theirs", Table: theirs})
	c.AddRule(&nftables.Rule{Table: theirs, Chain: chain, Exprs: []expr.Any{&expr.Counter{}}})
	if err := c.Flush(); err != nil {
		t.Fatal(err)
	}
	before := listing()

	// One node killed while datagrams are sent: how many were sent and how
	// many arrived, and the numbers it held its files at.
	killed := func(round int, how string) (sent int, through int64, held descriptors) {
		t.Helper()
		time.Sleep(50 * time.Millisecond)
		got.Store(0)
		node, held := keeperWith(t, how)
		if is, _, err := look(begin(), ownedName(tunName)); err != nil || is != asInstalled {
			t.Fatalf("round %d (%s): the second table is %v, %v, want it installed", round, how, is, err)
		}
		if out := listing(); !strings.Contains(out, before) || strings.Count(out, "table ip6 ") != 2 {
			t.Fatalf("round %d (%s): the tables are not somebody else's and the second:\n%s", round, how, out)
		}
		finish := streaming(t, 600*time.Millisecond)
		time.Sleep(200*time.Millisecond + time.Duration(round)*7*time.Millisecond)
		counted, _, is, err := inspectTable(begin(), ownedName(tunName), nil)
		if err != nil || is == gone || counted[0] == 0 {
			t.Fatalf("round %d (%s): before the kill the second table is %v, %v, and has refused %d", round, how, is, err, counted[0])
		}
		if err := node.Process.Signal(syscall.SIGKILL); err != nil {
			t.Fatal(err)
		}
		node.Wait()
		sent = finish()
		time.Sleep(50 * time.Millisecond)
		through = got.Load()
		if _, err := net.InterfaceByName(tunName); err == nil {
			t.Fatalf("round %d (%s): the overlay interface outlived its process", round, how)
		}
		// Nothing of the node's is left, and somebody else's table is as it was.
		if out := listing(); out != before {
			t.Fatalf("round %d (%s): after the kill the tables are:\n%s\nwant somebody else's alone, as it was:\n%s", round, how, out, before)
		}
		return sent, through, held
	}

	// The rig: without Hold, and with the interface's file below the socket,
	// the socket is let go of first.
	const without = 5
	var kills int64
	for round := range without {
		_, through, held := killed(round, "late-unheld")
		if held.above != -1 || held.tun != -1 {
			t.Fatalf("a node without Hold says it keeps the interface's file: %+v", held)
		}
		if through != 0 {
			kills++
		}
	}
	if kills == 0 {
		t.Errorf("without Hold nothing arrived around %d kills: the rig does not measure the order", without)
	}

	const rounds = 10
	var sent int
	for _, how := range []string{"kept", "late", "low", "reopened"} {
		for round := range rounds {
			n, through, held := killed(round, how)
			sent += n
			if round == 0 {
				t.Logf("%s: the interface's file opened as descriptor %d, the socket that owns the second table %d, the interface's file kept at %d", how, held.tun, held.owner, held.above)
			}
			if held.owner < 0 || held.above <= held.owner {
				t.Fatalf("round %d (%s): the interface's file is kept at %d and the owning socket is %d, want it above", round, how, held.above, held.owner)
			}
			switch {
			case how == "late" && held.tun > held.owner, how == "low" && held.tun > held.owner:
				t.Fatalf("round %d (%s): the interface's own descriptor %d is above the socket's %d: this is not the order the round is for", round, how, held.tun, held.owner)
			}
			if through != 0 {
				t.Fatalf("round %d (%s, descriptors %+v): %d of %d datagrams for the overlay address arrived around the node's being killed", round, how, held, through, n)
			}
		}
	}
	t.Logf("with its second table only: %d kills in four orders, %d datagrams sent at the overlay address across them, all refused",
		4*rounds, sent)

	c, _ = nftables.New()
	c.DelTable(theirs)
	if err := c.Flush(); err != nil {
		t.Fatal(err)
	}
}

// Where the kernel has table owners and the lock cannot be had, because another
// process holds it or its directory cannot be written, the filter is in place
// at once with its second table only and writes nothing under the first's
// name. Nothing for the overlay address arrives, and the filter has both tables
// when the lock can be had.
//
// On a kernel without table owners the lock is waited for and the filter is
// then refused, as TestInstallWaitsForALockHeldForAMoment shows.
func TestTheSecondTableIsInForceWithoutTheLock(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	setUp(t)
	if !ownersHere(t) {
		t.Skip("no table owners here (Linux before 5.12, or the suite run without them): the filter is its first table, and is refused")
	}
	got := counted(t, streamPort)
	if sent := streaming(t, 200*time.Millisecond)(); got.Load() == 0 {
		t.Fatalf("the rig delivers none of %d datagrams when no filter is written", sent)
	}
	wasDirs := lockDirs
	t.Cleanup(func() { lockDirs = wasDirs })

	readOnly := t.TempDir()
	if err := unix.Mount("tmpfs", readOnly, "tmpfs", unix.MS_RDONLY, ""); err != nil {
		t.Fatalf("mounting a read-only directory: %v", err)
	}
	t.Cleanup(func() { unix.Unmount(readOnly, unix.MNT_DETACH) })
	var other *os.File

	for _, c := range []struct {
		what   string
		refuse func()
		allow  func()
		reason string
	}{
		{
			what: "the lock held by another",
			refuse: func() {
				lockDirs = []string{t.TempDir()}
				var err error
				// Another open of the lock's file, as another process's is.
				if other, err = hold(tunName); err != nil {
					t.Fatal(err)
				}
			},
			allow:  func() { other.Close() },
			reason: ErrBusy.Error(),
		},
		{
			what:   "the lock's directory read-only",
			refuse: func() { lockDirs = []string{readOnly} },
			allow: func() {
				if err := unix.Mount("", readOnly, "", unix.MS_REMOUNT, ""); err != nil {
					t.Fatalf("making the directory writable: %v", err)
				}
			},
			reason: "read-only file system",
		},
	} {
		c.refuse()
		var said lines
		start := time.Now()
		filter, err := Install(tunName, range48, said.logf)
		if err != nil {
			t.Fatalf("with %s, Install: %v", c.what, err)
		}
		took := time.Since(start)
		state := filter.State()
		if !state.Installed || state.Tables != TablesOwned || !strings.Contains(state.Lacking, c.reason) || took > time.Second {
			t.Fatalf("with %s, after %v: %+v, want installed at once with the second table only, and why", c.what, took, state)
		}
		if is, _, err := look(begin(), tableName(tunName)); err != nil || is != gone {
			t.Fatalf("with %s, a table of the first's name is %v, %v: want none written without the lock", c.what, is, err)
		}
		sent, through := streamedThrough(t, got, time.Second)
		state = filter.State()
		t.Logf("with %s: %d datagrams sent at the overlay address, %d arrived; %+v", c.what, sent, through, state)
		if through != 0 || state.ToOverlay == 0 {
			t.Errorf("with %s, %d of %d datagrams for the overlay address arrived, and %d were counted as refused; want none and some", c.what, through, sent, state.ToOverlay)
		}

		c.allow()
		t.Logf("with %s: both tables %v after it was mended", c.what, untilTables(t, filter, TablesBoth, 5*time.Second).Round(time.Millisecond))
		if state := filter.State(); !state.Installed || state.Lacking != "" || state.Restored != 0 {
			t.Errorf("with %s mended: %+v, want both tables, nothing lacking and nothing put back", c.what, state)
		}
		if is, _, err := look(begin(), tableName(tunName)); err != nil || is != asInstalled {
			t.Errorf("with %s mended, the first table is %v, %v", c.what, is, err)
		}
		if !said.has("in place with its second table only") || !said.has("has both its tables") {
			t.Errorf("with %s, said %q, want that it had its second table only and then both", c.what, said.said)
		}
		// Kept as any other is, from then on.
		if err := Remove(tunName); !errors.Is(err, ErrBusy) {
			t.Errorf("with %s mended, Remove while the filter is kept: %v, want ErrBusy", c.what, err)
		}
		if err := filter.Close(); err != nil {
			t.Fatal(err)
		}
		if out := listing(); out != "" {
			t.Fatalf("with %s, something is left after Close:\n%s", c.what, out)
		}
	}

	// A filter that never had the lock deletes nothing under the first's
	// name when it closes: here somebody else's, made while it was kept.
	lockDirs = []string{t.TempDir()}
	other, err := hold(tunName)
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	filter, err := Install(tunName, range48, t.Logf)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := install(&kept{plain: true}, tunName, range48); err != nil { // as another keeper's
		t.Fatal(err)
	}
	if err := filter.Close(); err != nil {
		t.Fatal(err)
	}
	if out := listing(); !strings.Contains(out, tableName(tunName)+"\n") || strings.Contains(out, ownedName(tunName)) {
		t.Fatalf("after Close without the lock, want the first table left and the second gone:\n%s", out)
	}
}

// A table of the second's name that somebody makes in the instant between the
// filter's looking for it and asking for its own is refused by the kernel in
// the words a kernel without table owners uses: it will not give an owner to
// a table that is there and has none. That is not such a kernel, and is not
// written down as one. The filter is in place with its first table only and
// says whose the name is, the table that appeared is left as it is, and when
// it goes the filter has both.
//
// So the process asks for its second table again, and says what is lacking.
func TestTheSecondTableIsAskedForAgainWhereItsNameWasTaken(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	setUp(t)
	if !ownersHere(t) {
		t.Skip("no table owners here (Linux before 5.12, or the suite run without them): there is no second table")
	}
	// As in a process that has not yet been given a table with an owner,
	// which is when the kernel's answer is all there is to go on.
	wasSeen, wasBefore := ownersSeen.Load(), beforeOwned
	ownersSeen.Store(false)
	t.Cleanup(func() { ownersSeen.Store(wasSeen); beforeOwned = wasBefore })

	var theirs *nftables.Table
	var made int
	beforeOwned = func() {
		if made++; made != 1 {
			return
		}
		c, err := nftables.New()
		if err != nil {
			t.Error(err)
			return
		}
		theirs = c.AddTable(&nftables.Table{Family: nftables.TableFamilyIPv6, Name: ownedName(tunName)})
		chain := c.AddChain(&nftables.Chain{Name: "theirs", Table: theirs})
		c.AddRule(&nftables.Rule{Table: theirs, Chain: chain, Exprs: []expr.Any{&expr.Counter{}}})
		if err := c.Flush(); err != nil {
			t.Error(err)
		}
	}

	var said lines
	filter, err := Install(tunName, range48, said.logf)
	if err != nil {
		t.Fatalf("Install as a table of the second name appears: %v", err)
	}
	defer filter.Close()
	if made == 0 || theirs == nil {
		t.Fatal("the rig: nothing was made as the second table was asked for")
	}
	state := filter.State()
	if !state.Installed || state.Tables != TablesFirst || !strings.Contains(state.Lacking, "not this program's") {
		t.Fatalf("%+v, want installed with the first table only, the second's name being somebody else's", state)
	}
	filter.mu.Lock()
	plain := filter.held.plain
	filter.mu.Unlock()
	if plain {
		t.Fatal("the kernel was written down as having no table owners")
	}
	if !said.has("in place with its first table only") {
		t.Errorf("said %q, want that it has its first table only", said.said)
	}
	theirsNow := func() string {
		out := listing()
		at := strings.Index(out, "table ip6 "+ownedName(tunName)+"\n")
		if at < 0 {
			return ""
		}
		rest := out[at:]
		if next := strings.Index(rest[1:], "table ip6 "); next >= 0 {
			rest = rest[:next+1]
		}
		return rest
	}
	before := theirsNow()
	if !strings.Contains(before, "chain theirs, 1 rules") {
		t.Fatalf("the table that appeared is not as it was made:\n%s", listing())
	}
	if _, ok := fromNeighbour(t, "tcp", neighbourLAN.String(), netip.AddrPortFrom(nodeOverlay, tcpOverlayPort).String(), ""); ok {
		t.Error("the neighbour reached the overlay address through the first table alone")
	}
	// Tried every second, and left alone every time.
	time.Sleep(1500 * time.Millisecond)
	if now := theirsNow(); now != before {
		t.Fatalf("somebody else's table was changed at a later try:\n%s\nit was:\n%s", now, before)
	}

	// The name free again, the second table is asked for and given.
	c, err := nftables.New()
	if err != nil {
		t.Fatal(err)
	}
	c.DelTable(theirs)
	if err := c.Flush(); err != nil {
		t.Fatal(err)
	}
	t.Logf("both tables %v after the table that appeared was removed", untilTables(t, filter, TablesBoth, 5*time.Second).Round(time.Millisecond))
	if state := filter.State(); !state.Installed || state.Lacking != "" || !hasOwner(t) {
		t.Errorf("with both: %+v, want nothing lacking and a second table with its owner", state)
	}
	if err := filter.Close(); err != nil {
		t.Fatal(err)
	}
	if out := listing(); out != "" {
		t.Fatalf("something is left after Close:\n%s", out)
	}
}

// A table of the second's name that this process's socket does not own is not
// this program's, mark or no mark in the lock's file: ours went with the
// process that owned it. One without the mark is left as it is. One that
// another running process owns cannot be taken. Either way the filter is in
// place with its first table only and says so, where it said nothing before;
// and when the name is free it has both.
func TestATableOfTheSecondNameThatIsNotOursIsLeftAlone(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	setUp(t)
	if !ownersHere(t) {
		t.Skip("no table owners here (Linux before 5.12, or the suite run without them): there is no second table")
	}
	wasDirs := lockDirs
	lockDirs = []string{t.TempDir()}
	t.Cleanup(func() { lockDirs = wasDirs })
	reaches := func() bool {
		_, ok := fromNeighbour(t, "tcp", neighbourLAN.String(), netip.AddrPortFrom(nodeOverlay, tcpOverlayPort).String(), "")
		return ok
	}

	// Somebody else's, with no mark and no owner, where the lock's file says
	// this program has written tables of the interface's name.
	lock, err := hold(tunName)
	if err != nil {
		t.Fatal(err)
	}
	if err := (&kept{lock: lock}).own(); err != nil {
		t.Fatal(err)
	}
	lock.Close()
	c, err := nftables.New()
	if err != nil {
		t.Fatal(err)
	}
	theirs := c.AddTable(&nftables.Table{Family: nftables.TableFamilyIPv6, Name: ownedName(tunName)})
	chain := c.AddChain(&nftables.Chain{Name: "theirs", Table: theirs})
	c.AddRule(&nftables.Rule{Table: theirs, Chain: chain, Exprs: []expr.Any{&expr.Counter{}}})
	if err := c.Flush(); err != nil {
		t.Fatal(err)
	}
	before := listing()

	var said lines
	filter, err := Install(tunName, range48, said.logf)
	if err != nil {
		t.Fatalf("Install beside somebody else's table of the second name: %v", err)
	}
	state := filter.State()
	if !state.Installed || state.Tables != TablesFirst || !strings.Contains(state.Lacking, "not this program's") {
		t.Fatalf("%+v, want installed with the first table only, the second's name being somebody else's", state)
	}
	if !said.has("in place with its first table only") {
		t.Errorf("said %q, want that it has its first table only", said.said)
	}
	if !strings.Contains(listing(), before) {
		t.Fatalf("somebody else's table was changed:\n%s\nit was:\n%s", listing(), before)
	}
	if reaches() {
		t.Error("the neighbour reached the overlay address through the first table alone")
	}
	// Tried every second, and left alone every time.
	time.Sleep(1500 * time.Millisecond)
	if !strings.Contains(listing(), before) {
		t.Fatalf("somebody else's table was changed at a later try:\n%s\nit was:\n%s", listing(), before)
	}
	if err := filter.Close(); err != nil {
		t.Fatal(err)
	}
	if err := Remove(tunName); err != nil {
		t.Fatal(err)
	}
	if out := listing(); out != before {
		t.Fatalf("after Close and Remove, want only somebody else's table as it was:\n%s\nit was:\n%s", out, before)
	}
	c, _ = nftables.New()
	c.DelTable(theirs)
	if err := c.Flush(); err != nil {
		t.Fatal(err)
	}

	// Another running process's, which the kernel does not let anybody else
	// delete: with our mark in it or not.
	theirSocket, err := openSocket()
	if err != nil {
		t.Fatal(err)
	}
	if err := theirSocket.within(begin()); err != nil {
		t.Fatal(err)
	}
	if err := theirSocket.send(tableBatch(ownedName(tunName), false, tableOwned)); err != nil {
		t.Fatalf("making another process's table with an owner: %v", err)
	}
	fill(theirSocket.c, &nftables.Table{Family: nftables.TableFamilyIPv6, Name: ownedName(tunName)}, tunName, probeRange)
	if err := theirSocket.c.Flush(); err != nil {
		t.Fatal(err)
	}
	said = lines{}
	filter, err = Install(tunName, range48, said.logf)
	if err != nil {
		t.Fatalf("Install beside another process's table of the second name: %v", err)
	}
	defer filter.Close()
	state = filter.State()
	if !state.Installed || state.Tables != TablesFirst || !strings.Contains(state.Lacking, "belongs to another process") {
		t.Fatalf("%+v, want installed with the first table only, the second's name being another process's", state)
	}
	if !said.has("in place with its first table only") || !said.has("belongs to another process") {
		t.Errorf("said %q, want that it has its first table only and why", said.said)
	}
	if reaches() {
		t.Error("the neighbour reached the overlay address through the first table alone")
	}
	// That process gone, its table goes with it, and the name is free.
	theirSocket.close()
	t.Logf("both tables %v after the other process's went", untilTables(t, filter, TablesBoth, 5*time.Second).Round(time.Millisecond))
	if state := filter.State(); state.Lacking != "" || state.Restored != 0 || !hasOwner(t) {
		t.Errorf("%+v, owner %v: want both tables, nothing lacking and nothing put back", state, hasOwner(t))
	}
	if err := filter.Close(); err != nil {
		t.Fatal(err)
	}
	if out := listing(); out != "" {
		t.Fatalf("something is left after Close:\n%s", out)
	}
}

// A record is believed only for the namespace that wrote it: the lock's file
// names it by its cookie as well as its number. Somebody else's table without
// a mark, of the first table's name, is left by clean-up in another namespace.
//
// Not in the test's own namespaces: each process here is started in a new
// one, which goes when it ends.
func TestARecordIsForTheNamespaceItWasWrittenIn(t *testing.T) {
	rooted(t)
	if _, ok := netnsCookie(); !ok {
		t.Skip("this kernel gives network namespaces no cookie (before Linux 5.14): there the lock's file names a namespace by its number alone")
	}
	dir := t.TempDir()
	inNew := func(to, what string) (string, error) {
		cmd := exec.Command(os.Args[0])
		cmd.Env = append(os.Environ(), probeEnv+"="+strings.Join([]string{"record", dir, to, what}, " "))
		cmd.SysProcAttr = &syscall.SysProcAttr{Unshareflags: syscall.CLONE_NEWNET}
		out, err := cmd.Output()
		return strings.TrimSpace(string(out)), err
	}
	wrote, err := inNew("-", "write")
	if err != nil {
		t.Fatalf("recording in a new namespace: %v\n%s", err, wrote)
	}
	link, cookie, _ := strings.Cut(wrote, " ")
	t.Logf("recorded in %s, cookie %s", link, cookie)

	var number uint64
	if _, err := fmt.Sscanf(link, "net:[%d]", &number); err != nil {
		t.Fatalf("the namespace's link %q: %v", link, err)
	}

	// Another namespace with that number.
	numbers := takeNumbers(t)
	defer numbers.letGo()
	for start := time.Now(); ; {
		if time.Since(start) > 20*time.Second {
			t.Skipf("no other namespace had the number of %s within 20s", link)
		}
		switch lowest := numbers.next(); {
		case lowest < number:
			continue
		case lowest > number:
			time.Sleep(20 * time.Millisecond)
			continue
		}
		numbers.giveBackLast()
		out, err := inNew(link, "check")
		var exit *exec.ExitError
		if errors.As(err, &exit) && exit.ExitCode() == 3 {
			continue
		}
		if err != nil {
			t.Fatalf("in the other namespace: %v\n%s", err, out)
		}
		fields := strings.Fields(out)
		if len(fields) != 3 || fields[0] == cookie {
			t.Fatalf("the other namespace says %q, want another cookie than %s", out, cookie)
		}
		if fields[1] != "not-ours" || fields[2] != "left" {
			t.Fatalf("in another namespace the record was taken as %s and somebody else's table was %s; want not-ours and left", fields[1], fields[2])
		}
		return
	}
}

// numbers holds namespace numbers for the test, from one thread of its own.
// The thread is never given back to the runtime, and ends with its goroutine.
type numbers struct {
	t    *testing.T
	ask  chan string
	said chan uint64
}

func takeNumbers(t *testing.T) *numbers {
	n := &numbers{t: t, ask: make(chan string), said: make(chan uint64)}
	go func() {
		runtime.LockOSThread()
		var kept []int
		defer func() {
			for _, fd := range kept {
				unix.Close(fd)
			}
			close(n.said)
		}()
		take := func() (int, uint64) {
			if err := unix.Unshare(unix.CLONE_NEWUTS); err != nil {
				t.Errorf("a new UTS namespace: %v", err)
				return -1, 0
			}
			fd, err := unix.Open("/proc/thread-self/ns/uts", unix.O_RDONLY|unix.O_CLOEXEC, 0)
			if err != nil {
				t.Errorf("the thread's UTS namespace: %v", err)
				return -1, 0
			}
			var st unix.Stat_t
			if err := unix.Fstat(fd, &st); err != nil {
				t.Errorf("the thread's UTS namespace: %v", err)
			}
			return fd, st.Ino
		}
		for what := range n.ask {
			switch what {
			case "next":
				fd, number := take()
				if fd >= 0 {
					kept = append(kept, fd)
				}
				n.said <- number
			case "give back the last":
				// The thread is in it, and goes into another first.
				last := kept[len(kept)-1]
				fd, _ := take()
				unix.Close(last)
				kept[len(kept)-1] = fd
				n.said <- 0
			}
		}
	}()
	return n
}

func (n *numbers) next() uint64  { n.ask <- "next"; return <-n.said }
func (n *numbers) giveBackLast() { n.ask <- "give back the last"; <-n.said }
func (n *numbers) letGo()        { close(n.ask); <-n.said }

// recordProbe is what TestARecordIsForTheNamespaceItWasWrittenIn
// runs in a namespace of its own. To write: the record, as a process that
// wrote a table leaves it; it prints the namespace's link and cookie. To
// check, in a namespace whose link is to: somebody else's table of the first
// table's name, then clean-up; it prints the cookie, whether the record was
// taken as this namespace's, and whether the table was left. Where the
// namespace's link is another, it exits with 3.
func recordProbe(dir, to, what string) int {
	lockDirs = []string{dir}
	link, err := os.Readlink("/proc/self/ns/net")
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	cookie, _ := netnsCookie()
	fail := func(err error) int {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	if what == "write" {
		lock, err := hold(tunName)
		if err != nil {
			return fail(err)
		}
		defer lock.Close()
		if err := (&kept{lock: lock}).own(); err != nil {
			return fail(err)
		}
		fmt.Println(link, cookie)
		return 0
	}
	if link != to {
		return 3
	}
	c, err := nftables.New()
	if err != nil {
		return fail(err)
	}
	theirs := c.AddTable(&nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName(tunName)})
	c.AddChain(&nftables.Chain{Name: "theirs", Table: theirs})
	if err := c.Flush(); err != nil {
		return fail(err)
	}
	lock, err := hold(tunName)
	if err != nil {
		return fail(err)
	}
	ours := (&kept{lock: lock}).ours()
	lock.Close()
	if err := Remove(tunName); err != nil {
		return fail(err)
	}
	is, _, err := look(begin(), tableName(tunName))
	if err != nil {
		return fail(err)
	}
	taken, left := "not-ours", "left"
	if ours {
		taken = "ours"
	}
	if is == gone {
		left = "deleted"
	}
	fmt.Println(cookie, taken, left)
	return 0
}
