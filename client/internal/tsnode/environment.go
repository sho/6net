package tsnode

import (
	"os"
	"slices"
	"strings"

	"tailscale.com/envknob"

	"github.com/sho/6net/client/internal/product"
	"github.com/sho/6net/client/internal/sysenv"
)

// keptVariables are the variables a daemon in interface mode keeps of the
// environment it was started in, beside its program's own (SettleEnvironment).
// Each is one the client itself reads while it runs, or that the supervisor sets
// for every service, and none tells a command of the system's what to do.
var keptVariables = []string{
	// The proxy the overlay's control and relay connections go through.
	"HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY",
	"http_proxy", "https_proxy", "no_proxy", "all_proxy",
	// Where Go looks for the certificates it trusts.
	"SSL_CERT_FILE", "SSL_CERT_DIR",
	// The time zone of the log's lines.
	"TZ",
	// Go's own, which it reads as the program starts, and the first again
	// whenever it changes.
	"GODEBUG", "GOGC", "GOMAXPROCS", "GOMEMLIMIT", "GOTRACEBACK",
	// The port of the proxy that egress.RunProxy serves (enroll.VarProxyPort).
	"OVERLAY_PROXY_PORT",
	// What systemd and launchd set for every service, kept so that they are not
	// named at every start. The client reads none. On macOS the engine looks in
	// XPC_SERVICE_NAME for the names of Tailscale's own apps, which no service
	// of this client's has.
	"USER", "INVOCATION_ID", "JOURNAL_STREAM", "SYSTEMD_EXEC_PID", "MEMORY_PRESSURE_WATCH", "MEMORY_PRESSURE_WRITE",
	"XPC_SERVICE_NAME", "XPC_FLAGS",
}

// KeptVariables are the names SettleEnvironment keeps for a program with
// product p beside those it is given, sorted: keptVariables, and the variable p
// names that the node reads itself as it starts.
func KeptVariables(p product.ProductConfig) []string {
	names := slices.Clone(keptVariables)
	if debug := p.Resolve().NetDebugEnv; debug != "" {
		names = append(names, debug)
	}
	slices.Sort(names)
	return slices.Compact(names)
}

// SettleEnvironment makes this process's environment the one a node in interface
// mode runs in: sysenv.Env, and of what was there KeptVariables and own, by exact
// name. It answers the names of the others, sorted, without those of the locale.
// See sixnet.SettleEnvironment for what it promises a program.
//
// A node sets one of the engine's variables itself as it starts
// (quietLibrary), and one more while its engine is made (TS_LOGS_DIR), so this
// comes before the node.
//
// The engine starts the system's commands as root with the process's whole
// environment, and gives no way to hand them another. It reads variables of its
// own too (TS_*), some of which choose the commands it runs: which firewall it
// writes to (TS_DEBUG_FIREWALL_MODE), and whether routes are set by a command
// (TS_DEBUG_USE_IP_COMMAND). Most of those it has read before main runs, so each
// name that goes is set to nothing through the engine first (envknob.Setenv),
// which then has it as one that was never set. That does not reach what the
// engine holds as a number or asks once as it is loaded: TS_DEBUG_MAP,
// TS_DEBUG_MAGICSOCK_RING_BUFFER_MAX_SIZE_BYTES, TS_DEBUG_FILTER_RATE_LIMIT_LOGS
// and TS_DEBUG_NETSTACK_LEAK_MODE, and NLDEBUG of the netlink library, which are
// about what is logged and what is kept for debugging, and TS_DEBUG_CONTROL_FLAGS,
// whose words the engine sends the control plane with each request for the map.
//
// Everything is taken out at once and what is kept is set again, which is the one
// way that also takes out an entry with no name, or with no "=". In between there
// is no environment at all. Like sysenv.Fix, it is not put back.
func SettleEnvironment(p product.ProductConfig, own ...string) (dropped []string) {
	settled := sysenv.Env()
	names := append(KeptVariables(p), own...)
	for _, entry := range os.Environ() {
		name, _, named := strings.Cut(entry, "=")
		switch {
		case !named || name == "" || name == "PATH" || name == "LC_ALL":
		case slices.Contains(names, name):
			settled = append(settled, entry)
		default:
			envknob.Setenv(name, "")
			if name != "LANG" && name != "LANGUAGE" && !strings.HasPrefix(name, "LC_") {
				dropped = append(dropped, name)
			}
		}
	}
	os.Clearenv()
	for _, entry := range settled {
		name, value, _ := strings.Cut(entry, "=")
		os.Setenv(name, value)
	}
	slices.Sort(dropped)
	return dropped
}
