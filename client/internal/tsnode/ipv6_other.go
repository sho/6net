//go:build !linux

package tsnode

// noIPv6 is asked of Linux alone.
func noIPv6() error { return nil }
