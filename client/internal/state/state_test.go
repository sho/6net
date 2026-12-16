package state

import (
	"os"
	"path/filepath"
	"testing"
)

func TestSaveNodeWritesOwnerOnlyFileInUnlistableDir(t *testing.T) {
	s := &Store{Dir: filepath.Join(t.TempDir(), "6net")}

	if err := s.SaveNode(enrolled()); err != nil {
		t.Fatalf("SaveNode: %v", err)
	}

	fi, err := os.Stat(filepath.Join(s.Dir, "node.json"))
	if err != nil {
		t.Fatalf("stat: %v", err)
	}
	if got := fi.Mode().Perm(); got != 0o600 {
		t.Fatalf("node.json mode = %o, want 600", got)
	}

	di, err := os.Stat(s.Dir)
	if err != nil {
		t.Fatalf("stat dir: %v", err)
	}
	if got := di.Mode().Perm(); got != 0o711 {
		t.Fatalf("dir mode = %o, want 711", got)
	}
}

func TestDefaultDirHonoursTheOverride(t *testing.T) {
	t.Setenv("SIXNET_STATE_DIR", "/tmp/explicit")

	if got := DefaultDir(); got != "/tmp/explicit" {
		t.Fatalf("DefaultDir = %q", got)
	}
}

func TestDefaultDirFallsBackToTheUserConfigDir(t *testing.T) {
	t.Setenv("SIXNET_STATE_DIR", "")
	t.Setenv("HOME", "/home/someone")
	t.Setenv("XDG_CONFIG_HOME", "")
	t.Setenv("AppData", `C:\Users\someone\AppData\Roaming`)

	cfg, err := os.UserConfigDir()
	if err != nil {
		t.Skipf("no user config dir on this platform: %v", err)
	}
	if got, want := DefaultDir(), filepath.Join(cfg, "6net"); got != want {
		t.Fatalf("DefaultDir = %q, want %q", got, want)
	}
}

func TestSaveNodeTightensAPreExistingDir(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "6net")
	if err := os.Mkdir(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if fi, err := os.Stat(dir); err != nil || fi.Mode().Perm() != 0o755 {
		t.Skipf("the umask here refuses a 0755 dir (%v, %v); nothing to tighten", fi, err)
	}

	s := &Store{Dir: dir}
	if err := s.SaveNode(enrolled()); err != nil {
		t.Fatalf("SaveNode: %v", err)
	}

	di, err := os.Stat(dir)
	if err != nil {
		t.Fatal(err)
	}
	if got := di.Mode().Perm(); got != 0o711 {
		t.Fatalf("dir mode = %o, want 711 — a pre-existing dir must be tightened, not left listable", got)
	}
}
