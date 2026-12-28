package serve

import (
	"cmp"
	"fmt"
	"slices"
	"strings"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/version"
)

// action is what a config document asks of this node's relays.
type action int

const (
	// noop is the answer nearly every document gets: an organization's
	// document is re-rendered whenever anything in it changes, and almost
	// nothing that changes is about this node's listeners.
	noop action = iota
	// rebind closes the listeners the document no longer names and binds the
	// ones it newly names. Every other listener is left as it is.
	rebind
	// stopAdvertising is the one action that leaves the relays alone. See
	// reconcile: the paths already up keep carrying traffic; what stops is
	// this node offering anything new.
	stopAdvertising
)

func (a action) String() string {
	switch a {
	case rebind:
		return "rebind"
	case stopAdvertising:
		return "stop advertising"
	default:
		return "nothing"
	}
}

// listener is one bound relay: this node's own address in the organization that
// hosts the service, and the port.
//
// All three fields, because all three are what egress.StartService binds on —
// it looks the address up by the service's org and listens on exactly that
// address and port. A re-granted address is as much a rebind as a new port, so
// a listener that compared only ports would call one of them nothing to do.
type listener struct {
	org     string
	address string
	port    int
}

// decision is an action and the listeners it is about: the ones to close and
// the ones to bind. Both are empty for every action but rebind, and either may
// be empty for a rebind.
type decision struct {
	do    action
	stop  []listener
	start []listener
}

func (d decision) String() string {
	if d.do != rebind {
		return d.do.String()
	}

	var parts []string
	if len(d.stop) > 0 {
		parts = append(parts, "close "+bound(d.stop))
	}
	if len(d.start) > 0 {
		parts = append(parts, "bind "+bound(d.start))
	}
	return strings.Join(parts, "; ")
}

// bound renders a set of listeners for a log line or a test failure.
func bound(listeners []listener) string {
	rendered := make([]string, 0, len(listeners))
	for _, l := range listeners {
		rendered = append(rendered, l.String())
	}
	return strings.Join(rendered, ", ")
}

func (l listener) String() string {
	return fmt.Sprintf("%s [%s]:%d", l.org, l.address, l.port)
}

// reconcile decides what this node's relays should be doing, given the
// document that just arrived and the listeners that are bound now, in the
// order approvedEgress puts them in.
//
// **The node never decides it is approved**. Approval
// is a person's, recorded by the mothership and delivered here in the document;
// a compromised node cannot promote itself into an organization's exit by
// deciding it was approved. So everything below reads the document and the
// relays' own state, and nothing else.
//
// The comparison is over the whole set, and the answer is about each listener
// by itself. A node holds services in as many organizations as it has grants,
// so a decision that watched a single service would answer "nothing to do" to
// a second organization's service being approved, withdrawn, re-ported or
// re-granted. And a listener is one organization's exit: the tunnels open
// through it are that organization's, and nobody withdrew them when another
// organization's service changed. So a listener the document still names, on
// the same address and port, is in neither list, and what is open through it
// carries on; a listener it no longer names is closed, with its tunnels.
//
// The capver floor is checked first and answers stopAdvertising rather than
// closing anything: a binary below the mothership's floor is one that must not
// take on anything NEW, and tearing down the paths that are already carrying
// traffic would turn "this connector is out of date" into an outage. It is the
// one answer that is about the whole node rather than about its services, which
// is why it names no listeners.
//
// This is pure on purpose: it is the whole of the policy, and the goroutines,
// listeners and shutdowns that carry it out are in serve's apply, where they
// cannot be reasoned about at a glance.
func reconcile(document *config.Document, now []listener) decision {
	if document.CapverFloor > version.NodeCapver {
		return decision{do: stopAdvertising}
	}

	approved := approvedEgress(document)

	var stop, start []listener
	for _, l := range now {
		if !slices.Contains(approved, l) {
			stop = append(stop, l)
		}
	}
	for _, l := range approved {
		if !slices.Contains(now, l) {
			start = append(start, l)
		}
	}

	if len(stop) == 0 && len(start) == 0 {
		return decision{do: noop}
	}
	return decision{do: rebind, stop: stop, start: start}
}

// approvedEgress is every listener this node is to bind: one per approved
// egress service, on this node's address in the organization that hosts it.
//
// The whole list is read rather than its first entry: a node can hold services
// in more than one organization and in more than one state, and reading only
// the first would make what this node serves depend on the order the renderer
// happened to write. A service in any state but `approved` is not one — a
// declared service is a request nobody has answered yet.
//
// The addresses come off the document's grants exactly as egress.NewConfig
// builds them, so a listener compared here is the one StartService binds. The
// result is sorted and holds each listener once, so the same set rendered in
// a different order is the same set and not a rebind.
func approvedEgress(document *config.Document) []listener {
	addresses := make(map[string]string, len(document.Grants))
	for _, grant := range document.Grants {
		addresses[grant.Org] = grant.Address
	}

	var listeners []listener
	for _, service := range document.Services {
		if service.Kind != "egress" || service.State != "approved" {
			continue
		}
		listeners = append(listeners, listener{
			org:     service.Org,
			address: addresses[service.Org],
			port:    service.Port,
		})
	}

	slices.SortFunc(listeners, inOrder)
	return slices.Compact(listeners)
}

// inOrder is the one order listeners are kept in.
func inOrder(a, b listener) int {
	return cmp.Or(
		cmp.Compare(a.org, b.org),
		cmp.Compare(a.address, b.address),
		cmp.Compare(a.port, b.port),
	)
}
