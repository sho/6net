package tsnode

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The overlay's interface is a new one, so a system that turns IPv6 off on new
// interfaces alone cannot have the overlay's addresses either.
func TestIPv6TurnedOffForNewInterfacesIsSaid(t *testing.T) {
	was := newInterfaces
	t.Cleanup(func() { newInterfaces = was })
	newInterfaces = filepath.Join(t.TempDir(), "disable_ipv6")
	if err := noIPv6(); err != nil {
		t.Skipf("this system's IPv6 cannot be used: %v", err)
	}
	for value, off := range map[string]bool{"0\n": false, "1\n": true} {
		if err := os.WriteFile(newInterfaces, []byte(value), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := noIPv6(); (err != nil) != off || off && !strings.Contains(err.Error(), "net.ipv6.conf.default.disable_ipv6") {
			t.Errorf("with %q: %v, want it said: %t", value, err, off)
		}
	}
}
