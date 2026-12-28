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
}

func Default() ProductConfig {
	return ProductConfig{
		Name: "6net", Label: DefaultLabel, ServiceUser: "6net",
		StateDir: "/var/lib/6net", LogDir: "/var/log/6net",
		TunName: "6net0", StateDirEnv: "SIXNET_STATE_DIR", NetDebugEnv: "SIXNET_NET_DEBUG",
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
