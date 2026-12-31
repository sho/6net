// Package overlayingress accepts overlay traffic only from the overlay
// interface.
//
// In interface mode the overlay's addresses are the kernel's, on a TUN the
// engine owns, and packets for them come through the engine and its policy. A
// packet for one of those addresses, or from one, that arrives on any other
// interface is dropped before the kernel routes it.
//
// The filter is two chains in a table of our own. One judges what arrives, in
// eleven rules: two that pass what came from this machine or from the overlay
// interface, two that drop the rest of what is addressed to the overlay's
// range or is from it, one that lets by the later fragments of a packet, in
// which there is no more to read, two that drop ICMPv6 errors about such
// packets, and four that drop a first fragment unless it is known not to be
// an ICMPv6 error. The other judges what leaves, in three: what has its
// destination address in the overlay's range goes out by the overlay
// interface or to this machine itself, and is otherwise dropped.
// NetfilterMode stays off: the engine's own netfilter rules share their names
// with an installed Tailscale's, and this touches none of them.
//
//	table ip6 overlay_ingress_<tun> {
//		chain owner {
//			comment "written and removed by the overlay client ..."
//		}
//		chain prerouting {
//			type filter hook prerouting priority raw; policy accept;
//			iif "lo" return
//			iifname "<tun>" return
//			ip6 daddr <overlay> counter drop
//			ip6 saddr <overlay> counter drop
//			frag frag-off != 0 return
//			meta l4proto ipv6-icmp icmpv6 type < 128 @th,256,128 <overlay> counter drop
//			meta l4proto ipv6-icmp icmpv6 type < 128 @th,128,128 <overlay> counter drop
//			exthdr frag missing return
//			meta l4proto != ipv6-icmp return
//			meta l4proto ipv6-icmp icmpv6 type >= 128 return
//			counter drop
//		}
//		chain postrouting {
//			type filter hook postrouting priority raw; policy accept;
//			oif "lo" return
//			oifname "<tun>" return
//			ip6 daddr <overlay> counter drop
//		}
//	}
//
// The loopback interface is known by being it: by its index, which is 1 in
// every network namespace.
//
// The owner chain is the table's mark. No hook reaches it and its one rule
// matches nothing; it says the table is this package's. One process at a time
// keeps the filter for an interface, and holds a lock in /run while it does;
// nothing of ours removes the table from under it. The lock's file also
// records that this program has written a table of that name in this network
// namespace since the machine started, for as long as one may be there. The
// namespace is named by the kernel's link for it and by its cookie, a number
// no other namespace has had since the machine started (Linux 5.14 and later;
// before that by the link alone). With that record the table is this
// program's whatever it has come to hold: one that lost its mark, to `nft
// flush table` say, is replaced by the process keeping it and by the next to
// start, and removed by clean-up. Without the record a table of that name
// that has no mark is somebody else's: it is never changed or deleted, and
// the first table is then not written.
//
// Where the kernel has table owners (Linux 5.12 and later) there is a second
// table, overlay_owned_<tun>, with the same chains and rules and the kernel's
// owner flag: it belongs to a socket this process keeps open. No other
// process can change or delete it, `nft flush ruleset` passes it by, and the
// kernel removes it when the socket closes, which is when the process ends.
// The first table is put back when another process removes or changes it, and
// the second is in force meanwhile. The first is there as well because
// it does not go with the process: it is in force until the interface is
// gone, whichever of the process's files the kernel releases first. A kernel
// without table owners has the first alone, which is then the whole filter.
//
// The second table needs neither the lock nor the first table's name, so it
// is written where the first is refused: the lock held by another process,
// or a table of the first's name that is somebody else's. The filter is then
// in place with its second table only, says so, and tries for the first every
// second. A table of the second's name that has no mark is never this
// program's, whatever the lock's file says: the kernel removed ours when its
// process ended. It is left alone, as is one another running process owns,
// and the filter is then in place with its first table only and says that.
//
// The lock is a file and the table is the kernel's, so the first is one for
// each mount namespace and the second one for each network namespace. A
// process that shares the keeper's network and not its /run does not see the
// lock: a container on the host's network, or clean-up run on the host for a
// node in a container. A filter it removes is put back by its keeper, as after
// any other removal.
//
// Prerouting, so it judges every packet that arrives, whatever the kernel
// would then have done with it, and at raw priority, so it does so before
// connection tracking and before any other table rewrites an address. A
// packet is judged by the interface it arrived on as the kernel's IP layer
// has it. That is the bridge for a packet that came in through one of a
// bridge's ports, the child for one that came to a macvlan's address, and
// the tunnel's own interface for a packet a tunnel on this machine unwrapped,
// which goes through prerouting again as itself. None of those is the overlay
// interface. The addresses are in the fixed header that every fragment
// carries, so each fragment is judged by itself, whatever extension headers
// follow.
//
// An ICMPv6 error is addressed to the machine's own address on the link and
// names the overlay only inside, in the packet it quotes; the kernel hands
// such an error to the socket that packet came from. So an error that arrives
// on another interface and quotes a packet to or from the overlay's range is
// dropped too. One that arrives in fragments cannot be read for that, and a
// first fragment does not always say what its packet is. So a first fragment
// passes only when it is known not to be an ICMPv6 error: its headers lead to
// something that is not ICMPv6, or to ICMPv6 whose type, which must be in
// that fragment, says it asks or tells and is no error. Every other first
// fragment is dropped, whatever it would have quoted, and what is left of its
// packet is then never put together. An ICMPv6 error is never longer than the
// smallest MTU there is (RFC 4443, 2.4), and a first fragment that does not
// hold all its headers is one to discard (RFC 8200, 4.5). That is all the
// table drops outside the overlay's range. A datagram in fragments, behind
// extension headers or not, and a large echo pass. Errors about the engine's
// own traffic on the link quote link addresses, and pass.
//
// No packet whose destination address is in the overlay's range leaves except
// through the overlay interface, whatever the routing table says. On
// postrouting a packet this machine sends or forwards has the interface it is
// leaving by, so there one with such an address that is leaving by anything
// but the overlay interface or loopback is dropped, and whoever sent it is
// told it was not permitted. Addresses that a route points elsewhere are out
// of reach until the route is gone.
//
// The filter is in place when the kernel holds the table as it was written:
// in force, on both hooks, each rule what it was when it was read back after
// writing. Anything else, a dormant table among them, is said not to be in
// place, and is written again. So is a filter whose second table is gone or is
// not what was written.
//
// A filter of which no table can be written for a reason that may pass, the
// lock held for the moment a preflight takes on a kernel without table
// owners or a request the kernel did not answer, is tried again for ten
// seconds before Install gives up, and Install is called before the overlay
// interface is made: for that time there is no interface, and so nothing to
// filter. After that it is the caller's to decide whether to go on without
// it; a filter made with Retry is then tried every second.
//
// Left behind by a process that was killed, the first table goes on keeping
// the overlay's range off the other interfaces, which a host whose overlay is
// down has no use for there, and refusing an ICMPv6 error in fragments. The
// next start replaces it whole. The table Check writes for a moment is
// the same with a range of its own, which is one that is discarded anyway. A
// Check that is killed leaves it until the next Check, Install or Remove for
// the interface, each of which removes it.
//
// The filter's scope is what passes IPv6 prerouting and postrouting. A tc or
// XDP program an operator installed that redirects packets past those, and a
// destination rewritten by segment routing or an RPL source route
// (seg6_enabled and rpl_seg_enabled, each off unless an operator turns it
// on), are outside it. The rules name the overlay interface, so that they can
// be in place before it exists and outlive its being made again; the name is
// the client's to use. The overlay interface stays out of a VRF: in one, it is
// not the interface the kernel says its packets arrived on, so they are
// dropped and the overlay does not work.
//
// Linux only. Nothing here applies in userspace mode, where the overlay's
// addresses are inside the process and the kernel holds none of them.
package overlayingress

import "errors"

// ErrUnavailable is a filter that could not be installed: a kernel without
// nf_tables or one that does not answer, a process not allowed to use it, or
// a table of the filter's name that is somebody else's.
var ErrUnavailable = errors.New("the overlay ingress filter cannot be installed")

// ErrBusy is a filter that a running process is keeping in place, and that
// this one may therefore neither install nor remove.
var ErrBusy = errors.New("a running process is keeping the overlay ingress filter for this interface")

// Which of its two tables a filter is in place with: State.Tables.
const (
	// TablesBoth is the first table and the second, which this process owns.
	TablesBoth = "both"
	// TablesOwned is the second alone: the first was refused, for a lock
	// another process holds or a table of its name that is somebody else's.
	// What the filter drops is dropped. A process that is killed takes this
	// table with it, and the kernel removes the overlay interface before
	// it where the filter has been given that interface to hold: see
	// Filter.Hold. Without that, the table may go first.
	TablesOwned = "owned"
	// TablesFirst is the first alone. On a kernel without table owners
	// (before Linux 5.12) that is the whole filter, and State.Lacking is
	// empty. On a later kernel the second was refused, and State.Lacking
	// says why.
	TablesFirst = "first"
)

// State is what a Filter last knew of itself.
type State struct {
	// Installed says the rules are in the kernel as this package wrote them,
	// in one of the filter's tables at least.
	Installed bool
	// Reason says why not, when they are not.
	Reason string
	// Lost says, of a filter that is not installed, that it is known to be
	// out and is not coming back by itself: the kernel was asked and no
	// table of the filter's is in force, and it could not be put back; or
	// the kernel has not said what it holds for three checks running. A
	// filter found out of place for the moment a removal takes, and one
	// that is without one table of its two, is not lost.
	Lost bool
	// Tables says which tables they are in, when they are: TablesBoth,
	// TablesOwned or TablesFirst. Lacking says why one of the two is not
	// there, where the kernel has both to give; that one is tried again
	// every second.
	Tables  string
	Lacking string
	// ToOverlay and FromOverlay count the packets each rule has dropped since
	// the filter was installed: those addressed to the overlay's range, and
	// those from it, that arrived on another interface.
	ToOverlay, FromOverlay uint64
	// AboutOverlay counts the ICMPv6 errors dropped: those that arrived on
	// another interface about a packet to or from the overlay's range, and
	// those that arrived in fragments.
	AboutOverlay uint64
	// Leaving counts the packets for the overlay's range that this machine
	// was sending or forwarding out by another interface, and dropped.
	Leaving uint64
	// Restored counts the times the rules were found missing or changed and
	// were put back.
	Restored uint64
}
