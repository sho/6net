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
// overlays share, the ranges set aside for protocols, benchmarks and
// documentation, what is reserved, and the site-local and local-use NAT64
// prefixes of IPv6.
var notPublic = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"),
	netip.MustParsePrefix("100.64.0.0/10"),
	netip.MustParsePrefix("192.0.0.0/24"),
	netip.MustParsePrefix("192.0.2.0/24"),
	netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("198.51.100.0/24"),
	netip.MustParsePrefix("203.0.113.0/24"),
	netip.MustParsePrefix("240.0.0.0/4"),
	netip.MustParsePrefix("64:ff9b:1::/48"),
	netip.MustParsePrefix("2001:db8::/32"),
	netip.MustParsePrefix("3fff::/20"),
	netip.MustParsePrefix("fec0::/10"),
}

// Ways of writing an IPv4 address inside an IPv6 one. A machine or a relay
// that understands the form delivers to the IPv4 address, so such an address
// is as public as every IPv4 address it carries: the well-known NAT64 prefix,
// the IPv4-compatible and IPv4-translated forms, 6to4, and Teredo, which
// carries its server's address and, inverted, its client's.
var carriers = []struct {
	prefix netip.Prefix
	// carried gives the IPv4 addresses inside an address of the prefix.
	carried func(raw [16]byte) [][4]byte
}{
	{netip.MustParsePrefix("64:ff9b::/96"), func(raw [16]byte) [][4]byte { return [][4]byte{[4]byte(raw[12:])} }},
	{netip.MustParsePrefix("::/96"), func(raw [16]byte) [][4]byte { return [][4]byte{[4]byte(raw[12:])} }},
	{netip.MustParsePrefix("::ffff:0:0:0/96"), func(raw [16]byte) [][4]byte { return [][4]byte{[4]byte(raw[12:])} }},
	{netip.MustParsePrefix("2002::/16"), func(raw [16]byte) [][4]byte { return [][4]byte{[4]byte(raw[2:6])} }},
	{netip.MustParsePrefix("2001::/32"), func(raw [16]byte) [][4]byte {
		return [][4]byte{[4]byte(raw[4:8]), {^raw[12], ^raw[13], ^raw[14], ^raw[15]}}
	}},
}

// isPublic refuses loopback, link-local, private and unique-local addresses,
// multicast, the unspecified address, the ranges in notPublic, and an IPv6
// address that carries an IPv4 address it would refuse.
func isPublic(ip netip.Addr) bool {
	ip = ip.WithZone("").Unmap()
	if !ip.IsValid() || ip.IsUnspecified() || ip.IsLoopback() || ip.IsPrivate() ||
		ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast() || ip.IsInterfaceLocalMulticast() || ip.IsMulticast() {
		return false
	}
	for _, prefix := range notPublic {
		if prefix.Contains(ip) {
			return false
		}
	}
	if ip.Is6() {
		for _, carrier := range carriers {
			if !carrier.prefix.Contains(ip) {
				continue
			}
			for _, inside := range carrier.carried(ip.As16()) {
				if !isPublic(netip.AddrFrom4(inside)) {
					return false
				}
			}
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
