package tsnode

import (
	"errors"
	"fmt"
)

// ErrNoIPv6 is a first join in interface mode refused on a system whose IPv6 cannot
// be used. The overlay is IPv6 only, so the node would have no address on its
// interface. The refusal comes before the head is asked, so the key is unspent.
//
// A node that has joined is not refused: it starts, and ends with
// ErrNoOverlayAddress until the address can be there.
var ErrNoIPv6 = errors.New("interface mode is refused")

// CheckIPv6 says whether the overlay's addresses can be on an interface of this
// system: nil where they can, and where the system is not asked, which is any but
// Linux. It reads what the system says. Only where the system has no IPv6 routing rule
// at all does it add one, which takes root, and take it out again.
func CheckIPv6() error {
	if err := checkIPv6(); err != nil {
		return fmt.Errorf("this system's IPv6 cannot be used: %w", err)
	}
	return nil
}

// checkIPv6 is held in a variable so that a test can stand in a system without IPv6.
var checkIPv6 = noIPv6

// needIPv6 refuses a first join in interface mode where there is no IPv6 to join
// with. A start with no key has the engine's state (checkJoin). A node whose engine
// has written its state may have been registered with its key already, so it is not
// one that has its first join before it, and neither is one that is known to have run
// in this mode.
func needIPv6(opts Options) error {
	if opts.RanOnInterface || hasState(opts.Dir) {
		return nil
	}
	if err := CheckIPv6(); err != nil {
		name := opts.Product.Resolve().Name
		return fmt.Errorf("tsnode: %w: %w. The overlay is IPv6 only. Nothing was asked of the head, and the enrollment is unspent. "+
			"Make this system's IPv6 usable and join again, or join with --userspace, and start it with `%s serve --userspace` every time after",
			ErrNoIPv6, err, name)
	}
	return nil
}
