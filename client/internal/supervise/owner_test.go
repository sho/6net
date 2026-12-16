package supervise

import (
	"os"
	"path/filepath"
	"testing"
)

func TestOwnsState(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		o := Options{GOOS: goos, Root: t.TempDir(), StateDir: "/private/data & state", Interface: true, BinaryPath: "/usr/bin/6net"}.withDefaults()
		p, err := platformFor(o)
		if err != nil {
			t.Fatal(err)
		}
		unit, err := o.unit()
		if err != nil {
			t.Fatal(err)
		}
		file, err := p.render(unit)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Dir(p.unitPath), 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p.unitPath, []byte(file), 0644); err != nil {
			t.Fatal(err)
		}
		if ok, err := OwnsState(o); !ok || err != nil {
			t.Fatalf("%s: %v", goos, err)
		}
		o.StateDir = "/private/data"
		if ok, err := OwnsState(o); ok || err != nil {
			t.Fatalf("wrong directory matched: %v", err)
		}
	}
}
