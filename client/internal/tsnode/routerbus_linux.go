package tsnode

import (
	"tailscale.com/net/netmon"
	"tailscale.com/util/eventbus"
)

// routerBus is an event bus for the OS router alone, and what closes it. Of
// what is published on main it carries the one thing the router acts on in
// interface mode: that a policy routing rule was deleted, which the router puts
// back if it is its own.
//
// The engine's router also takes the ports the node listens on, for the
// packet-filter rules it opens them with. Interface mode adds none
// (interfacePrefs). The router takes them under the lock that its Close holds
// while it waits for its subscriptions to end, and so it is not sent them.
//
// The router is closed first, then this, then main.
func routerBus(main *eventbus.Bus) (*eventbus.Bus, func()) {
	own := eventbus.New()
	deleted := eventbus.Publish[netmon.RuleDeleted](own.Client("tsnode-router"))
	from := main.Client("tsnode-router")
	eventbus.SubscribeFunc(from, func(rule netmon.RuleDeleted) { deleted.Publish(rule) })
	return own, func() {
		from.Close()
		own.Close()
	}
}
