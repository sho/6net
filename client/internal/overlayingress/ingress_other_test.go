//go:build !linux

package overlayingress

import (
	"net/netip"
	"testing"
)

// Off Linux there is no filter, and asking for one is not an error.
func TestThereIsNoFilterOffLinux(t *testing.T) {
	if Supported {
		t.Fatal("Supported is true")
	}
	f, err := Install("utun4", netip.MustParsePrefix("fd06:6e7::/48"), nil)
	if f != nil || err != nil {
		t.Fatalf("Install = %v, %v, want nil, nil", f, err)
	}
	if got := f.State(); got != (State{}) {
		t.Fatalf("State = %+v, want zero", got)
	}
	if err := f.Close(); err != nil {
		t.Fatalf("Close = %v", err)
	}
	if err := Remove("utun4"); err != nil {
		t.Fatalf("Remove = %v", err)
	}
}
