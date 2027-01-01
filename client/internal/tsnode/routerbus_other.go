//go:build !linux

package tsnode

import "tailscale.com/util/eventbus"

// routerBus is main: the OS router takes nothing from it here.
func routerBus(main *eventbus.Bus) (*eventbus.Bus, func()) { return main, func() {} }
