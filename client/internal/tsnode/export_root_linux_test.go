//go:build linux && interface_root

package tsnode

import "os"

// What the root tests are asked by the environment, read as the process
// starts: clean-up's own tests make the environment the program's, and leave
// it so.
var (
	// JoinAsked is OVERLAY_INGRESS_JOIN: this machine is thrown away, and a
	// node may start in interface mode on it.
	JoinAsked = os.Getenv("OVERLAY_INGRESS_JOIN") != ""
	// NoTablesHere is OVERLAY_INGRESS_NO_NFTABLES: this kernel has no
	// nf_tables.
	NoTablesHere = os.Getenv("OVERLAY_INGRESS_NO_NFTABLES") != ""
)

// IngressDescriptors are the numbers a node holds its overlay interface's
// file and its filter's socket at, for the root tests: the interface's file
// as the engine opened it, the socket that owns the filter's second table,
// and the interface's file as the filter keeps it above that socket
// (overlayingress.Filter.Hold). Each is -1 where there is none.
func (n *Node) IngressDescriptors() (tun, owner, above int) {
	if n == nil || n.ingress == nil {
		return -1, -1, -1
	}
	return n.ingress.filter.Descriptors()
}
