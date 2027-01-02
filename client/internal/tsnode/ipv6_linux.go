package tsnode

import (
	"errors"
	"os"
	"strings"

	"tailscale.com/types/logger"
	"tailscale.com/util/linuxfw"
)

// newInterfaces is whether an interface that is made from here on has its IPv6
// turned off. It is held in a variable so that a test can name a file of its own.
var newInterfaces = "/proc/sys/net/ipv6/conf/default/disable_ipv6"

// noIPv6 is why this system's IPv6 cannot be used, as the router asks the kernel, or
// nil. The router asks about the system as it is, and the overlay's interface is yet
// to be made, so what a new one starts with is asked too.
func noIPv6() error {
	if err := linuxfw.CheckIPv6(logger.Discard); err != nil {
		return err
	}
	if set, err := os.ReadFile(newInterfaces); err == nil && strings.TrimSpace(string(set)) != "0" {
		return errors.New("disable_ipv6 is set for new interfaces (net.ipv6.conf.default.disable_ipv6)")
	}
	return nil
}
