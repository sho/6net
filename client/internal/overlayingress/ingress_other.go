//go:build !linux

package overlayingress

import (
	"net/netip"
	"os"
)

// Supported says whether this system has the filter at all.
const Supported = false

// Filter is nothing here.
type Filter struct{}

// Install does nothing and reports no filter and no error.
func Install(string, netip.Prefix, func(string, ...any)) (*Filter, error) { return nil, nil }

// Retry does nothing and returns no filter.
func Retry(string, netip.Prefix, func(string, ...any), error) *Filter { return nil }

// Watch does nothing.
func (*Filter) Watch(func(State)) {}

// State is always the zero State.
func (*Filter) State() State { return State{} }

// Hold does nothing.
func (*Filter) Hold(*os.File) error { return nil }

// Descriptors are none.
func (*Filter) Descriptors() (tun, owner, above int) { return -1, -1, -1 }

// Close does nothing.
func (*Filter) Close() error { return nil }

// Remove does nothing.
func Remove(string) error { return nil }

// Check finds nothing to refuse.
func Check(string) error { return nil }
