//go:build linux

package overlayingress

import (
	"bytes"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/nftables"
	"github.com/google/nftables/binaryutil"
	"github.com/google/nftables/expr"
	"github.com/google/nftables/userdata"
	"github.com/mdlayher/netlink"
	"golang.org/x/sys/unix"
)

var overlay = netip.MustParsePrefix("fd06:6e7::/48")

func built(t *testing.T) (arriving, leaving []*nftables.Rule) {
	t.Helper()
	table := &nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName("6net0")}
	return rules(table, &nftables.Chain{Name: chainName, Table: table}, &nftables.Chain{Name: outChain, Table: table}, "6net0", overlay)
}

// verdictOf is the verdict a rule ends in.
func verdictOf(t *testing.T, r *nftables.Rule) expr.VerdictKind {
	t.Helper()
	verdict, ok := r.Exprs[len(r.Exprs)-1].(*expr.Verdict)
	if !ok {
		t.Fatalf("the rule ends in %+v, which is no verdict", r.Exprs[len(r.Exprs)-1])
	}
	return verdict.Kind
}

// What Install writes is what read expects to find: eleven rules for what
// arrives and three for what leaves, in order.
func TestTheRulesBuiltAreTheRulesExpected(t *testing.T) {
	arriving, leaving := built(t)
	counted, ok := inspect(arriving, leaving)
	if !ok || counted != (counts{}) || len(arriving) != 11 || len(leaving) != 3 {
		t.Fatalf("inspect(rules) = %v, %v, of %d and %d rules; want nothing counted, true, 11 and 3", counted, ok, len(arriving), len(leaving))
	}
}

// isICMPv6 says the expressions begin by being ICMPv6, whatever headers come
// first, and by comparing its type with 128 as op.
func isICMPv6(t *testing.T, i int, e []expr.Any, op expr.CmpOp) {
	t.Helper()
	proto, isMeta := e[0].(*expr.Meta)
	kind, isPayload := e[2].(*expr.Payload)
	if !isMeta || proto.Key != expr.MetaKeyL4PROTO || !bytes.Equal(e[1].(*expr.Cmp).Data, []byte{unix.IPPROTO_ICMPV6}) || e[1].(*expr.Cmp).Op != expr.CmpOpEq {
		t.Fatalf("rule %d does not begin by being ICMPv6: %+v", i, e[0])
	}
	if !isPayload || kind.Base != expr.PayloadBaseTransportHeader || kind.Offset != 0 || kind.Len != 1 {
		t.Fatalf("rule %d reads %+v, want the ICMPv6 type", i, e[2])
	}
	if with := e[3].(*expr.Cmp); with.Op != op || !bytes.Equal(with.Data, []byte{128}) {
		t.Fatalf("rule %d compares the type as %+v, want op %v with 128", i, with, op)
	}
}

// The two for ICMPv6 errors each begin by being one, whatever headers come
// first, and then compare an address of the packet it quotes, which begins
// eight bytes into the error.
func TestTheRulesForErrorsReadThePacketTheyQuote(t *testing.T) {
	got, _ := built(t)
	network := overlay.Addr().As16()
	for i, wantOffset := range map[int]uint32{5: 8 + 24, 6: 8 + 8} {
		isICMPv6(t, i, got[i].Exprs, expr.CmpOpLt)
		quoted := got[i].Exprs[4].(*expr.Payload)
		if quoted.Base != expr.PayloadBaseTransportHeader || quoted.Offset != wantOffset || quoted.Len != 16 {
			t.Fatalf("rule %d reads %+v, want 16 bytes at %d of the transport header", i, quoted, wantOffset)
		}
		if cmp := got[i].Exprs[6].(*expr.Cmp); !bytes.Equal(cmp.Data, network[:]) {
			t.Fatalf("rule %d compares with %x, want %x", i, cmp.Data, network)
		}
		if verdictOf(t, got[i]) != expr.VerdictDrop {
			t.Fatalf("rule %d does not end in drop", i)
		}
	}

	// And before either, a fragment that is not the first leaves: it has no
	// transport header to be read.
	later := got[4].Exprs
	offset, ok := later[0].(*expr.Exthdr)
	if !ok || offset.Type != unix.IPPROTO_FRAGMENT || offset.Offset != 2 || offset.Len != 2 || offset.Flags != 0 {
		t.Fatalf("rule 4 reads %+v, want the fragment header's offset field", later[0])
	}
	if mask := later[1].(*expr.Bitwise).Mask; !bytes.Equal(mask, []byte{0xff, 0xf8}) {
		t.Fatalf("rule 4 masks with %x, want the thirteen bits of the offset", mask)
	}
	if cmp := later[2].(*expr.Cmp); cmp.Op != expr.CmpOpNeq || !bytes.Equal(cmp.Data, []byte{0, 0}) {
		t.Fatalf("rule 4 compares %+v, want not zero", cmp)
	}
	if verdictOf(t, got[4]) != expr.VerdictReturn {
		t.Fatal("rule 4 does not end in return")
	}
}

// The last four judge a first fragment without reading what it quotes. Three
// let through what is known not to be an ICMPv6 error: a packet with no
// fragment header, one whose transport is something else, and ICMPv6 that
// asks or tells and is no error. The fourth drops what is left, and asks
// nothing first, so a fragment that ends before its transport can be told is
// among what it drops.
func TestAFirstFragmentPassesWhereItIsKnownToBeNoError(t *testing.T) {
	got, _ := built(t)

	whole := got[7].Exprs
	header, ok := whole[0].(*expr.Exthdr)
	if !ok || header.Type != unix.IPPROTO_FRAGMENT || header.Flags != unix.NFT_EXTHDR_F_PRESENT {
		t.Fatalf("rule 7 asks %+v, want whether there is a fragment header", whole[0])
	}
	if cmp := whole[1].(*expr.Cmp); cmp.Op != expr.CmpOpEq || !bytes.Equal(cmp.Data, []byte{0}) {
		t.Fatalf("rule 7 compares %+v, want there being none", cmp)
	}

	other := got[8].Exprs
	if proto, ok := other[0].(*expr.Meta); !ok || proto.Key != expr.MetaKeyL4PROTO {
		t.Fatalf("rule 8 reads %+v, want the transport protocol", other[0])
	}
	if cmp := other[1].(*expr.Cmp); cmp.Op != expr.CmpOpNeq || !bytes.Equal(cmp.Data, []byte{unix.IPPROTO_ICMPV6}) {
		t.Fatalf("rule 8 compares %+v, want not ICMPv6", cmp)
	}

	isICMPv6(t, 9, got[9].Exprs, expr.CmpOpGte)

	for i := 7; i <= 9; i++ {
		if verdictOf(t, got[i]) != expr.VerdictReturn {
			t.Fatalf("rule %d does not end in return", i)
		}
	}
	last := got[10].Exprs
	if _, counts := last[0].(*expr.Counter); len(last) != 2 || !counts || verdictOf(t, got[10]) != expr.VerdictDrop {
		t.Fatalf("the last rule is %+v, want only a counter and drop", last)
	}
}

// What leaves is let out to this machine itself and by the overlay
// interface, by returning; the rest of what is for the overlay's range is
// counted and dropped.
func TestWhatLeavesForTheOverlayLeavesByTheOverlayInterface(t *testing.T) {
	_, got := built(t)

	loopback := got[0].Exprs
	if key := loopback[0].(*expr.Meta).Key; key != expr.MetaKeyOIF {
		t.Fatalf("the first rule reads %v, want the interface the packet leaves by", key)
	}
	if index := loopback[1].(*expr.Cmp).Data; !bytes.Equal(index, binaryutil.NativeEndian.PutUint32(1)) {
		t.Fatalf("the first rule compares it with %v, want the loopback interface's index, 1", index)
	}
	name := got[1].Exprs
	if key := name[0].(*expr.Meta).Key; key != expr.MetaKeyOIFNAME {
		t.Fatalf("the second rule reads %v, want the name of the interface the packet leaves by", key)
	}
	if want := append([]byte("6net0"), make([]byte, 11)...); !bytes.Equal(name[1].(*expr.Cmp).Data, want) {
		t.Fatalf("the interface is compared with %q, want the name zero-filled to 16 bytes", name[1].(*expr.Cmp).Data)
	}
	for i := range 2 {
		if verdictOf(t, got[i]) != expr.VerdictReturn {
			t.Fatalf("rule %d does not end in return", i)
		}
	}
	to, ok := got[2].Exprs[0].(*expr.Payload)
	if !ok || to.Base != expr.PayloadBaseNetworkHeader || to.Offset != 24 || to.Len != 16 {
		t.Fatalf("the third rule reads %+v, want the destination", got[2].Exprs[0])
	}
	network := overlay.Addr().As16()
	if cmp := got[2].Exprs[2].(*expr.Cmp); !bytes.Equal(cmp.Data, network[:]) {
		t.Fatalf("the third rule compares with %x, want %x", cmp.Data, network)
	}
	if verdictOf(t, got[2]) != expr.VerdictDrop {
		t.Fatal("the third rule does not end in drop")
	}
}

// The two that drop compare the destination and then the source, each with
// the range's mask, and the two before them let loopback and the overlay
// interface through by returning, not by accepting for every later table.
func TestTheRulesMatchTheRangeOnEitherEnd(t *testing.T) {
	got, _ := built(t)

	for i, wantOffset := range map[int]uint32{2: 24, 3: 8} {
		payload, ok := got[i].Exprs[0].(*expr.Payload)
		if !ok || payload.Offset != wantOffset || payload.Len != 16 || payload.Base != expr.PayloadBaseNetworkHeader {
			t.Fatalf("rule %d reads %+v, want 16 bytes at %d of the network header", i, got[i].Exprs[0], wantOffset)
		}
		mask := got[i].Exprs[1].(*expr.Bitwise).Mask
		if want := append(bytes.Repeat([]byte{0xff}, 6), make([]byte, 10)...); !bytes.Equal(mask, want) {
			t.Fatalf("rule %d masks with %x, want %x", i, mask, want)
		}
		network := overlay.Addr().As16()
		if cmp := got[i].Exprs[2].(*expr.Cmp); !bytes.Equal(cmp.Data, network[:]) {
			t.Fatalf("rule %d compares with %x, want %x", i, cmp.Data, network)
		}
	}
	for i := range 2 {
		verdict := got[i].Exprs[len(got[i].Exprs)-1].(*expr.Verdict)
		if verdict.Kind != expr.VerdictReturn {
			t.Fatalf("rule %d ends in %v, want return", i, verdict.Kind)
		}
	}
	name := got[1].Exprs[1].(*expr.Cmp).Data
	if want := append([]byte("6net0"), make([]byte, 11)...); !bytes.Equal(name, want) {
		t.Fatalf("the interface is compared with %q, want the name zero-filled to 16 bytes", name)
	}
}

// A range that does not end on a byte is masked to its bits.
func TestTheMaskFollowsTheRangesLength(t *testing.T) {
	table := &nftables.Table{Family: nftables.TableFamilyIPv6, Name: "t"}
	got, _ := rules(table, &nftables.Chain{Name: chainName, Table: table}, &nftables.Chain{Name: outChain, Table: table}, "x0", netip.MustParsePrefix("fd00::/7"))
	mask := got[2].Exprs[1].(*expr.Bitwise).Mask
	if want := append([]byte{0xfe}, make([]byte, 15)...); !bytes.Equal(mask, want) {
		t.Fatalf("mask = %x, want %x", mask, want)
	}
}

func TestTheCountersAreReadFromTheRulesThatDrop(t *testing.T) {
	arriving, leaving := built(t)
	count := func(r *nftables.Rule, packets uint64) {
		for _, e := range r.Exprs {
			if counter, ok := e.(*expr.Counter); ok {
				counter.Packets = packets
			}
		}
	}
	for i, packets := range map[int]uint64{2: 7, 3: 3, 5: 1, 6: 2, 10: 4} {
		count(arriving[i], packets)
	}
	count(leaving[2], 9)
	if counted, ok := inspect(arriving, leaving); !ok || counted != (counts{7, 3, 7, 9}) {
		t.Fatalf("inspect = %v, %v, want 7, 3, 7 and 9, true", counted, ok)
	}
}

// Anything but the rules as written, in either chain, is a filter to put
// back.
func TestChangedRulesAreNotOurs(t *testing.T) {
	changed := map[string]func([]*nftables.Rule) []*nftables.Rule{
		"one removed":  func(r []*nftables.Rule) []*nftables.Rule { return r[:len(r)-1] },
		"none":         func([]*nftables.Rule) []*nftables.Rule { return nil },
		"out of order": func(r []*nftables.Rule) []*nftables.Rule { r[1], r[2] = r[2], r[1]; return r },
		"one added":    func(r []*nftables.Rule) []*nftables.Rule { return append([]*nftables.Rule{{}}, r...) },
		"comment gone": func(r []*nftables.Rule) []*nftables.Rule { r[2].UserData = nil; return r },
		"drop accepted": func(r []*nftables.Rule) []*nftables.Rule {
			r[2].Exprs[len(r[2].Exprs)-1] = &expr.Verdict{Kind: expr.VerdictAccept}
			return r
		},
		"emptied": func(r []*nftables.Rule) []*nftables.Rule { r[0].Exprs = nil; return r },
	}
	for name, change := range changed {
		t.Run(name, func(t *testing.T) {
			arriving, leaving := built(t)
			if _, ok := inspect(change(arriving), leaving); ok {
				t.Fatal("inspect accepted rules for what arrives that are not the ones installed")
			}
			arriving, leaving = built(t)
			if _, ok := inspect(arriving, change(leaving)); ok {
				t.Fatal("inspect accepted rules for what leaves that are not the ones installed")
			}
		})
	}
}

// A rule's shape is everything it does and nothing it has counted. One that
// keeps its comment and its verdict and matches something else has another
// shape, which is how a rule swapped for one that matches nothing is found.
func TestARulesShapeIsWhatItDoesAndNotWhatItHasCounted(t *testing.T) {
	arriving, leaving := built(t)
	canon := append(shapesOf(chainName, arriving), shapesOf(outChain, leaving)...)
	if len(canon) != 14 {
		t.Fatalf("%d shapes, want one for each of 14 rules", len(canon))
	}

	counted, _ := built(t)
	for _, e := range counted[2].Exprs {
		if counter, ok := e.(*expr.Counter); ok {
			counter.Packets, counter.Bytes = 12, 3400
		}
	}
	if got := shapesOf(chainName, counted); !slices.Equal(got, canon[:11]) {
		t.Fatal("a rule that has counted has another shape than one that has not")
	}

	// The same comment, the same counter and the same verdict, on a range
	// nothing is sent to.
	swapped, _ := built(t)
	swapped[2].Exprs[2] = &expr.Cmp{Op: expr.CmpOpEq, Register: 1, Data: make([]byte, 16)}
	if _, ok := inspect(swapped, leaving); !ok {
		t.Fatal("the swapped rule was told from ours by its comment or verdict, which this test means to keep")
	}
	got := shapesOf(chainName, swapped)
	if slices.Equal(got, canon[:11]) {
		t.Fatal("a rule that matches something else has the shape of ours")
	}
	for i := range got {
		if (got[i] != canon[i]) != (i == 2) {
			t.Fatalf("rule %d: changed is %v, and only rule 2 was", i, got[i] != canon[i])
		}
	}
	// And the same rule in the other chain is not the same rule.
	if shapesOf(outChain, leaving[2:])[0] == shapesOf(chainName, leaving[2:])[0] {
		t.Fatal("a rule's shape does not say which chain it is in")
	}
}

// Refused before the kernel is asked anything.
func TestInstallRefusesWhatIsNotAnInterfaceOrAnIPv6Range(t *testing.T) {
	for _, c := range []struct {
		tun     string
		overlay netip.Prefix
	}{
		{"", overlay},
		{"a-name-too-long-for-an-interface", overlay},
		{"6net0", netip.Prefix{}},
		{"6net0", netip.MustParsePrefix("100.64.0.0/10")},
		{"6net0", netip.MustParsePrefix("::ffff:100.64.0.0/106")},
	} {
		if f, err := Install(c.tun, c.overlay, nil); err == nil {
			f.Close()
			t.Errorf("Install(%q, %s) succeeded", c.tun, c.overlay)
		}
	}
}

// A process that may not change the kernel's tables has no filter, and is
// told so in the way its caller acts on.
func TestInstallWithoutTheRightToIsUnavailable(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root may be allowed to; the root test installs it")
	}
	f, err := Install("oitest0", overlay, nil)
	if err == nil {
		f.Close()
		t.Skip("this user may change the kernel's tables")
	}
	if !errors.Is(err, ErrUnavailable) {
		t.Fatalf("Install without the right to: %v, which is not ErrUnavailable", err)
	}
	if f != nil {
		t.Fatal("Install failed and returned a filter")
	}
	// And asked without installing, which is refused for the same want.
	if err := Check("oitest0"); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("Check without the right to: %v, which is not ErrUnavailable", err)
	} else {
		t.Log(err)
	}
	t.Log(err)
}

func TestANilFilterIsNoFilter(t *testing.T) {
	var f *Filter
	if got := f.State(); got != (State{}) {
		t.Fatalf("State = %+v, want zero", got)
	}
	if err := f.Close(); err != nil {
		t.Fatalf("Close = %v", err)
	}
}

// kernelSays stands in the kernel's answers to reconcile, one per call.
type kernelSays struct {
	to, from, about, leaving uint64
	is                       found
	err                      error
	install                  error // what putting the rules back answers, when it is tried
	// inForce is how many of the filter's tables are in force when putting
	// the rules back was refused, and inForceErr the kernel not saying.
	inForce    int
	inForceErr error
}

// reconciled runs reconcile once for each answer, and returns the filter with
// what it logged and what it told its watcher.
func reconciled(t *testing.T, answers ...kernelSays) (*Filter, *[]string, *[]State) {
	t.Helper()
	wasRead, wasInstall, wasInForce := readTable, installTable, tablesInForce
	t.Cleanup(func() { readTable, installTable, tablesInForce = wasRead, wasInstall, wasInForce })

	var now kernelSays
	tablesInForce = func(string, []string) (int, error) { return now.inForce, now.inForceErr }
	readTable = func(string, []string) (counts, found, error) {
		return counts{now.to, now.from, now.about, now.leaving}, now.is, now.err
	}
	installTable = func(*kept, string, netip.Prefix) ([]string, error, error) {
		return []string{"as written"}, nil, now.install
	}

	logged, told := &[]string{}, &[]State{}
	f := &Filter{
		tun: "6net0", overlay: overlay, done: make(chan struct{}),
		logf: func(format string, args ...any) { *logged = append(*logged, fmt.Sprintf(format, args...)) },
		// Installed, as Install leaves it.
		held: &kept{}, wasIn: true,
	}
	f.Watch(func(s State) { *told = append(*told, s) })
	for _, now = range answers {
		f.reconcile()
	}
	return f, logged, told
}

// The total is what the rules in the kernel have counted plus what the rules
// before them had: carried over once, when they are replaced, and not when
// the kernel merely failed to say.
func TestDropsAreCountedOnceAcrossReplacementsAndReadErrors(t *testing.T) {
	unreadable := errors.New("netlink receive: no buffer space available")
	f, _, _ := reconciled(t,
		kernelSays{to: 5, from: 1},
		kernelSays{err: unreadable},
		kernelSays{err: unreadable},
		kernelSays{to: 6, from: 1},
	)
	if got := f.stateLocked(""); got.ToOverlay != 6 || got.FromOverlay != 1 || got.Restored != 0 {
		t.Fatalf("after two failed reads and a good one: %+v, want 6 and 1, never put back", got)
	}

	f, _, _ = reconciled(t,
		kernelSays{to: 5, from: 1, about: 3, leaving: 2},
		kernelSays{is: gone, install: errors.New("no")},
		kernelSays{is: gone, install: errors.New("no")},
		kernelSays{is: gone},
		kernelSays{to: 2},
		kernelSays{is: changed},
		kernelSays{to: 1, from: 1, about: 1, leaving: 4},
	)
	if got := f.stateLocked(""); got.ToOverlay != 8 || got.FromOverlay != 2 || got.AboutOverlay != 4 || got.Leaving != 6 || got.Restored != 2 {
		t.Fatalf("after two replacements: %+v, want 8, 2, 4 and 6, put back twice", got)
	}
}

// Every change in the filter's state is logged and told to the watcher, once:
// missing and not put back, in place again, put back, unreadable, and a table
// that lost its mark, which is the filter's own while the filter holds the
// lock and is put back like any other.
func TestEachChangeInTheFiltersStateIsSaidOnce(t *testing.T) {
	refused := errors.New("operation not permitted")
	_, logged, told := reconciled(t,
		kernelSays{to: 1},                        // nothing to say
		kernelSays{is: gone, install: refused},   // 1: not in place
		kernelSays{is: gone, install: refused},   // the same: said once
		kernelSays{is: gone},                     // 2: put back
		kernelSays{to: 1},                        // nothing to say
		kernelSays{err: errors.New("no answer")}, // 3: cannot be read
		kernelSays{to: 1},                        // 4: in place again
		kernelSays{is: foreign},                  // 5: put back
		kernelSays{to: 1},                        // nothing to say
	)
	want := []struct {
		installed bool
		says      string
	}{
		{false, "WARNING: the overlay ingress filter is not in place: its table is gone, and it could not be put back: operation not permitted"},
		{true, "the overlay ingress filter was put back: its table is gone"},
		{false, "WARNING: the overlay ingress filter is not in place: its rules cannot be read: no answer"},
		{true, "in place again"},
		{true, "the overlay ingress filter was put back: the table of its name has lost its mark"},
	}
	if len(*logged) != len(want) || len(*told) != len(want) {
		t.Fatalf("logged %d lines and told the watcher %d times, want %d of each:\n%s", len(*logged), len(*told), len(want), strings.Join(*logged, "\n"))
	}
	for i, w := range want {
		if !strings.Contains((*logged)[i], w.says) {
			t.Errorf("line %d = %q, want it to say %q", i, (*logged)[i], w.says)
		}
		if (*told)[i].Installed != w.installed {
			t.Errorf("state %d = %+v, want installed %v", i, (*told)[i], w.installed)
		}
	}
	if last := (*told)[len(*told)-1]; last.Restored != 2 || last.ToOverlay != 2 {
		t.Errorf("last state = %+v, want put back twice and 2 counted", last)
	}
}

// A filter is lost, which is what stops a node that runs only behind it, when
// it is known to be out and not coming back by itself: no table of it in
// force and none put back, or the kernel not saying for three checks running.
// Not for one check the kernel did not answer, nor two; not for a table that
// could not be put back while the other is in force. The watcher is told when
// that changes, though what is wrong with the filter reads the same.
func TestAFilterIsLostOnlyWhenNoTableIsInForceOrTheKernelWillNotSay(t *testing.T) {
	unread := kernelSays{err: errors.New("netlink receive: no buffer space available")}
	refused := errors.New("operation not permitted")
	lost := func(states []State) (said []bool) {
		for _, s := range states {
			said = append(said, s.Lost)
		}
		return said
	}

	// Unanswered once and twice: out of place, and not lost. A third time:
	// lost. In place again: neither.
	f, logged, told := reconciled(t, kernelSays{to: 1}, unread)
	if got := f.stateLocked(f.health); got.Installed || got.Lost || !strings.Contains(got.Reason, "cannot be read") {
		t.Fatalf("after one unanswered check: %+v, want out of place and not lost", got)
	}
	f, logged, told = reconciled(t, kernelSays{to: 1}, unread, unread)
	if got := f.stateLocked(f.health); got.Installed || got.Lost {
		t.Fatalf("after two unanswered checks: %+v, want out of place and not lost", got)
	}
	f, logged, told = reconciled(t, kernelSays{to: 1}, unread, unread, unread, unread, kernelSays{to: 2})
	if want := []bool{false, true, false}; !slices.Equal(lost(*told), want) {
		t.Fatalf("the watcher was told lost %v, want %v: out of place, then lost at the third check, then in place:\n%+v", lost(*told), want, *told)
	}
	if (*told)[1].Reason != (*told)[0].Reason || (*told)[1].Installed || !(*told)[2].Installed {
		t.Errorf("told %+v, want the same reason when it is lost, and installed after", *told)
	}
	// What is wrong was said once, and that it is in place again once.
	if len(*logged) != 2 || !strings.Contains((*logged)[0], "its rules cannot be read") || !strings.Contains((*logged)[1], "in place again") {
		t.Errorf("logged %q", *logged)
	}
	if got := f.stateLocked(f.health); !got.Installed || got.Lost || f.unread != 0 {
		t.Fatalf("in place again: %+v with %d unread, want neither lost nor counting", got, f.unread)
	}

	// The count is of checks in a row: an answer between them starts it again.
	f, _, _ = reconciled(t, unread, unread, kernelSays{to: 1}, unread, unread)
	if got := f.stateLocked(f.health); got.Lost {
		t.Fatalf("two unanswered checks, an answer, and two more: %+v, want not lost", got)
	}

	// Gone and not put back, with no table in force: lost at once.
	f, _, told = reconciled(t, kernelSays{to: 1}, kernelSays{is: gone, install: refused})
	if got := f.stateLocked(f.health); got.Installed || !got.Lost || len(*told) != 1 || !(*told)[0].Lost {
		t.Fatalf("gone, not put back, and no table in force: %+v, told %+v; want lost, and the watcher told so", got, *told)
	}
	// The same with the other table in force, which no other process can
	// touch: out of place as far as it says, and not lost.
	f, _, told = reconciled(t, kernelSays{to: 1}, kernelSays{is: gone, install: refused, inForce: 1})
	if got := f.stateLocked(f.health); got.Installed || got.Lost || len(*told) != 1 || (*told)[0].Lost {
		t.Fatalf("gone, not put back, and one table in force: %+v, told %+v; want not lost", got, *told)
	}
	// And where the kernel will not say how many are in force, it is the
	// third such check that loses it.
	blind := kernelSays{is: gone, install: refused, inForceErr: errors.New("no answer")}
	f, _, told = reconciled(t, kernelSays{to: 1}, blind, blind)
	if got := f.stateLocked(f.health); got.Lost {
		t.Fatalf("not put back and the kernel not saying, twice: %+v, want not lost", got)
	}
	f, _, told = reconciled(t, kernelSays{to: 1}, blind, blind, blind)
	if got := f.stateLocked(f.health); !got.Lost || !slices.Equal(lost(*told), []bool{false, true}) {
		t.Fatalf("not put back and the kernel not saying, three times: %+v, told lost %v; want lost at the third", got, lost(*told))
	}
	// Lost, then one table found in force: no longer lost, and said.
	f, _, told = reconciled(t, kernelSays{to: 1}, kernelSays{is: gone, install: refused}, kernelSays{is: gone, install: refused, inForce: 1})
	if got := f.stateLocked(f.health); got.Lost || !slices.Equal(lost(*told), []bool{true, false}) {
		t.Fatalf("lost, then a table in force: %+v, told lost %v", got, lost(*told))
	}

	// What State reads at an instant is not what loses a filter: a table
	// found gone for the moment a removal takes is not lost until the check
	// that follows could not put it back.
	wasRead := readTable
	t.Cleanup(func() { readTable = wasRead })
	f, _, _ = reconciled(t, kernelSays{to: 1})
	readTable = func(string, []string) (counts, found, error) { return counts{}, gone, nil }
	if got := f.State(); got.Installed || got.Lost || got.Reason != gone.String() {
		t.Fatalf("read while its table is gone: %+v, want out of place and not lost", got)
	}
}

// A closed filter reconciles nothing.
func TestAClosedFilterIsNotPutBack(t *testing.T) {
	f, logged, told := reconciled(t)
	close(f.done)
	readTable = func(string, []string) (counts, found, error) { return counts{}, gone, nil }
	f.reconcile()
	if len(*logged)+len(*told) != 0 {
		t.Fatalf("a closed filter logged %q and told %v", *logged, *told)
	}
}

// What was read back when the rules were written is what they are compared
// with afterwards, and what is read back when they are put back replaces it.
func TestTheRulesAreComparedWithWhatWasReadBackWhenTheyWereWritten(t *testing.T) {
	f, _, _ := reconciled(t)
	f.canon = []string{"first"}
	var asked [][]string
	readTable = func(_ string, canon []string) (counts, found, error) {
		asked = append(asked, canon)
		if len(asked) == 2 {
			return counts{}, changed, nil
		}
		return counts{}, asInstalled, nil
	}
	installTable = func(*kept, string, netip.Prefix) ([]string, error, error) { return []string{"second"}, nil, nil }
	for range 3 {
		f.reconcile()
	}
	if want := [][]string{{"first"}, {"first"}, {"second"}}; !slices.EqualFunc(asked, want, slices.Equal[[]string]) {
		t.Fatalf("the rules were compared with %v, want %v", asked, want)
	}
}

// A filter that could not be installed when its node started is tried again,
// as Install would try it, until it is in place: under the lock, after what
// an interrupted preflight left, and holding nothing while it is not. Each
// new reason is said once, and so is its being in place, which is not said
// to be "again".
func TestAFilterThatCouldNotBeInstalledIsTriedUntilItIs(t *testing.T) {
	wasHold, wasRemove, wasInstall, wasRead, wasEvery := holdLock, removeTable, installTable, readTable, retryEvery
	t.Cleanup(func() {
		holdLock, removeTable, installTable, readTable, retryEvery = wasHold, wasRemove, wasInstall, wasRead, wasEvery
	})

	var mu sync.Mutex
	var did, logged []string
	var told []State
	attempt := 0
	note := func(what string) {
		mu.Lock()
		defer mu.Unlock()
		did = append(did, what)
	}
	lock, err := os.CreateTemp(t.TempDir(), "lock")
	if err != nil {
		t.Fatal(err)
	}
	begun := make(chan struct{})
	holdLock = func(string) (*os.File, error) {
		<-begun
		mu.Lock()
		defer mu.Unlock()
		attempt++
		switch attempt {
		case 1, 2:
			return nil, ErrBusy
		case 3:
			did = append(did, "lock")
			return os.Open(lock.Name()) // closed when the installation fails
		}
		did = append(did, "lock")
		return lock, nil
	}
	removeTable = func(_ *kept, name string) error { note("remove " + name); return nil }
	installTable = func(held *kept, _ string, _ netip.Prefix) ([]string, error, error) {
		if held.barred != nil {
			// Without the lock, on a kernel that has no table owners.
			return nil, nil, held.barred
		}
		mu.Lock()
		defer mu.Unlock()
		did = append(did, "install")
		if attempt == 3 {
			return nil, nil, errNoAnswer
		}
		return []string{"as written"}, nil, nil
	}
	readTable = func(_ string, canon []string) (counts, found, error) {
		if !slices.Equal(canon, []string{"as written"}) {
			return counts{}, changed, nil
		}
		return counts{0, 0, 0, 5}, asInstalled, nil
	}
	retryEvery = 5 * time.Millisecond

	why := fmt.Errorf("%w: %w", ErrUnavailable, errNoAnswer)
	f := Retry("6net0", overlay, func(format string, args ...any) {
		mu.Lock()
		defer mu.Unlock()
		logged = append(logged, fmt.Sprintf(format, args...))
	}, why)
	f.Watch(func(s State) {
		mu.Lock()
		defer mu.Unlock()
		told = append(told, s)
	})
	// Never installed is lost: there is no table of it at all.
	if got := f.State(); got.Installed || got.Reason != errNoAnswer.Error() || !got.Lost {
		t.Fatalf("before it is installed: %+v, want not installed for %q, and lost", got, errNoAnswer)
	}
	close(begun)

	deadline := time.Now().Add(5 * time.Second)
	for !f.State().Installed {
		if time.Now().After(deadline) {
			t.Fatalf("never installed; logged %q", logged)
		}
		time.Sleep(time.Millisecond)
	}
	if got := f.State(); got.Leaving != 5 || got.Restored != 0 || got.Lost {
		t.Fatalf("installed: %+v, want what the rules counted, nothing put back, and not lost", got)
	}
	if err := f.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}

	mu.Lock()
	defer mu.Unlock()
	if want := []string{
		"lock", "remove " + probeName("6net0"), "install", // refused by the kernel
		"lock", "remove " + probeName("6net0"), "install", // in place
		"remove " + tableName("6net0"), // Close
	}; !slices.Equal(did, want) {
		t.Errorf("did %q, want %q", did, want)
	}
	wantLogged := []string{
		"WARNING: the overlay ingress filter is not in place: " + ErrBusy.Error(),
		"WARNING: the overlay ingress filter is not in place: " + errNoAnswer.Error(),
		"the overlay ingress filter is in place",
	}
	if !slices.Equal(logged, wantLogged) {
		t.Errorf("logged %q, want %q", logged, wantLogged)
	}
	if len(told) != 3 || told[0].Installed || told[1].Installed || !told[2].Installed {
		t.Errorf("told the watcher %+v, want twice that it is not installed and once that it is", told)
	}
	if _, err := lock.Write(nil); !errors.Is(err, os.ErrClosed) {
		t.Errorf("the lock was not let go when the filter closed: %v", err)
	}
}

// One that never was installed holds no lock and has no table: closing it
// removes nothing.
func TestClosingAFilterThatWasNeverInstalledRemovesNothing(t *testing.T) {
	wasHold, wasRemove, wasInstall, wasEvery := holdLock, removeTable, installTable, retryEvery
	t.Cleanup(func() { holdLock, removeTable, installTable, retryEvery = wasHold, wasRemove, wasInstall, wasEvery })
	holdLock = func(string) (*os.File, error) { return nil, ErrBusy }
	removeTable = func(_ *kept, name string) error { t.Errorf("removed %s", name); return nil }
	// Without the lock, on a kernel that has no table owners.
	installTable = func(held *kept, _ string, _ netip.Prefix) ([]string, error, error) { return nil, nil, held.barred }
	retryEvery = time.Millisecond

	f := Retry("6net0", overlay, nil, nil)
	time.Sleep(20 * time.Millisecond)
	if err := f.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
	if got := f.State(); got.Installed || got.Reason != ErrBusy.Error() {
		t.Fatalf("after closing: %+v, want not installed, the lock being held", got)
	}
}

// A socket opened for an exchange stops waiting at the exchange's deadline,
// and that is named as the kernel not answering. This one is a real socket to
// the kernel's netfilter, which is sent nothing and so has nothing to say. The
// next exchange has a socket and a deadline of its own.
func TestASocketOpenedForAnExchangeGivesUpAtItsDeadline(t *testing.T) {
	was := kernelTimeout
	kernelTimeout = 150 * time.Millisecond
	t.Cleanup(func() { kernelTimeout = was })

	for i := range 2 {
		x := begin()
		socket, err := netlink.Dial(unix.NETLINK_NETFILTER, nil)
		if err != nil {
			t.Skipf("no netlink socket for netfilter here: %v", err)
		}
		if err := x.deadline(socket); err != nil {
			t.Fatalf("setting the deadline: %v", err)
		}
		start := time.Now()
		_, err = socket.Receive()
		took := time.Since(start)
		socket.Close()
		if err == nil || !errors.Is(x.answered(err), errNoAnswer) {
			t.Fatalf("exchange %d: a wait for a kernel that says nothing ended with %v, want errNoAnswer", i, err)
		}
		if took < kernelTimeout/2 || took > 10*kernelTimeout {
			t.Fatalf("exchange %d: given up on after %v, want about %v", i, took, kernelTimeout)
		}
		t.Logf("exchange %d: %v, after %v", i, x.answered(err), took.Round(time.Millisecond))
	}
}

// An error is the kernel not answering only when the deadline ended the
// exchange: by its own word, or by the time, for the errors the library
// passes on as text.
func TestOnlyADeadlineIsNoAnswer(t *testing.T) {
	refused := errors.New("refused")
	x := exchange{until: time.Now().Add(time.Hour)}
	if got := x.answered(refused); got != refused {
		t.Fatalf("an error before the deadline came back as %v", got)
	}
	if got := x.answered(nil); got != nil {
		t.Fatalf("no error came back as %v", got)
	}
	if got := x.answered(fmt.Errorf("receive: %w", os.ErrDeadlineExceeded)); !errors.Is(got, errNoAnswer) {
		t.Fatalf("a deadline's own error came back as %v", got)
	}
	x = exchange{until: time.Now().Add(-time.Millisecond)}
	if got := x.answered(errors.New("receiveAckAware: netlink receive: i/o timeout")); !errors.Is(got, errNoAnswer) {
		t.Fatalf("an error after the deadline came back as %v", got)
	}
}

// Whether the table is installed is what the kernel is found to hold, and
// not what it said, or did not say, when it was written.
func TestWhatTheKernelHoldsDecidesWhetherItIsInstalled(t *testing.T) {
	unread := errors.New("unread")
	for name, c := range map[string]struct {
		wrote error
		is    found
		read  error
		want  error
	}{
		"written and there":                     {nil, asInstalled, nil, nil},
		"no acknowledgement, and there":         {errNoAnswer, asInstalled, nil, nil},
		"no acknowledgement, and not there":     {errNoAnswer, gone, nil, errNoAnswer},
		"no acknowledgement, and unreadable":    {errNoAnswer, gone, unread, errNoAnswer},
		"acknowledged, and unreadable":          {nil, gone, unread, unread},
		"refused, and somebody else's is there": {errForeign("t"), foreign, nil, nil},
	} {
		got := installed(c.wrote, c.is, c.read)
		switch {
		case name == "refused, and somebody else's is there":
			if got == nil || !strings.Contains(got.Error(), "not this program's") {
				t.Errorf("%s: %v, want the refusal", name, got)
			}
		case !errors.Is(got, c.want) || (c.want == nil) != (got == nil):
			t.Errorf("%s: %v, want %v", name, got, c.want)
		}
	}
	if got := installed(nil, changed, nil); got == nil || !strings.Contains(got.Error(), "does not hold them as written") {
		t.Errorf("acknowledged, and something else is there: %v", got)
	}
}

// A kernel that says it has no nf_tables is told from one that will not say,
// or did not answer: only the first has certainly no table of ours.
func TestAKernelWithoutTablesIsToldFromOneThatWillNotSay(t *testing.T) {
	said := func(errno unix.Errno) error {
		return fmt.Errorf("listing: %w", &netlink.OpError{Op: "receive", Err: errno})
	}
	for _, errno := range []unix.Errno{unix.EINVAL, unix.EOPNOTSUPP, unix.EPROTONOSUPPORT, unix.EAFNOSUPPORT} {
		if !lacksTables(said(errno)) {
			t.Errorf("%v is not taken for a kernel without nf_tables", errno)
		}
	}
	for _, err := range []error{said(unix.EPERM), said(unix.EACCES), said(unix.ENOBUFS), said(unix.EINTR), os.ErrDeadlineExceeded, errNoAnswer} {
		if lacksTables(err) {
			t.Errorf("%v is taken for a kernel without nf_tables", err)
		}
	}
}

// Where the lock cannot be taken, the preflight and the installation refuse
// alike, and clean-up does not say it cleaned up. Here the lock's directory
// refuses this user; the root test does the same with a read-only one.
func TestWithoutTheLockNothingIsInstalledCheckedOrRemoved(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root writes where it likes; the root test mounts the directory read-only")
	}
	dir := t.TempDir()
	if err := os.Chmod(dir, 0o500); err != nil {
		t.Fatal(err)
	}
	was := lockDirs
	lockDirs = []string{dir}
	t.Cleanup(func() { lockDirs = was })

	check := Check("oitest0")
	f, install := Install("oitest0", overlay, nil)
	f.Close()
	for what, err := range map[string]error{"Check": check, "Install": install} {
		if !errors.Is(err, ErrUnavailable) || !strings.Contains(err.Error(), "no lock for the filter") {
			t.Errorf("%s without the lock: %v, want ErrUnavailable for want of the lock", what, err)
		}
	}
	// This user may not ask the kernel what it holds either, so whether there
	// is something to remove is not known, and that is an error.
	if err := Remove("oitest0"); err == nil || errors.Is(err, ErrBusy) {
		if _, lookErr := leftover("oitest0"); lookErr != nil {
			t.Errorf("Remove without the lock, where the kernel will not say what it holds: %v", err)
		}
	} else {
		t.Log(err)
	}
}

// The filter's lock is free once it is let go, also while this program starts a command,
// which has the lock's file open until it runs: where the filter is released, and where a
// leftover could not be removed.
func TestTheFiltersLockLetGoIsFreeWhileACommandIsStarted(t *testing.T) {
	wasDirs, wasHold, wasRemove := lockDirs, holdLock, removeTable
	t.Cleanup(func() { lockDirs, holdLock, removeTable = wasDirs, wasHold, wasRemove })
	lockDirs = []string{t.TempDir()}
	holdLock = func(tun string) (*os.File, error) {
		lock, err := hold(tun)
		if err != nil {
			return nil, err
		}
		again, err := unix.Dup(int(lock.Fd()))
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { unix.Close(again) })
		return lock, nil
	}
	refuses := errors.New("not removed")
	for range 2 {
		for _, leftover := range []error{refuses, nil} {
			removeTable = func(*kept, string) error { return leftover }
			k := &kept{barred: errNotAsked}
			if err := k.reach("oitest0"); err != leftover {
				t.Fatalf("reach = %v, want %v", err, leftover)
			}
			if (k.lock == nil) != (leftover != nil) || (k.barred == nil) != (leftover == nil) {
				t.Fatalf("with the leftover %v the lock is %v, and barred %v", leftover, k.lock, k.barred)
			}
			k.release()
		}
	}
}

// The owner chain's one rule, with its comment, is the mark; anything else in
// its place is not.
func TestTheMarkIsOneRuleWithOurComment(t *testing.T) {
	mark := func(tag string) *nftables.Rule {
		r := &nftables.Rule{}
		if tag != "" {
			r.UserData = userdata.AppendString(nil, userdata.TypeComment, tag)
		}
		return r
	}
	for name, c := range map[string]struct {
		rules []*nftables.Rule
		want  bool
	}{
		"ours":            {[]*nftables.Rule{mark(ownerTag)}, true},
		"no rule":         {nil, false},
		"no comment":      {[]*nftables.Rule{mark("")}, false},
		"another comment": {[]*nftables.Rule{mark("mine")}, false},
		"two rules":       {[]*nftables.Rule{mark(ownerTag), mark(ownerTag)}, false},
	} {
		if got := isMark(c.rules); got != c.want {
			t.Errorf("%s: isMark = %v, want %v", name, got, c.want)
		}
	}
	// No interface's name makes its probe an interface's table.
	if strings.HasPrefix(probeName("x"), tablePrefix) || strings.HasPrefix(tableName("x"), probePrefix) {
		t.Fatalf("%q could be an interface's table", probeName("x"))
	}
}

// Loopback is the interface whose index is 1, on the way in as on the way
// out, and never an interface that only says it is of loopback's kind.
func TestLoopbackIsKnownByItsIndex(t *testing.T) {
	arriving, leaving := built(t)
	for what, c := range map[string]struct {
		rule *nftables.Rule
		key  expr.MetaKey
	}{
		"what arrives": {arriving[0], expr.MetaKeyIIF},
		"what leaves":  {leaving[0], expr.MetaKeyOIF},
	} {
		meta, ok := c.rule.Exprs[0].(*expr.Meta)
		if !ok || meta.Key != c.key {
			t.Errorf("%s: the first rule reads %+v, want the interface's index (%v)", what, c.rule.Exprs[0], c.key)
			continue
		}
		if cmp := c.rule.Exprs[1].(*expr.Cmp); cmp.Op != expr.CmpOpEq || !bytes.Equal(cmp.Data, binaryutil.NativeEndian.PutUint32(1)) {
			t.Errorf("%s: the first rule compares the index as %+v, want equal to 1", what, cmp)
		}
		if verdictOf(t, c.rule) != expr.VerdictReturn {
			t.Errorf("%s: the first rule does not end in return", what)
		}
	}
	for _, r := range append(arriving, leaving...) {
		for _, e := range r.Exprs {
			if meta, ok := e.(*expr.Meta); ok && (meta.Key == expr.MetaKeyIIFTYPE || meta.Key == expr.MetaKeyOIFTYPE) {
				t.Errorf("a rule reads an interface's kind, which its owner chooses: %+v", meta)
			}
		}
	}
}

// A change the kernel says is checked when it may be to the filter's own
// table, and costs nothing when it is to another's: a ruleset that changes
// all day is not a filter that is read all day.
func TestOnlyAChangeThatMayBeToTheFiltersTableIsChecked(t *testing.T) {
	const name = "overlay_ingress_6net0"
	ours := &nftables.Table{Name: name}
	theirs := &nftables.Table{Name: "filter"}
	for what, c := range map[string]struct {
		event nftables.MonitorEvent
		want  bool
	}{
		"our table":                     {nftables.MonitorEvent{Data: ours}, true},
		"another table":                 {nftables.MonitorEvent{Data: theirs}, false},
		"a chain of ours":               {nftables.MonitorEvent{Data: &nftables.Chain{Name: chainName, Table: ours}}, true},
		"a chain of the same name":      {nftables.MonitorEvent{Data: &nftables.Chain{Name: chainName, Table: theirs}}, false},
		"a rule of ours":                {nftables.MonitorEvent{Data: &nftables.Rule{Table: ours}}, true},
		"a rule elsewhere":              {nftables.MonitorEvent{Data: &nftables.Rule{Table: theirs}}, false},
		"a rule that names no table":    {nftables.MonitorEvent{Data: &nftables.Rule{}}, true},
		"a chain that names no table":   {nftables.MonitorEvent{Data: &nftables.Chain{}}, true},
		"a table that was not read":     {nftables.MonitorEvent{Data: (*nftables.Table)(nil)}, true},
		"an event that could not be":    {nftables.MonitorEvent{Error: errors.New("short message")}, true},
		"a set, of which we have none":  {nftables.MonitorEvent{Data: &nftables.Set{Table: ours}}, false},
		"a generation, which says only": {nftables.MonitorEvent{Data: &nftables.GenMsg{}}, false},
	} {
		if got := about(&c.event, name); got != c.want {
			t.Errorf("%s: about = %v, want %v", what, got, c.want)
		}
	}

	// A burst is answered for once, and only if some of it is ours.
	burst := func(tables ...*nftables.Table) *subscription {
		s := &subscription{events: make(chan *nftables.MonitorEvent, len(tables))}
		for _, table := range tables {
			s.events <- &nftables.MonitorEvent{Data: &nftables.Rule{Table: table}}
		}
		return s
	}
	if burst(theirs, theirs, theirs).drain(name, false) {
		t.Error("a burst of changes to another table is taken for a change to ours")
	}
	if !burst(theirs, ours, theirs).drain(name, false) {
		t.Error("a change to our table among changes to another's is missed")
	}
	if s := burst(theirs, theirs); !s.drain(name, true) || len(s.events) != 0 {
		t.Error("a change to ours followed by others is forgotten, or the others are left waiting")
	}
}

// Install waits out what may pass, saying once that it waits, and returns
// what cannot at once. What does not pass in time is returned when the time
// is up.
func TestInstallWaitsOutWhatMayPassAndNothingElse(t *testing.T) {
	wasHold, wasRemove, wasInstall, wasRead := holdLock, removeTable, installTable, readTable
	wasPatience, wasRetry := startPatience, startRetry
	t.Cleanup(func() {
		holdLock, removeTable, installTable, readTable = wasHold, wasRemove, wasInstall, wasRead
		startPatience, startRetry = wasPatience, wasRetry
	})
	startPatience, startRetry = 2*time.Second, time.Millisecond
	removeTable = func(*kept, string) error { return nil }
	readTable = func(string, []string) (counts, found, error) { return counts{}, asInstalled, nil }
	lock := func() (*os.File, error) { return os.CreateTemp(t.TempDir(), "lock") }

	var mu sync.Mutex
	var said []string
	logf := func(format string, args ...any) {
		mu.Lock()
		defer mu.Unlock()
		said = append(said, fmt.Sprintf(format, args...))
	}
	waits := func() int {
		mu.Lock()
		defer mu.Unlock()
		n := 0
		for _, line := range said {
			if strings.Contains(line, "not in place yet") && strings.Contains(line, "no overlay interface until then") {
				n++
			}
		}
		return n
	}

	// The lock held three times and then the kernel silent twice: in place at
	// the sixth attempt, having said once that it waits.
	attempts := 0
	holdLock = func(string) (*os.File, error) {
		if attempts++; attempts <= 3 {
			return nil, ErrBusy
		}
		return lock()
	}
	installTable = func(*kept, string, netip.Prefix) ([]string, error, error) {
		if attempts <= 5 {
			return nil, nil, fmt.Errorf("writing: %w", errNoAnswer)
		}
		return []string{"as written"}, nil, nil
	}
	f, err := Install("6net0", overlay, logf)
	if err != nil || attempts != 6 || waits() != 1 {
		t.Fatalf("Install = %v after %d attempts, saying it waits %d times; want installed at the sixth, said once", err, attempts, waits())
	}
	if state := f.State(); !state.Installed {
		t.Fatalf("state = %+v, want installed", state)
	}
	f.Close()

	// Somebody else's table, no permission, no nf_tables: no wait mends
	// them, and none is made.
	for _, refusal := range []error{errForeign("overlay_ingress_6net0"), unix.EPERM, errNoTables} {
		attempts, said = 0, nil
		holdLock = func(string) (*os.File, error) { attempts++; return lock() }
		installTable = func(*kept, string, netip.Prefix) ([]string, error, error) { return nil, nil, refusal }
		start := time.Now()
		f, err := Install("6net0", overlay, logf)
		f.Close()
		if !errors.Is(err, ErrUnavailable) || !errors.Is(err, refusal) && !strings.Contains(err.Error(), refusal.Error()) {
			t.Errorf("Install refused with %v: %v, want it unavailable for that", refusal, err)
		}
		if attempts != 1 || waits() != 0 || time.Since(start) > time.Second {
			t.Errorf("Install refused with %v was tried %d times over %v and said it waits %d times; want once, at once", refusal, attempts, time.Since(start), waits())
		}
	}

	// The lock never given up: refused when the wait is over, not before.
	attempts, said = 0, nil
	startPatience = 50 * time.Millisecond
	holdLock = func(string) (*os.File, error) { attempts++; return nil, ErrBusy }
	// On a kernel that has no table owners: without the lock, no table.
	installTable = func(held *kept, _ string, _ netip.Prefix) ([]string, error, error) { return nil, nil, held.barred }
	start := time.Now()
	f, err = Install("6net0", overlay, logf)
	f.Close()
	if !errors.Is(err, ErrBusy) || !errors.Is(err, ErrUnavailable) {
		t.Fatalf("Install under a lock that is never given up: %v, want ErrBusy", err)
	}
	if waited := time.Since(start); waited < startPatience || attempts < 2 || waits() != 1 {
		t.Errorf("refused after %v and %d attempts, saying it waits %d times; want after %v, more than one attempt, said once", waited, attempts, waits(), startPatience)
	}
}

// The lock's file says whether this program has written a table of the
// lock's name in this network namespace. Said, it stays said for the next
// process that takes the lock, until it is taken back.
func TestTheLocksFileSaysWhoseATableOfItsNameIs(t *testing.T) {
	if ownedNote() == "" {
		t.Skip("this system does not say which network namespace a process is in")
	}
	path := t.TempDir() + "/lock"
	open := func() *kept {
		t.Helper()
		file, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o600)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { file.Close() })
		return &kept{lock: file}
	}

	first := open()
	if first.ours() {
		t.Fatal("a lock nobody has written under says a table is ours")
	}
	if err := first.own(); err != nil || !first.ours() {
		t.Fatalf("own: %v, and ours is %v", err, first.ours())
	}
	// Twice is once.
	if err := first.own(); err != nil || !first.ours() {
		t.Fatalf("own again: %v, and ours is %v", err, first.ours())
	}
	if next := open(); !next.ours() {
		t.Fatal("the next process to take the lock is not told the table is ours")
	}
	first.disown()
	if first.ours() || open().ours() {
		t.Fatal("a lock whose table was removed still says a table is ours")
	}

	// Written in another network namespace, or by something else: not ours.
	for _, other := range []string{
		"written by this program in net:[1]\n",
		// The same namespace, before the machine was last started.
		ownedNote()[:strings.LastIndex(ownedNote(), " ")] + " 00000000-0000-0000-0000-000000000000\n",
		ownedNote() + "and more\n",
		strings.TrimSuffix(ownedNote(), "\n"),
		"1234\n",
	} {
		if err := os.WriteFile(path, []byte(other), 0o600); err != nil {
			t.Fatal(err)
		}
		if open().ours() {
			t.Errorf("a lock that holds %q says a table is ours", other)
		}
	}

	// And with no lock at all there is nothing to say, and nothing breaks.
	var none *kept
	if none.ours() || none.own() != nil || (&kept{}).ours() || (&kept{}).own() != nil {
		t.Error("no lock says a table is ours, or cannot be told one is being written")
	}
	none.disown()
	none.release()
	(&kept{}).disown()
	(&kept{}).release()
}

// A table with an owner is made in one transaction, after deleting the one
// of its name where there is one, with its flags as the kernel reads them:
// in network byte order.
func TestATableWithAnOwnerIsAskedForAsTheKernelReadsIt(t *testing.T) {
	const name = "overlay_owned_6net0"
	kinds := func(batch []netlink.Message) []int {
		var out []int
		for _, m := range batch {
			out = append(out, int(m.Header.Type))
		}
		return out
	}
	table := func(kind int) int { return unix.NFNL_SUBSYS_NFTABLES<<8 | kind }

	fresh := tableBatch(name, false, tableOwned)
	if got, want := kinds(fresh), []int{unix.NFNL_MSG_BATCH_BEGIN, table(unix.NFT_MSG_NEWTABLE), unix.NFNL_MSG_BATCH_END}; !slices.Equal(got, want) {
		t.Fatalf("a new table is asked for as %v, want %v", got, want)
	}
	over := tableBatch(name, true, tableOwned)
	if got, want := kinds(over), []int{unix.NFNL_MSG_BATCH_BEGIN, table(unix.NFT_MSG_DELTABLE), table(unix.NFT_MSG_NEWTABLE), unix.NFNL_MSG_BATCH_END}; !slices.Equal(got, want) {
		t.Fatalf("a table in place of another is asked for as %v, want %v", got, want)
	}

	for _, m := range over[1:3] {
		if m.Header.Flags&netlink.Acknowledge == 0 || m.Data[0] != unix.NFPROTO_IPV6 {
			t.Errorf("request %v is not acknowledged, or is not for IPv6: flags %v, family %d", m.Header.Type, m.Header.Flags, m.Data[0])
		}
		attributes, err := netlink.UnmarshalAttributes(m.Data[4:])
		if err != nil {
			t.Fatal(err)
		}
		said := map[uint16][]byte{}
		for _, a := range attributes {
			said[a.Type] = a.Data
		}
		if string(said[unix.NFTA_TABLE_NAME]) != name+"\x00" {
			t.Errorf("request %v names %q", m.Header.Type, said[unix.NFTA_TABLE_NAME])
		}
		flags, has := said[unix.NFTA_TABLE_FLAGS]
		if int(m.Header.Type) == table(unix.NFT_MSG_NEWTABLE) {
			if !bytes.Equal(flags, []byte{0, 0, 0, 2}) || m.Header.Flags&netlink.Create == 0 {
				t.Errorf("the new table's flags are %v, want the owner flag in network byte order; or it is not asked to be made", flags)
			}
		} else if has {
			t.Errorf("the deletion carries flags: %v", flags)
		}
	}
	for _, m := range []netlink.Message{over[0], over[3]} {
		if m.Header.Flags&netlink.Acknowledge != 0 || m.Data[3] != unix.NFNL_SUBSYS_NFTABLES {
			t.Errorf("the batch's edge %v asks for an acknowledgement, or is not nftables': %+v", m.Header.Type, m)
		}
	}
}

// A filter whose second table is gone or changed is put back whole, and says
// which of the two it was.
func TestAFilterWithoutItsSecondTableIsPutBack(t *testing.T) {
	f, logged, told := reconciled(t, kernelSays{is: ownedLost})
	want := "the overlay ingress filter was put back: the table this process owns is not as it was written"
	if len(*logged) != 1 || (*logged)[0] != want {
		t.Fatalf("logged %q, want %q", *logged, want)
	}
	if state := f.stateLocked(f.health); !state.Installed || state.Restored != 1 || len(*told) != 1 {
		t.Fatalf("state = %+v, told %d times; want installed, put back once, told once", state, len(*told))
	}
	// The names of the two are different, and neither is the probe's.
	if a, b, c := tableName("6net0"), ownedName("6net0"), probeName("6net0"); a == b || b == c || a == c ||
		strings.HasPrefix(b, tablePrefix) || strings.HasPrefix(a, ownedPrefix) {
		t.Fatalf("the tables' names can be taken for each other's: %q %q %q", a, b, c)
	}
}

// A filter that is refused its first table, here for a lock another process
// holds, is in place with its second where the kernel gives one: at once,
// without waiting on the lock, saying which table it has and why not the
// other. It tries for the first every retryEvery, writes it when the lock is
// given up without writing the second again, and says that it has both.
func TestAFilterRefusedItsFirstTableIsInPlaceWithItsSecond(t *testing.T) {
	wasHold, wasRemove, wasInstall, wasComplete, wasRead := holdLock, removeTable, installTable, completeTable, readTable
	wasEvery, wasPatience := retryEvery, startPatience
	t.Cleanup(func() {
		holdLock, removeTable, installTable, completeTable, readTable = wasHold, wasRemove, wasInstall, wasComplete, wasRead
		retryEvery, startPatience = wasEvery, wasPatience
	})
	retryEvery, startPatience = 5*time.Millisecond, 10*time.Second

	var mu sync.Mutex
	var logged, removed []string
	var told []State
	free, installs, completions := false, 0, 0
	lock, err := os.CreateTemp(t.TempDir(), "lock")
	if err != nil {
		t.Fatal(err)
	}
	holdLock = func(string) (*os.File, error) {
		mu.Lock()
		defer mu.Unlock()
		if !free {
			return nil, ErrBusy
		}
		return lock, nil
	}
	removeTable = func(_ *kept, name string) error {
		mu.Lock()
		defer mu.Unlock()
		removed = append(removed, name)
		return nil
	}
	second, both := []string{ownedLine, "twin"}, []string{"first", ownedLine, "twin"}
	installTable = func(held *kept, _ string, _ netip.Prefix) ([]string, error, error) {
		mu.Lock()
		defer mu.Unlock()
		installs++
		if held.barred == nil {
			return both, nil, nil
		}
		return second, held.barred, nil
	}
	completeTable = func(held *kept, _ string, _ netip.Prefix, have []string) ([]string, error, error) {
		mu.Lock()
		defer mu.Unlock()
		completions++
		if !slices.Equal(have, second) {
			t.Errorf("asked to complete %q, want the filter as it is, %q", have, second)
		}
		if held.barred != nil {
			return have, held.barred, nil
		}
		return both, nil, nil
	}
	readTable = func(string, []string) (counts, found, error) { return counts{3, 0, 0, 0}, asInstalled, nil }

	start := time.Now()
	f, err := Install("6net0", overlay, func(format string, args ...any) {
		mu.Lock()
		defer mu.Unlock()
		logged = append(logged, fmt.Sprintf(format, args...))
	})
	if err != nil || time.Since(start) > time.Second {
		t.Fatalf("Install under a lock another holds: %v after %v, want in place at once", err, time.Since(start))
	}
	f.Watch(func(s State) {
		mu.Lock()
		defer mu.Unlock()
		told = append(told, s)
	})
	if got := f.State(); !got.Installed || got.Tables != TablesOwned || got.Lacking != ErrBusy.Error() || got.Reason != "" || got.ToOverlay != 3 {
		t.Fatalf("state = %+v, want installed with the second table only, the lock being held", got)
	}

	// Tried again and again, and said once.
	time.Sleep(20 * retryEvery)
	mu.Lock()
	wantWarned := "WARNING: the overlay ingress filter is in place with its second table only, the one this process owns: " + ErrBusy.Error() + ". The other is tried again every " + retryEvery.String()
	if !slices.Equal(logged, []string{wantWarned}) || completions < 2 || installs != 1 || len(removed) != 0 || len(told) != 0 {
		t.Errorf("while the lock was held: logged %q, completed %d times, installed %d, removed %q, told %+v; want one warning, several tries for the first table, and nothing else",
			logged, completions, installs, removed, told)
	}
	free = true
	mu.Unlock()

	for deadline := time.Now().Add(5 * time.Second); f.State().Tables != TablesBoth; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("with the lock given up the filter is still %+v", f.State())
		}
	}
	if got := f.State(); !got.Installed || got.Lacking != "" || got.Restored != 0 {
		t.Fatalf("state = %+v, want installed with both tables and nothing put back", got)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	defer mu.Unlock()
	if want := []string{wantWarned, "the overlay ingress filter has both its tables"}; !slices.Equal(logged, want) {
		t.Errorf("logged %q, want %q", logged, want)
	}
	if want := []string{probeName("6net0"), tableName("6net0")}; !slices.Equal(removed, want) || installs != 1 {
		t.Errorf("removed %q and installed %d times, want %q (a preflight's leftover under the lock, then the first table at Close) and once", removed, installs, want)
	}
	if len(told) != 1 || told[0].Tables != TablesBoth || !told[0].Installed {
		t.Errorf("told the watcher %+v, want once, that it has both tables", told)
	}
}

// A filter that never had the lock wrote no first table, and deletes none
// when it closes: whatever has that name is not its own.
func TestAFilterWithoutTheLockDeletesNothingWhenItCloses(t *testing.T) {
	wasHold, wasRemove, wasInstall, wasComplete, wasRead, wasEvery := holdLock, removeTable, installTable, completeTable, readTable, retryEvery
	t.Cleanup(func() {
		holdLock, removeTable, installTable, completeTable, readTable, retryEvery = wasHold, wasRemove, wasInstall, wasComplete, wasRead, wasEvery
	})
	retryEvery = time.Millisecond
	holdLock = func(string) (*os.File, error) { return nil, ErrBusy }
	removeTable = func(_ *kept, name string) error { t.Errorf("removed %s", name); return nil }
	installTable = func(held *kept, _ string, _ netip.Prefix) ([]string, error, error) {
		return []string{ownedLine, "twin"}, held.barred, nil
	}
	completeTable = func(held *kept, _ string, _ netip.Prefix, have []string) ([]string, error, error) {
		return have, held.barred, nil
	}
	readTable = func(string, []string) (counts, found, error) { return counts{}, asInstalled, nil }

	f, err := Install("6net0", overlay, nil)
	if err != nil {
		t.Fatal(err)
	}
	time.Sleep(20 * time.Millisecond)
	if err := f.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
}

// Which of its tables a filter has is read off the filter as the kernel gave
// it back.
func TestWhichTablesAFilterHas(t *testing.T) {
	for _, c := range []struct {
		canon         []string
		first, second []string
		tables        string
	}{
		{[]string{"a", "b"}, []string{"a", "b"}, nil, TablesFirst},
		{[]string{"a", ownedLine, "b", "c"}, []string{"a"}, []string{"b", "c"}, TablesBoth},
		{[]string{ownedLine, "b"}, []string{}, []string{"b"}, TablesOwned},
	} {
		first, second := parts(c.canon)
		if !slices.Equal(first, c.first) || !slices.Equal(second, c.second) || tablesOf(c.canon) != c.tables {
			t.Errorf("%q is %q and %q, %s; want %q and %q, %s", c.canon, first, second, tablesOf(c.canon), c.first, c.second, c.tables)
		}
		// The first part is not a slice that appending to would write over
		// the second.
		_ = append(first, "x")
		if again, _ := parts(c.canon); !slices.Equal(again, c.first) || (len(c.second) != 0 && c.canon[len(c.first)] != ownedLine) {
			t.Errorf("appending to the first part of %q changed it", c.canon)
		}
	}
}

// Whose a table is: one with the mark is this program's, and so is one its
// own socket owns. Without a mark, one of the first table's name is where the
// lock's file says this program wrote it. One of the second table's name
// never is, whatever the file says.
func TestWhoseATableIs(t *testing.T) {
	if ownedNote() == "" {
		t.Skip("this system does not say which network namespace a process is in")
	}
	file, err := os.CreateTemp(t.TempDir(), "lock")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	recorded, unrecorded := &kept{lock: file}, &kept{}
	if err := recorded.own(); err != nil {
		t.Fatal(err)
	}
	first, second, probe := tableName("6net0"), ownedName("6net0"), probeName("6net0")
	owning := &kept{lock: file, owning: second}
	for _, c := range []struct {
		what string
		held *kept
		name string
		is   found
		want bool
	}{
		{"a first table with the mark", unrecorded, first, asInstalled, true},
		{"a first table with the mark and other rules", unrecorded, first, changed, true},
		{"a first table without the mark, recorded", recorded, first, foreign, true},
		{"a first table without the mark, not recorded", unrecorded, first, foreign, false},
		{"a probe without the mark, recorded", recorded, probe, foreign, true},
		{"a second table with the mark", unrecorded, second, asInstalled, true},
		{"a second table without the mark, recorded", recorded, second, foreign, false},
		{"a second table without the mark, not recorded", unrecorded, second, foreign, false},
		{"a second table without the mark, which this socket owns", owning, second, foreign, true},
		{"a first table without the mark, with nothing held", nil, first, foreign, false},
	} {
		if got := c.held.mine(c.name, c.is); got != c.want {
			t.Errorf("%s is ours: %v, want %v", c.what, got, c.want)
		}
	}
}

// The lock's file names the network namespace by its cookie as well as by the
// kernel's link for it, where the kernel has a cookie to give: a namespace
// that was given a deleted one's number is not the one the file was written
// in. Where the kernel has none, the link is all there is.
func TestTheLocksFileNamesTheNamespaceByItsCookieToo(t *testing.T) {
	if ownedNote() == "" {
		t.Skip("this system does not say which network namespace a process is in")
	}
	was := netnsCookie
	t.Cleanup(func() { netnsCookie = was })
	file, err := os.CreateTemp(t.TempDir(), "lock")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	k := &kept{lock: file}

	netnsCookie = func() (uint64, bool) { return 7, true }
	if !strings.Contains(ownedNote(), " cookie 7 ") {
		t.Fatalf("the note is %q, want the cookie in it", ownedNote())
	}
	if err := k.own(); err != nil || !k.ours() {
		t.Fatalf("own: %v, and ours is %v", err, k.ours())
	}
	// The same link, in another namespace: the cookie is not the same.
	netnsCookie = func() (uint64, bool) { return 8, true }
	if k.ours() {
		t.Error("a record written in a namespace with another cookie is taken for this one's")
	}
	// A kernel without cookies: the record is the link and the boot, and a
	// record with a cookie in it is not one of its own.
	netnsCookie = func() (uint64, bool) { return 0, false }
	if strings.Contains(ownedNote(), "cookie") || k.ours() {
		t.Errorf("with no cookie the note is %q, and a record with one is ours: %v", ownedNote(), k.ours())
	}
	if err := k.own(); err != nil || !k.ours() {
		t.Fatalf("own with no cookie: %v, and ours is %v", err, k.ours())
	}
}
