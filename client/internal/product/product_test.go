package product

import "testing"

// A state directory is a plain path wherever a product's configuration is
// read: the daemon's lock, its files and the unit that starts it are then
// one directory by one name, and none of them is handed a path another of
// them would read differently.
func TestTheStateDirectoryIsResolvedAsAPlainPath(t *testing.T) {
	for given, want := range map[string]string{
		"/var/lib/6net":        "/var/lib/6net",
		"/var/lib/6net/":       "/var/lib/6net",
		"/var/lib/x/../6net":   "/var/lib/6net",
		"/var//lib/./6net/.":   "/var/lib/6net",
		"/var/lib/6net/../../": "/var",
	} {
		p := Default()
		p.StateDir = given
		if got := p.Resolve().StateDir; got != want {
			t.Errorf("Resolve of %q = %q, want %q", given, got, want)
		}
		t.Setenv(p.StateDirEnv, given)
		if got := p.UserDir(); got != want {
			t.Errorf("UserDir with %s=%q = %q, want %q", p.StateDirEnv, given, got, want)
		}
	}
	// No directory given is none, not the one the command was run in.
	p := Default()
	p.StateDir = ""
	if got := p.Resolve().StateDir; got != "" {
		t.Errorf("Resolve of no state directory = %q", got)
	}
	if got := (ProductConfig{}).Resolve(); got != Default() {
		t.Errorf("Resolve of no configuration = %+v, want the default", got)
	}
}
