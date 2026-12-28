package egress

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"sync"
	"time"
)

// ServiceConfig is one entry of the config document's `services` array, reduced
// to what the egress wiring acts on. State is the mothership's word, not the
// node's: only an `approved` egress service is served, because approval is a
// human's decision and a compromised node cannot promote itself into an org's
// exit.
type ServiceConfig struct {
	Kind  string
	Org   string
	Port  int
	State string
}

// Config is everything StartServices needs, in two halves.
//
// The data half — Services and Addresses — is read straight off the node's
// config document. The seam half is filled by the connector with the real
// tsnet-backed implementations (cmd/connector), and left nil by the listener
// test, which never drives a CONNECT through a started relay and so never
// reaches Admit, Peers, Dial or Lookup.
type Config struct {
	// Services is the config document's `services` array.
	Services []ServiceConfig

	// Addresses maps an organization slug to this node's own overlay address in
	// that org. A relay listens on this address — its own, in the org that hosts
	// the service — never on a wildcard.
	Addresses map[string]string

	// Admit is the authoritative admit client, already pointed at the overlay
	// gateway and carrying this node's credential. Every relay shares it.
	Admit *AdmitClient

	// Peers builds the peer attribution for a relay bound to local. It mirrors
	// internal/gateway's Attributor (fix A): it returns the address the
	// connection actually came from, having verified the head attributes it to
	// the peer, and refuses anything else — never a substitute address.
	Peers func(local netip.Addr) PeerResolver

	// Dial opens the outbound connection to an internet-routable destination.
	// The relay forwards to the public internet ONLY (a grant to the
	// relay is not a grant to the LAN), so this is an ordinary dialler and not
	// the overlay netstack — an overlay address is meaningless on the internet,
	// and CheckResolved refuses the overlay's own ULA anyway.
	Dial func(ctx context.Context, network, addr string) (net.Conn, error)

	// Lookup resolves the destination hostname once per CONNECT.
	Lookup func(ctx context.Context, host string) ([]netip.Addr, error)

	// LiteralAllow is the org's allowlist entries that are IP literals; a bare
	// IP-literal CONNECT target is refused unless it is one of these.
	LiteralAllow []string
}

// ListenerFactory binds a listener on one explicit overlay address and port.
//
// Explicit per address, never a wildcard: a wildcard tsnet listener on a
// multi-address node answers on exactly one of them, chosen by netmap order.
// tsnode.Node implements this; the test fakes it, which is the
// whole reason the tsnet-shaped bind is behind an interface.
type ListenerFactory interface {
	Listen(addr netip.Addr, port uint16) (net.Listener, error)
}

// StartServices binds and serves every approved `egress` service in cfg, each
// on its own overlay address, and returns the relays so the caller can drain
// and Shutdown them on teardown.
//
// A declared-but-unapproved service is skipped in silence: it is not yet a
// relay anyone selected, and serving it would be the node approving its own
// exit. Any other kind is skipped too — this is the egress wiring, not the
// gateway's service directory.
//
// When ctx is cancelled every relay's listener is closed and its in-flight
// tunnels are force-closed, so the accept loop returns and the close reports
// drain; the caller then WaitIdles the returned relays so a byte count is not
// lost to exit.
//
// Every relay here lives and ends with the one ctx. A caller that has to end
// one of them and leave the others serving starts each with StartService.
func StartServices(ctx context.Context, cfg Config, factory ListenerFactory) ([]*Relay, error) {
	var relays []*Relay

	for _, svc := range cfg.Services {
		if svc.Kind != "egress" || svc.State != "approved" {
			continue
		}

		serving, err := StartService(cfg, factory, svc.Org, svc.Port)
		if err != nil {
			return relays, err
		}
		relays = append(relays, serving.Relay)

		go func() {
			<-ctx.Done()
			serving.Stop()
		}()
	}

	return relays, nil
}

// Serving is one relay that is bound and serving: the relay, and the listener
// it accepts on.
type Serving struct {
	Relay *Relay

	listener net.Listener
	stop     sync.Once

	// wait is how long Stop waits, where a test wants less than stopWait.
	wait time.Duration
}

// Stop closes the listener and every tunnel open through it, ends whatever
// the relay still had under way for a request, and returns once each tunnel
// has reported its close. Nothing answers at the address and port from then
// on, so they can be bound again as soon as Stop has returned.
//
// The wait for the reports has a limit, stopWait: a report has two seconds
// of its own, and whoever stops a relay, to apply a document or to end the
// node, is not kept longer than that by anything a request was doing.
func (s *Serving) Stop() {
	s.stop.Do(func() {
		_ = s.listener.Close()

		wait := s.wait
		if wait == 0 {
			wait = stopWait
		}
		ctx, cancel := context.WithTimeout(context.Background(), wait)
		defer cancel()
		_ = s.Relay.Shutdown(ctx)
	})
}

// stopWait is how long Stop waits for a relay's requests to end and its
// tunnels to report their close.
const stopWait = 5 * time.Second

// StartService binds and serves the one approved `egress` service cfg has in
// org on port, on this node's own address in that org.
//
// It is the caller that names the service, and cfg that says whether there is
// one: a service cfg does not hold, or holds in any state but `approved`, is
// refused, because serving it would be the node approving its own exit.
func StartService(cfg Config, factory ListenerFactory, org string, port int) (*Serving, error) {
	// Before anything is bound: a number that is not a port would be bound
	// as whatever its low sixteen bits spell.
	if port < 1 || port > 65535 {
		return nil, fmt.Errorf("egress: %d is not a port, so no egress service in org %q is served on it", port, org)
	}

	approved := false
	for _, svc := range cfg.Services {
		if svc.Kind == "egress" && svc.State == "approved" && svc.Org == org && svc.Port == port {
			approved = true
			break
		}
	}
	if !approved {
		return nil, fmt.Errorf("egress: no approved egress service in org %q on port %d", org, port)
	}

	raw, ok := cfg.Addresses[org]
	if !ok {
		return nil, fmt.Errorf(
			"egress: no overlay address for org %q, which hosts an approved egress service", org,
		)
	}
	addr, err := netip.ParseAddr(raw)
	if err != nil {
		return nil, fmt.Errorf("egress: address %q for org %q: %w", raw, org, err)
	}

	ln, err := factory.Listen(addr, uint16(port))
	if err != nil {
		return nil, fmt.Errorf("egress: listen on [%s]:%d: %w", addr, port, err)
	}

	relay := &Relay{
		Admit:        cfg.Admit,
		Dial:         cfg.Dial,
		Lookup:       cfg.Lookup,
		LiteralAllow: cfg.LiteralAllow,
	}
	if cfg.Peers != nil {
		relay.Peers = cfg.Peers(addr)
	}

	go func() {
		_ = relay.Serve(ln)
	}()

	return &Serving{Relay: relay, listener: ln}, nil
}
