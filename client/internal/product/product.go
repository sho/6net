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

func (p ProductConfig) Resolve() ProductConfig {
	if p == (ProductConfig{}) {
		return Default()
	}
	return p
}

func (p ProductConfig) UserDir() string {
	p = p.Resolve()
	if dir := os.Getenv(p.StateDirEnv); dir != "" {
		return dir
	}
	dir, err := os.UserConfigDir()
	if err != nil {
		dir = filepath.Join(os.Getenv("HOME"), ".config")
	}
	return filepath.Join(dir, p.Name)
}
