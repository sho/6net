//go:build linux && interface_root

package overlayingress

import (
	"bufio"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"slices"
	"strconv"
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

// These are the root tests for whose the filter's tables are: the second
// table its process's alone where the kernel has table owners, and the first
// this program's by the lock.

const streamPort = 7300

// counted listens for datagrams on every address of this machine at port,
// and counts them.
func counted(t *testing.T, port uint16) *atomic.Int64 {
	t.Helper()
	conn, err := net.ListenUDP("udp6", &net.UDPAddr{Port: int(port)})
	if err != nil {
		t.Fatalf("listening on port %d: %v", port, err)
	}
	t.Cleanup(func() { conn.Close() })
	var n atomic.Int64
	go func() {
		for b := make([]byte, 64); ; {
			if _, _, err := conn.ReadFromUDPAddrPort(b); err != nil {
				return
			}
			n.Add(1)
		}
	}()
	return &n
}

// streaming has the neighbour send datagrams to the node's overlay address as
// fast as it can for so long, and returns what says how many it sent when it
// has.
func streaming(t *testing.T, during time.Duration) func() int {
	t.Helper()
	cmd := exec.Command("ip", "netns", "exec", os.Getenv(neighbourEnv), os.Args[0])
	cmd.Env = append(os.Environ(), probeEnv+"="+strings.Join([]string{
		"stream", neighbourLAN.String(), netip.AddrPortFrom(nodeOverlay, streamPort).String(),
		strconv.Itoa(int(during.Milliseconds())),
	}, " "))
	var out strings.Builder
	cmd.Stdout = &out
	if err := cmd.Start(); err != nil {
		t.Fatalf("starting the stream: %v", err)
	}
	return func() int {
		if err := cmd.Wait(); err != nil {
			t.Fatalf("the stream: %v", err)
		}
		sent, _ := strconv.Atoi(out.String())
		return sent
	}
}

// hasOwner says whether the filter has its second table, with an owner.
func hasOwner(t *testing.T) bool {
	t.Helper()
	is, chains, err := look(begin(), ownedName(tunName))
	if err != nil {
		t.Fatalf("looking for the filter's second table: %v", err)
	}
	return is == asInstalled && len(chains) != 0 && chains[0].Table.Flags&tableOwned != 0
}

// Where the kernel has table owners, the filter's second table is its
// process's alone: another process's `nft flush ruleset` passes it by, and its
// deleting the table, emptying it, adding a rule or setting it dormant is
// refused. The first table is put back after each of those, with the second in
// force all the while, so nothing for the overlay address arrives.
//
// On a kernel without table owners, and with plainEnv set, the first table is
// the whole filter, and what is tested is that each removal is answered in
// time: see putBackAfterEachRemoval.
func TestTheSecondTableIsInForceWhileTheFirstIsPutBack(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	setUp(t)
	got := counted(t, streamPort)

	// The rig delivers the stream when no filter is written.
	if sent := streaming(t, 200*time.Millisecond)(); got.Load() == 0 {
		t.Fatalf("the rig delivers none of %d datagrams when no filter is written", sent)
	}

	filter, err := Install(tunName, range48, t.Logf)
	if err != nil {
		t.Fatalf("Install: %v", err)
	}
	defer filter.Close()
	// On a kernel that has no table owners (Linux before 5.12) this is the
	// same as with plainEnv set: the first table is the whole filter.
	owned := hasOwner(t)
	time.Sleep(50 * time.Millisecond) // what the rig's stream left on its way
	got.Store(0)

	another := func(how func(c *nftables.Conn)) error {
		c, err := nftables.New()
		if err != nil {
			t.Fatal(err)
		}
		how(c)
		return c.Flush()
	}
	type change struct {
		what string
		how  func(c *nftables.Conn)
	}
	changesTo := func(name string) []change {
		table := &nftables.Table{Family: nftables.TableFamilyIPv6, Name: name}
		in := &nftables.Chain{Name: chainName, Table: table}
		return []change{
			{"deleting the table", func(c *nftables.Conn) { c.DelTable(table) }},
			{"emptying the table", func(c *nftables.Conn) { c.FlushTable(table) }},
			{"emptying the chain", func(c *nftables.Conn) { c.FlushChain(in) }},
			{"adding a rule that accepts everything, first", func(c *nftables.Conn) {
				c.InsertRule(&nftables.Rule{Table: table, Chain: in, Exprs: []expr.Any{&expr.Verdict{Kind: expr.VerdictAccept}}})
			}},
		}
	}

	// While datagrams keep coming: the whole ruleset flushed and
	// each change tried on each table, over and over.
	finish := streaming(t, 1500*time.Millisecond)
	flushes, tried, refused := 0, 0, 0
	for end := time.Now().Add(1300 * time.Millisecond); time.Now().Before(end); {
		if err := another(func(c *nftables.Conn) { c.FlushRuleset() }); err != nil {
			t.Fatalf("flushing the ruleset: %v", err)
		}
		flushes++
		for _, change := range changesTo(tableName(tunName)) {
			// Whatever it comes to: the table may be out, or just back.
			another(change.how)
			tried++
		}
		if !owned {
			continue
		}
		for _, change := range changesTo(ownedName(tunName)) {
			if err := another(change.how); !errors.Is(err, unix.EPERM) {
				t.Fatalf("%s, the second, from another socket: %v, want it refused as not permitted", change.what, err)
			}
			refused++
		}
		// Dormant, which the library cannot say: the same refusal.
		other, err := openSocket()
		if err != nil {
			t.Fatal(err)
		}
		other.within(begin())
		err = other.send(tableBatch(ownedName(tunName), false, unix.NFT_TABLE_F_DORMANT))
		other.close()
		if !errors.Is(err, unix.EPERM) {
			t.Fatalf("setting the second table dormant from another socket: %v, want it refused as not permitted", err)
		}
		refused++
	}
	sent := finish()
	time.Sleep(100 * time.Millisecond)
	through := got.Load()
	filter.reconcile()
	state := filter.State()
	if !owned {
		if !state.Installed || state.Restored == 0 {
			t.Errorf("state = %+v, want installed, and the first table put back", state)
		}
		putBackAfterEachRemoval(t, filter)
		return
	}
	t.Logf("%d flushes of the ruleset, %d changes to the first table and %d refused to the second: %+v",
		flushes, tried, refused, state)
	if through != 0 {
		t.Errorf("%d of %d datagrams for the overlay address arrived while the first table was out, with the second in force", through, sent)
	}
	if !state.Installed || state.Restored == 0 || state.ToOverlay == 0 {
		t.Errorf("state = %+v, want installed, the first table put back, and the stream counted", state)
	}
	if _, is, err := read(tunName, filter.canon); err != nil || is != asInstalled || !slices.Contains(filter.canon, ownedLine) {
		t.Errorf("after all of it the filter is %v, %v, want both tables as installed", is, err)
	}

	// Changed through its own socket, which nothing else has, the second
	// table is found at the next look and put back, owner and all.
	before := state.Restored
	second := &nftables.Table{Family: nftables.TableFamilyIPv6, Name: ownedName(tunName)}
	filter.mu.Lock()
	filter.held.sock.within(begin())
	filter.held.sock.c.FlushTable(second)
	err = filter.held.sock.c.Flush()
	filter.mu.Unlock()
	if err != nil {
		t.Fatalf("emptying the second table from its own socket: %v", err)
	}
	if _, is, err := read(tunName, filter.canon); err != nil || is != ownedLost {
		t.Fatalf("with the second table emptied the filter is %v, %v, want %v", is, err, ownedLost)
	}
	filter.reconcile()
	if state := filter.State(); !state.Installed || state.Restored != before+1 || !hasOwner(t) {
		t.Fatalf("after its own socket emptied it: %+v, owner %v; want put back once, with its owner", state, hasOwner(t))
	}
	if _, ok := fromNeighbour(t, "tcp", neighbourLAN.String(), netip.AddrPortFrom(nodeOverlay, tcpOverlayPort).String(), ""); ok {
		t.Error("after the second table was put back from its own socket, the neighbour reached the overlay address")
	}

	// Closed: both gone, and the next is installed as the first was.
	if err := filter.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
	if out := listing(); out != "" {
		t.Fatalf("something is left after Close:\n%s", out)
	}
	again, err := Install(tunName, range48, t.Logf)
	if err != nil {
		t.Fatalf("Install after Close: %v", err)
	}
	if owned != hasOwner(t) {
		t.Errorf("the filter installed after Close has its second table: %v, want %v", hasOwner(t), owned)
	}
	if err := again.Close(); err != nil {
		t.Fatal(err)
	}
}

// putBackLimit is how soon the first table has to be back, on average, after
// another process removes it, where it is the whole filter: when the kernel says
// it went, and not at the next poll.
const putBackLimit = 30 * time.Millisecond

// putBackAfterEachRemoval has another process remove the first table ten times,
// a fifth of a second apart, where that table is the whole filter, and checks
// that it is put back as installed each time, within putBackLimit on average.
func putBackAfterEachRemoval(t *testing.T, filter *Filter) {
	t.Helper()
	const removals = 10
	const apart = 200 * time.Millisecond
	time.Sleep(apart)
	before := filter.State().Restored
	table := &nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName(tunName)}
	var took time.Duration
	for i := range removals {
		c, err := nftables.New()
		if err != nil {
			t.Fatal(err)
		}
		c.DelTable(table)
		if err := c.Flush(); err != nil {
			t.Fatalf("removing the first table: %v", err)
		}
		removed := time.Now()
		for {
			_, is, err := read(tunName, filter.canon)
			if err == nil && is == asInstalled {
				break
			}
			if time.Since(removed) > 5*time.Second {
				t.Fatalf("removal %d: the first table is %v, %v after 5s, want it as installed", i, is, err)
			}
		}
		took += time.Since(removed)
		time.Sleep(apart)
	}
	if state := filter.State(); state.Restored != before+removals || !state.Installed {
		t.Errorf("put back %d times and installed %v, want %d times and installed", state.Restored-before, state.Installed, removals)
	}
	if took/removals > putBackLimit {
		t.Errorf("the first table was back %v after its removal, on average, want within %v", took/removals, putBackLimit)
	}
}

// keeper starts a process that is a node as far as the kernel sees one: the
// filter and the overlay interface with its address. how is "kept" for a
// node's own order, the filter first; "late" for the interface's file opened
// first; "bare" for the interface and no filter; and the rest of what the
// probe's keeper takes.
func keeper(t *testing.T, how string) *exec.Cmd {
	t.Helper()
	cmd, _ := keeperWith(t, how)
	return cmd
}

// descriptors are the numbers a keeper holds its two files at: the overlay
// interface's as it was opened, the socket that owns the second table, and
// the interface's again as the filter keeps it. Each is -1 where there is
// none.
type descriptors struct{ tun, owner, above int }

// keeperWith is keeper, and the descriptors the process says it holds.
func keeperWith(t *testing.T, how string) (*exec.Cmd, descriptors) {
	t.Helper()
	cmd := exec.Command(os.Args[0])
	cmd.Env = append(os.Environ(), probeEnv+"=keeper - - "+how)
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	var stderr strings.Builder
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { cmd.Process.Kill(); cmd.Wait() })
	held := descriptors{-1, -1, -1}
	for lines := bufio.NewReader(out); ; {
		line, err := lines.ReadString('\n')
		if err != nil {
			cmd.Process.Kill()
			cmd.Wait()
			t.Fatalf("the node's process (%s) did not start: %q, %v\n%s", how, line, err, stderr.String())
		}
		if strings.TrimSpace(line) == "ready" {
			return cmd, held
		}
		if _, err := fmt.Sscanf(line, "descriptors %d %d %d", &held.tun, &held.owner, &held.above); err != nil {
			t.Fatalf("the node's process (%s) said %q", how, line)
		}
	}
}

// A node that is killed takes its overlay interface with it, and nothing for
// the overlay address arrives at the machine's other sockets on the way: not
// while it runs, not after, and not in the moment between, whichever of its
// socket and its interface the kernel lets go of first. The second table goes
// with the process. The first stays, until the next start or clean-up.
//
// Half the rounds open the interface's file first and half the filter's
// socket: the kernel promises no order between the two.
func TestTheFilterIsThereForAsLongAsAKilledNodesInterface(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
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

	const rounds = 20
	var sent int
	for round := range rounds {
		how := []string{"late", "kept"}[round%2]
		time.Sleep(50 * time.Millisecond)
		got.Store(0)
		node := keeper(t, how)
		if tableOwners && !hasOwner(t) && round == 0 {
			t.Log("this kernel has no table owners: the filter is its first table alone")
		}
		finish := streaming(t, 600*time.Millisecond)
		time.Sleep(200*time.Millisecond + time.Duration(round)*7*time.Millisecond)
		counted, _, is, err := inspectFilter(begin(), tunName, nil, hasOwner(t))
		if err != nil || is != asInstalled || counted[0] == 0 {
			t.Fatalf("round %d (%s): before the kill the table is %v, %v, and has refused %d", round, how, is, err, counted[0])
		}
		if err := node.Process.Signal(syscall.SIGKILL); err != nil {
			t.Fatal(err)
		}
		node.Wait()
		sent += finish()
		time.Sleep(50 * time.Millisecond)
		if n := got.Load(); n != 0 {
			t.Fatalf("round %d (%s): %d datagrams for the overlay address arrived around the node's being killed", round, how, n)
		}
		if _, err := net.InterfaceByName(tunName); err == nil {
			t.Fatalf("round %d (%s): the overlay interface outlived its process", round, how)
		}
		if is, _, err := look(begin(), tableName(tunName)); err != nil || is != asInstalled {
			t.Fatalf("round %d (%s): after the kill the first table is %v, %v, want it left as installed", round, how, is, err)
		}
		if is, _, err := look(begin(), ownedName(tunName)); err != nil || is != gone {
			t.Fatalf("round %d (%s): after the kill the second table is %v, %v, want it gone with its process", round, how, is, err)
		}
		// What is left is the next start's or clean-up's.
		if err := Remove(tunName); err != nil {
			t.Fatalf("round %d (%s): Remove: %v", round, how, err)
		}
		if out := listing(); out != "" {
			t.Fatalf("round %d (%s): something is left after Remove:\n%s", round, how, out)
		}
	}
	t.Logf("%d rounds, %d datagrams sent at the overlay address across the kills, all refused", rounds, sent)
}

// A table that lost its mark while nobody kept it is still this program's
// when the next process starts: the lock's file says a table of that name was
// written here. So the preflight passes, the installation replaces it and
// clean-up removes it, each without a hand. Where the file says nothing, a
// table of that name without the mark is somebody else's, as
// TestATableThatIsNotOursIsLeftAlone shows.
func TestATableThatLostItsMarkIsStillOursAtTheNextStart(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	setUp(t)
	wasDirs := lockDirs
	lockDirs = []string{t.TempDir()}
	t.Cleanup(func() { lockDirs = wasDirs })
	reaches := func() bool {
		_, ok := fromNeighbour(t, "tcp", neighbourLAN.String(), netip.AddrPortFrom(nodeOverlay, tcpOverlayPort).String(), "")
		return ok
	}
	table := &nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName(tunName)}

	// What a killed process leaves, with its mark then removed: `nft flush
	// table`, which empties every chain and keeps them.
	unmarked := func() {
		t.Helper()
		lock, err := hold(tunName)
		if err != nil {
			t.Fatal(err)
		}
		if _, _, err := install(&kept{lock: lock, plain: true}, tunName, range48); err != nil { // as a killed process leaves it
			t.Fatal(err)
		}
		lock.Close()
		c, _ := nftables.New()
		c.FlushTable(table)
		if err := c.Flush(); err != nil {
			t.Fatal(err)
		}
		if is, _, err := look(begin(), table.Name); err != nil || is != foreign {
			t.Fatalf("the emptied table is %v, %v, want one without its mark", is, err)
		}
		if !reaches() {
			t.Fatal("the neighbour does not reach the overlay address through an emptied table")
		}
	}

	unmarked()
	if err := Check(tunName); err != nil {
		t.Fatalf("Check over a table of ours that lost its mark: %v", err)
	}
	filter, err := Install(tunName, range48, t.Logf)
	if err != nil {
		t.Fatalf("Install over a table of ours that lost its mark: %v", err)
	}
	if state := filter.State(); !state.Installed || reaches() {
		t.Fatalf("installed over it: %+v, and the neighbour reaching the overlay address is %v", state, reaches())
	}
	if err := filter.Close(); err != nil {
		t.Fatal(err)
	}
	if out := listing(); out != "" {
		t.Fatalf("something is left after Close:\n%s", out)
	}

	unmarked()
	if err := Remove(tunName); err != nil {
		t.Fatalf("Remove of a table of ours that lost its mark: %v", err)
	}
	if out := listing(); out != "" {
		t.Fatalf("Remove left the table that lost its mark:\n%s", out)
	}

	// And once nothing of ours is left, the name is nobody's again: the same
	// table, made by somebody else, is refused and left.
	c, _ := nftables.New()
	c.AddTable(table)
	c.AddChain(&nftables.Chain{Name: chainName, Table: table})
	if err := c.Flush(); err != nil {
		t.Fatal(err)
	}
	wasPatience := startPatience
	startPatience = 0
	t.Cleanup(func() { startPatience = wasPatience })
	f, err := Install(tunName, range48, t.Logf)
	if ownersHere(t) {
		// Refused its first table, and in place with its second.
		if state := f.State(); err != nil || state.Tables != TablesOwned || !strings.Contains(state.Lacking, "not this program's") {
			t.Fatalf("Install over somebody else's table, after ours was removed: %v, %+v", err, state)
		}
	} else if !errors.Is(err, ErrUnavailable) || !strings.Contains(fmt.Sprint(err), "not this program's") {
		t.Fatalf("Install over somebody else's table, after ours was removed: %v", err)
	}
	f.Close()
	if err := Remove(tunName); err != nil {
		t.Fatal(err)
	}
	if out := listing(); !strings.Contains(out, table.Name) {
		t.Fatalf("Remove deleted somebody else's table:\n%s", out)
	}
}

// Install waits out a lock that is held for a moment, which is what a
// preflight does, and installs when it is given up. Nothing is written while
// it waits, and it says that it is waiting. A lock that is not given up is
// refused when the wait is over, and what cannot pass is refused at once.
//
// That is a kernel without table owners, which this runs as. With them the
// second table goes in without the lock, and there is nothing to wait for:
// TestTheSecondTableIsInForceWithoutTheLock.
func TestInstallWaitsForALockHeldForAMoment(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	setUp(t)
	withoutOwners(t)
	wasPatience := startPatience
	t.Cleanup(func() { startPatience = wasPatience })

	other, err := hold(tunName)
	if err != nil {
		t.Fatal(err)
	}
	var said struct {
		sync.Mutex
		lines []string
	}
	logf := func(format string, args ...any) {
		said.Lock()
		defer said.Unlock()
		said.lines = append(said.lines, fmt.Sprintf(format, args...))
	}
	var filter *Filter
	done := make(chan error, 1)
	go func() {
		var err error
		filter, err = Install(tunName, range48, logf)
		done <- err
	}()
	select {
	case err := <-done:
		t.Fatalf("Install returned while the lock was held: %v", err)
	case <-time.After(400 * time.Millisecond):
	}
	if out := listing(); out != "" {
		t.Fatalf("something was written while the lock was held:\n%s", out)
	}
	said.Lock()
	if len(said.lines) != 1 || !strings.Contains(said.lines[0], "not in place yet") || !strings.Contains(said.lines[0], "no overlay interface until then") {
		t.Errorf("while it waited it said %q, want one line saying it waits", said.lines)
	}
	said.Unlock()
	start := time.Now()
	other.Close()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Install after the lock was given up: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Install did not return within 2s of the lock being given up")
	}
	t.Logf("installed %v after the lock was given up", time.Since(start).Round(time.Millisecond))
	if state := filter.State(); !state.Installed {
		t.Fatalf("state = %+v, want installed", state)
	}

	// Held for good, by the filter above: refused when the wait is over.
	startPatience = 300 * time.Millisecond
	start = time.Now()
	if second, err := Install(tunName, range48, nil); !errors.Is(err, ErrBusy) {
		second.Close()
		t.Fatalf("a second Install: %v, want ErrBusy", err)
	}
	if waited := time.Since(start); waited < startPatience || waited > 2*time.Second {
		t.Errorf("a second Install was refused after %v, want after waiting %v", waited, startPatience)
	}
	if err := filter.Close(); err != nil {
		t.Fatal(err)
	}

	// Somebody else's table: no waiting will change it.
	startPatience = 10 * time.Second
	c, _ := nftables.New()
	theirs := &nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName(tunName)}
	c.AddTable(theirs)
	if err := c.Flush(); err != nil {
		t.Fatal(err)
	}
	start = time.Now()
	if f, err := Install(tunName, range48, nil); !errors.Is(err, ErrUnavailable) {
		f.Close()
		t.Fatalf("Install over somebody else's table: %v", err)
	}
	if waited := time.Since(start); waited > time.Second {
		t.Errorf("Install over somebody else's table took %v, want it refused at once", waited)
	}
}

// The loopback interface is the one whose index is 1. An interface of
// loopback's kind with another index is another interface: a packet whose
// destination address is in the overlay's range is dropped as it arrives on it
// and as it leaves by it.
func TestLoopbackIsTheInterfaceWithIndexOne(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	m := setUp(t)
	const other = "oiloop0"
	loop := openTUN(t, other)
	// While it is down, as the kernel requires.
	if err := unix.IoctlSetInt(int(loop.Fd()), unix.TUNSETLINK, unix.ARPHRD_LOOPBACK); err != nil {
		t.Fatalf("setting the TUN's kind to loopback: %v", err)
	}
	run(t, "ip", "link", "set", other, "up")
	if kind, err := os.ReadFile("/sys/class/net/" + other + "/type"); err != nil || strings.TrimSpace(string(kind)) != strconv.Itoa(unix.ARPHRD_LOOPBACK) {
		t.Fatalf("the TUN's kind is %q, %v, want loopback's %d", kind, err, unix.ARPHRD_LOOPBACK)
	}
	// Part of the overlay's range is sent out by it.
	elsewhere := netip.MustParseAddr("fd06:6e7:0:9::1")
	run(t, "ip", "-6", "route", "add", "fd06:6e7:0:9::/64", "dev", other)

	arriving := func(word string) bool {
		packet := udp6(netip.AddrPortFrom(neighbourLAN, 4000), netip.AddrPortFrom(nodeOverlay, udpOverlayPort), []byte(word))
		if _, err := loop.Write(packet); err != nil {
			t.Fatalf("sending into the interface: %v", err)
		}
		_, ok := heard(m.onOverlay, word, 500*time.Millisecond)
		return ok
	}
	leaving := func(word string) (error, bool) {
		conn, err := net.DialUDP("udp6", nil, net.UDPAddrFromAddrPort(netip.AddrPortFrom(elsewhere, 9)))
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		_, sendErr := conn.Write([]byte(word))
		loop.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
		for b := make([]byte, 2048); ; {
			n, err := loop.Read(b)
			if err != nil {
				return sendErr, false
			}
			if strings.Contains(string(b[:n]), word) {
				return sendErr, true
			}
		}
	}

	// The rig delivers both when no filter is written.
	if !arriving("in-before") {
		t.Fatal("the rig does not deliver a packet by the second interface of loopback's kind when no filter is written")
	}
	if err, out := leaving("out-before"); !out {
		t.Fatalf("the rig does not send a packet out by it when no filter is written (%v)", err)
	}

	filter, err := Install(tunName, range48, t.Logf)
	if err != nil {
		t.Fatalf("Install: %v", err)
	}
	defer filter.Close()
	before := filter.State()
	if arriving("in-after") {
		t.Error("a packet for the overlay address arrived by an interface that is not the loopback interface")
	}
	err, out := leaving("out-after")
	if out || !errors.Is(err, unix.EPERM) {
		t.Errorf("a packet for the overlay's range left by an interface that is not the loopback interface (%v), or its sender was not told (%v)", out, err)
	}
	if after := filter.State(); after.ToOverlay != before.ToOverlay+1 || after.Leaving != before.Leaving+1 {
		t.Errorf("counted %+v then %+v, want one more refused arriving and one more leaving", before, after)
	}
	// The machine to itself, by the loopback interface that is one, still
	// passes.
	conn, err := net.DialTimeout("tcp6", netip.AddrPortFrom(nodeOverlay, tcpOverlayPort).String(), 2*time.Second)
	if err != nil {
		t.Fatalf("the machine did not reach its own overlay address: %v", err)
	}
	conn.Close()
}
