package tsnode

import (
	"tailscale.com/types/logger"
	"tailscale.com/util/linuxfw"
)

// noIPv6 is why this system's IPv6 cannot be used, as the router asks the kernel, or
// nil.
func noIPv6() error { return linuxfw.CheckIPv6(logger.Discard) }
