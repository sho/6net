// Package product keeps install and runtime choices local to a client.
package product

import (
	"os"
	"path/filepath"
)

const DefaultLabel = "io.6net.connector"

// ProductConfig is trusted application configuration. Label determines the
// launchd plist and systemd service name. Start with Default and edit a copy.
type ProductConfig struct {
	Name, Label, ServiceUser          string
	StateDir, LogDir                  string
	TunName, StateDirEnv, NetDebugEnv string
	// RequireFilterEnv names the variable that, set to a yes, makes a
	// missing overlay ingress filter fatal for an interface-mode node in
	// every case (the --require-ingress-filter flag). Empty is no such
	// variable.
	RequireFilterEnv string
	// AllowUnfilteredEnv names the variable that, set to a yes, starts an
	// interface-mode node that has joined without the overlay ingress filter
	// where it cannot be installed, whatever is written down of how it last
	// ran (the --allow-unfiltered-interface flag). Empty is no such variable.
	AllowUnfilteredEnv string
}

func Default() ProductConfig {
	return ProductConfig{
		Name: "6net", Label: DefaultLabel, ServiceUser: "6net",
		StateDir: "/var/lib/6net", LogDir: "/var/log/6net",
		TunName: "6net0", StateDirEnv: "SIXNET_STATE_DIR", NetDebugEnv: "SIXNET_NET_DEBUG",
		RequireFilterEnv:   "SIXNET_REQUIRE_INGRESS_FILTER",
		AllowUnfilteredEnv: "SIXNET_ALLOW_UNFILTERED_INTERFACE",
	}
}

// Resolve is the configuration as the client uses it: the default when none
// was given, and the state directory as a plain path, which is the only kind
// that names one (state.ErrUncleanDir).
func (p ProductConfig) Resolve() ProductConfig {
	if p == (ProductConfig{}) {
		return Default()
	}
	if p.StateDir != "" {
		p.StateDir = filepath.Clean(p.StateDir)
	}
	return p
}

func (p ProductConfig) UserDir() string {
	p = p.Resolve()
	if dir := os.Getenv(p.StateDirEnv); dir != "" {
		return filepath.Clean(dir)
	}
	dir, err := os.UserConfigDir()
	if err != nil {
		dir = filepath.Join(os.Getenv("HOME"), ".config")
	}
	return filepath.Join(dir, p.Name)
}
