package sixnet

import (
	"context"
	"crypto/tls"
	"net"
	"net/http"
	"net/netip"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/origin"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/sysenv"
	"github.com/sho/6net/client/internal/terminal"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// HTTPClient is the request boundary implemented by pinned gateway HTTP clients.
type HTTPClient = overlayhttp.Client

// ConfigGrant is one wire-level organization grant from a config document.
type ConfigGrant = tsnode.ConfigGrant

// Grant is a validated overlay address grant belonging to one organization.
type Grant = tsnode.Grant

// ReservedSubnet describes a /64 inside the 6net ULA range reserved by genscale.
type ReservedSubnet = tsnode.ReservedSubnet

const (
	// OrgPrefixBits is the IPv6 prefix length allocated to each organization.
	OrgPrefixBits = tsnode.OrgPrefixBits

	// HasPeerAPIServer reports whether this binary was compiled with Tailscale's
	// PeerAPI server enabled (false when built with -tags ts_omit_peerapiserver).
	HasPeerAPIServer = tsnode.HasPeerAPIServer

	// TailscaleVersion is the upstream Tailscale tag genscale is forked from.
	TailscaleVersion = version.Tailscale

	// GenscaleVersion is the pinned genscale fork tag required in go.mod.
	GenscaleVersion = version.Genscale

	// NodeCapver is the node-to-control protocol capability version sent in
	// X-Node-Capver headers.
	NodeCapver = version.NodeCapver
)

var (
	// ErrNoGrant reports that this node holds no address in the destination's organization.
	ErrNoGrant = tsnode.ErrNoGrant
	// ErrNoIdentity reports that a state directory holds no node identity to rejoin on.
	ErrNoIdentity = tsnode.ErrNoIdentity
	// ErrRejoinRefused reports that the head refused the persisted node key.
	ErrRejoinRefused = tsnode.ErrRejoinRefused
	// ErrEngineState reports a start in interface mode on a state directory
	// whose engine state, under <state directory>/tailscale, holds no identity
	// the engine could have written, or where that is a link and not a
	// directory. Run returns it with exitcodes.EnrollRefused,
	// having changed nothing there; do not restart on it.
	ErrEngineState = tsnode.ErrEngineState
	// ErrStateNotRoots reports a start in interface mode, by root on Linux, on
	// a state directory that is not root's, or in which one of the names the
	// client keeps its state by, or something under `tailscale`, is not, or may
	// be written by its group or others. Each of those names is a plain file or
	// is missing, and `tailscale` is a directory or is missing: a link by one of
	// them is refused, whoever owns it. Nothing was made or written there. Any
	// other name in the directory is the caller's and is not asked about.
	//
	// The error names the first thing that is at fault and what is wrong with
	// it. It is a state.NotRootsError (errors.As), for a program that writes a
	// sentence of its own.
	//
	// The look is of what is in the directory. Where a link of root's under
	// `tailscale` leads, and whose the directories above the state directory
	// are, is the caller's to know: an account that may rename the directory
	// can put another in its place.
	//
	// Client.Run, join.Run, egress.RunRelay and egress.RunProxy return it with
	// exitcodes.Usage; do not restart on it. On a directory that is itself
	// another account's the error is also a state.OtherOwnerError (errors.As).
	//
	// It is said before anything else a start could be refused the directory
	// for. So where something in the directory is at fault, the start returns
	// this with exitcodes.Usage also where one of these three is so as well:
	//
	//   - another program holds the directory (state.ErrBusy);
	//   - the directory's lock file is not one the client made
	//     (state.LockFileError);
	//   - the engine's state holds no identity the engine could have written, or
	//     `tailscale` is a link (ErrEngineState).
	//
	// supervise.CheckStart asks beforehand.
	ErrStateNotRoots = state.ErrStateNotRoots
	// ErrNodeRevoked reports that this device was revoked. Run returns it with
	// exitcodes.EnrollRefused; do not restart on it.
	ErrNodeRevoked = tsnode.ErrNodeRevoked
	// ErrGatewayUnconfirmed reports a wait for the network to name its gateway that
	// ended before it did. Nothing was sent to the gateway that was given, and
	// the enrollment is not spent. A node that has applied no config document
	// waits so after it has joined, and the call that waits ends with this when
	// its context does: errors.Is then finds the context's error in it too.
	// Where the time the enrollment runs out is known and comes first it has
	// exitcodes.MaterialExpired, and a new enrollment is what is needed. Client.Run
	// returns nil where it was told to stop, as it does wherever a stop finds it.
	ErrGatewayUnconfirmed = enroll.ErrGatewayUnconfirmed
	// ErrWithdrawn is what reading from or writing to a connection over the
	// overlay gives once the node has closed it because access to it was
	// withdrawn. The connection does not come back; open a new one.
	ErrWithdrawn = tsnode.ErrWithdrawn
	// ErrCrossOrgPeer reports that a peer reached a listener in a different organization.
	ErrCrossOrgPeer = tsnode.ErrCrossOrgPeer
	// ErrNeedsRoot reports that interface mode requires root privileges.
	ErrNeedsRoot = tsnode.ErrNeedsRoot
	// ErrNoIngressFilter reports a start in interface mode refused on a Linux
	// system where the overlay ingress filter cannot be installed: a first
	// join, a node that did not last run in interface mode, and any node that
	// is set to run only behind the filter. Userspace mode has no such filter
	// and is never refused for it; that is every node of sixnet/embedded,
	// which has no interface mode. A program that joins in interface mode
	// through sixnet/join hears what the filter has to say on its Log, and on
	// the standard logger if it gave none.
	ErrNoIngressFilter = tsnode.ErrNoIngressFilter
	// ErrNoIPv6 reports a first join in interface mode refused on a Linux system
	// whose IPv6 cannot be used. The head was not asked, and the enrollment is
	// unspent. Userspace mode needs no IPv6 of the system's.
	ErrNoIPv6 = tsnode.ErrNoIPv6
	// ErrNoOverlayAddress reports a start in interface mode that ended because the
	// interface has not got the node's address, most often because the system's
	// IPv6 cannot be used. Nothing of the node is lost, and a later start comes up
	// once the address can be there.
	ErrNoOverlayAddress = tsnode.ErrNoOverlayAddress
	// ErrIngressFilterLost reports a node stopped because its overlay
	// ingress filter was lost while it ran, where it is set to run only
	// behind the filter (Client.RequireIngressFilter, or the same in the
	// environment of sixnet/join and sixnet/egress): no table of the filter
	// in force and none put back, or the kernel not saying what is there
	// for three checks running.
	ErrIngressFilterLost = enroll.ErrIngressFilterLost
)

// UseSystemPath makes the process's PATH the system's own directories: /usr/bin,
// /bin, /usr/sbin and /sbin, and on Linux /run/current-system/sw/bin, which is
// where NixOS has its commands. Only root can put a program in any of them.
//
// In interface mode the node runs the system's commands as root, and finds them
// through the process's PATH. So a program whose Client has Interface set, or
// that gives sixnet/join or sixnet/egress an Env with it, calls this once as it
// starts, before it runs either. The library does not: the PATH is the whole
// process's, and every command the program runs by name from then on is found
// there too. Nothing puts it back. The rest of the environment is left as it is,
// and those commands are given all of it: SettleEnvironment sees to that as well.
// It reads nothing, and may be the first thing a program does. A node that comes up in interface mode
// with another directory in the PATH says so where it says what an operator has
// to read.
func UseSystemPath() { sysenv.FixPath() }

// NormalizeOrigin validates and canonicalizes a control origin without echoing
// untrusted input in errors. Only HTTPS origins (or HTTP on loopback) are allowed.
func NormalizeOrigin(raw string) (string, error) {
	return origin.Normalize(raw)
}

// GatewayTLS resolves a gateway endpoint and pinned CA PEM into a base URL and
// TLS configuration. InsecureSkipVerify is never set; a non-loopback gateway
// requires a valid caPEM unless insecure is explicitly true.
func GatewayTLS(addr netip.AddrPort, caPEM string, insecure bool) (string, *tls.Config, error) {
	return enroll.Gateway(addr, caPEM, insecure)
}

// NewGatewayHTTPClient builds an HTTP client that disables ambient proxies,
// refuses HTTP redirects (http.ErrUseLastResponse), pins tlsConfig, and dials
// through dial (or the default dialer when dial is nil).
//
// The client keeps the roots in tlsConfig for as long as it is used. 6net
// replaces its gateway's roots while nodes run, so a program that outlives a
// config document builds this again from the Binding each Lifecycle.Update
// hands it, or uses Binding.HTTP, which is already pinned to that document.
func NewGatewayHTTPClient(dial func(context.Context, string, string) (net.Conn, error), tlsConfig *tls.Config) *http.Client {
	return enroll.Client(dial, tlsConfig, netip.Addr{})
}

// SanitizeTerminal replaces ASCII/C1 control characters (including line breaks)
// with the Unicode replacement character so untrusted strings are safe to print.
func SanitizeTerminal(value string) string {
	return terminal.Text(value)
}

// ConnectorVersion returns the active connector release string.
func ConnectorVersion() string { return version.Connector }

// CommitVersion returns the active connector build commit SHA, if stamped.
func CommitVersion() string { return version.Commit }

// SetVersion stamps the connector release and optional commit string used in
// status snapshots, presence reports, and dev-origin checks. Call once at
// process startup before starting a client or parsing origins.
func SetVersion(connector, commit string) {
	version.Connector = connector
	version.Commit = commit
}

// VersionString formats the release string alongside the pinned Tailscale and
// genscale tags. When name is empty it returns the default "6net ..." string.
func VersionString(name string) string {
	if name == "" {
		return version.String()
	}
	release := version.Connector
	if version.Commit != "" {
		release += " (commit " + version.Commit + ")"
	}
	return name + " " + release + " (tailscale " + version.Tailscale + ", genscale " + version.Genscale + ")"
}

// OverlayRange returns 6net's IPv6 ULA prefix (fd06:6e7::/48).
func OverlayRange() netip.Prefix { return tsnode.OverlayRange() }

// ULARange returns the ULA prefix used by the pinned genscale library.
func ULARange() netip.Prefix { return tsnode.ULARange() }

// OrgPrefix returns the /80 organization prefix for an overlay IPv6 address.
func OrgPrefix(addr netip.Addr) (netip.Prefix, error) { return tsnode.OrgPrefix(addr) }

// ReservedSubnets returns every /64 inside the 6net ULA range reserved by genscale.
func ReservedSubnets() ([]ReservedSubnet, error) { return tsnode.ReservedSubnets() }

// ParseGrants validates wire-level config grants into Grants.
func ParseGrants(in []ConfigGrant) ([]Grant, error) { return tsnode.ParseGrants(in) }

// SourceFor returns the grant whose /80 matches dst.
func SourceFor(grants []Grant, dst netip.Addr) (Grant, error) { return tsnode.SourceFor(grants, dst) }

// HintDefaultRoute tells the underlying networking stack which interface carries
// the system default route (used on Darwin/iOS from NWPathMonitor; no-op on Linux).
func HintDefaultRoute(ifName string) { tsnode.HintDefaultRoute(ifName) }

// CleanUpInterface restores resolver configuration left behind by an unclean
// interface-mode daemon shutdown for the given product.
func CleanUpInterface(p ProductConfig) error { return tsnode.CleanUp(nil, p) }
