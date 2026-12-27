package selfupdate

import (
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"syscall"
	"time"

	"github.com/sho/6net/client/internal/advert"
)

// A release is fetched by root, from an address the control plane named and
// from wherever that address redirects. Neither is a reason for root to send
// a request to a machine on its own network, so a release is fetched only
// from an address on the public internet: checked where the connection is
// made, after the name has been resolved, so that a name which resolves to an
// address nearby is refused like the address itself.

// public is the transport a release is fetched over. It uses no proxy: a
// proxy would make the connection in this machine's place, to an address this
// machine never saw.
var public http.RoundTripper = &http.Transport{
	DialContext: (&net.Dialer{
		Timeout:   30 * time.Second,
		KeepAlive: 30 * time.Second,
		Control:   publicOnly,
	}).DialContext,
	ForceAttemptHTTP2:     true,
	TLSHandshakeTimeout:   15 * time.Second,
	ResponseHeaderTimeout: 30 * time.Second,
	IdleConnTimeout:       30 * time.Second,
	MaxIdleConns:          4,
}

// publicOnly is the dialer's Control: it runs once a socket exists and before
// it connects, with the address the connection is about to be made to.
func publicOnly(_, address string, _ syscall.RawConn) error {
	to, err := netip.ParseAddrPort(address)
	if err != nil {
		return fmt.Errorf("not connecting to %q: not an address", address)
	}
	if !isPublic(to.Addr()) {
		return fmt.Errorf("not connecting to %s: a release is fetched only from a public address", to.Addr())
	}
	return nil
}

// Addresses that are no machine's on the public internet and that the
// standard library has no name for: "this network", the range carriers and
// overlays share, and what is reserved. And the two NAT64 prefixes, through
// which an IPv6-only machine reaches IPv4 ones: the well-known one is as
// public as the IPv4 address inside it, and the local-use one is local.
var (
	notPublic = []netip.Prefix{
		netip.MustParsePrefix("0.0.0.0/8"),
		netip.MustParsePrefix("100.64.0.0/10"),
		netip.MustParsePrefix("240.0.0.0/4"),
		netip.MustParsePrefix("64:ff9b:1::/48"),
	}
	nat64 = netip.MustParsePrefix("64:ff9b::/96")
)

// isPublic refuses loopback, link-local, private and unique-local addresses,
// multicast, the unspecified address, and the ranges in notPublic.
func isPublic(ip netip.Addr) bool {
	ip = ip.WithZone("").Unmap()
	if nat64.Contains(ip) {
		raw := ip.As16()
		ip = netip.AddrFrom4([4]byte(raw[12:]))
	}
	if !ip.IsValid() || ip.IsUnspecified() || ip.IsLoopback() || ip.IsPrivate() ||
		ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast() || ip.IsInterfaceLocalMulticast() || ip.IsMulticast() {
		return false
	}
	for _, prefix := range notPublic {
		if prefix.Contains(ip) {
			return false
		}
	}
	return true
}

// maxRedirects is how many times one fetch may be sent elsewhere.
const maxRedirects = 5

// redirects is every fetch's redirect policy, whatever client it is made
// with: each address a fetch is sent on to is held to advert.Redirect, and
// the connection to it to publicOnly like the first.
func redirects(request *http.Request, via []*http.Request) error {
	if len(via) > maxRedirects {
		return fmt.Errorf("redirected more than %d times", maxRedirects)
	}
	return advert.Redirect(request.URL)
}
