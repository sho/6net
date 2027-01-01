package tsnode

import (
	"testing"
	"testing/synctest"

	"tailscale.com/net/netmon"
	"tailscale.com/util/eventbus"
	"tailscale.com/wgengine/router"
)

// The router is told of each rule that is deleted, in turn, and of no port.
func TestTheRoutersBusCarriesDeletedRulesAndNoPorts(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		main := eventbus.New()
		defer main.Close()
		own, closeOwn := routerBus(main)

		var rules []netmon.RuleDeleted
		ports := 0
		at := own.Client("router")
		eventbus.SubscribeFunc(at, func(rule netmon.RuleDeleted) { rules = append(rules, rule) })
		eventbus.SubscribeFunc(at, func(router.PortUpdate) { ports++ })

		from := main.Client("engine")
		deleted, port := eventbus.Publish[netmon.RuleDeleted](from), eventbus.Publish[router.PortUpdate](from)
		// Somebody else is told of the ports, so that they are published at all.
		heard := 0
		eventbus.SubscribeFunc(main.Client("another"), func(router.PortUpdate) { heard++ })
		want := []netmon.RuleDeleted{{Table: 52, Priority: 5170}, {Table: 254, Priority: 5110}}
		for _, rule := range want {
			port.Publish(router.PortUpdate{UDPPort: 1, EndpointNetwork: "udp6"})
			deleted.Publish(rule)
		}
		synctest.Wait()
		if len(rules) != 2 || rules[0] != want[0] || rules[1] != want[1] {
			t.Errorf("the router is told of the rules %v, want %v", rules, want)
		}
		if heard != 2 || ports != 0 {
			t.Errorf("of 2 ports the router is told of %d, and another of %d", ports, heard)
		}

		// Closed, it takes nothing more, and main goes on.
		closeOwn()
		deleted.Publish(want[0])
		port.Publish(router.PortUpdate{UDPPort: 1, EndpointNetwork: "udp6"})
		synctest.Wait()
		if len(rules) != 2 || heard != 3 {
			t.Errorf("after the close the router has been told of %d rules and another of %d ports, want 2 and 3", len(rules), heard)
		}
	})
}
