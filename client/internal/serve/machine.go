package serve

import (
	"context"
	"net"
	"net/netip"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/forward"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/socks"
	"github.com/sho/6net/client/internal/tsnode"
)

// carrier is what the proxy and the shared ports need of the node.
type carrier interface {
	// DialPeer and not DialInOrg: where the proxy goes is chosen by whatever
	// program on this machine asked it, and this node's own addresses are
	// not among the places it may go (tsnode.Node.DialPeer).
	DialPeer(ctx context.Context, dst netip.AddrPort) (net.Conn, error)
	Listen(addr netip.Addr, port uint16) (net.Listener, error)
	WhoIs(ctx context.Context, remote netip.AddrPort, local netip.Addr) (tsnode.Peer, error)
	// Holds is whether an address is this node's own. A share is not carried
	// for the node itself (forward.Shares.Self).
	Holds(ctx context.Context, addr netip.Addr) (bool, error)
	// Ask is whether a peer's node answers, which a share asks as it is stopped
	// (forward.Shares.Ask).
	Ask(ctx context.Context, from, far netip.Addr) bool
}

// machine is what a node in userspace does for the machine it runs on: the
// SOCKS5 proxy (`--socks5`) and the ports it shares (`--forward-shares`).
// Neither is said to the server: no heartbeat names them.
type machine struct {
	proxy  *socks.Proxy
	shares *forward.Shares
}

// serveMachine starts the proxy, if there is to be one, and makes ready to
// carry the shared ports, if they are to be carried. The port the proxy holds
// is never carried, whoever shares it.
func serveMachine(opts Options, node carrier, logf func(format string, args ...any)) (*machine, error) {
	m := &machine{}
	var port uint16
	if opts.Socks5 != (socks.Spec{}) {
		proxy, err := socks.Start(opts.Socks5, node.DialPeer, logf)
		if err != nil {
			return nil, err
		}
		m.proxy, port = proxy, proxy.Port()
	}
	if opts.ForwardShares {
		m.shares = &forward.Shares{
			Listen:    node.Listen,
			Attribute: gateway.Attributor(node.WhoIs),
			Self:      node.Holds,
			Ask:       node.Ask,
			Log:       logf,
			Except:    port,
			Why:       "it is this node's own SOCKS5 port",
		}
	}
	return m, nil
}

// apply binds and unbinds the shared ports for a document. It is called on
// every document and on every unchanged poll, so a bind that failed is tried
// again, as a forward's is.
func (m *machine) apply(ctx context.Context, document *config.Document) {
	if m.shares != nil {
		m.shares.Apply(ctx, document)
	}
}

func (m *machine) stop() {
	if m.proxy != nil {
		m.proxy.Close()
	}
	if m.shares != nil {
		m.shares.Stop()
	}
}
