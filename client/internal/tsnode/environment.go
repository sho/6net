package tsnode

import (
	"os"
	"slices"
	"strings"

	"tailscale.com/envknob"

	"github.com/sho/6net/client/internal/sysenv"
)

// keptVariables are the variables a daemon in interface mode keeps of the
// environment it was started in, beside its program's own (FixEnvironment).
// Each is one the daemon itself reads while it runs, or that the supervisor sets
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
	// What systemd and launchd set for every service. Nothing here reads them.
	"USER", "INVOCATION_ID", "JOURNAL_STREAM", "SYSTEMD_EXEC_PID", "MEMORY_PRESSURE_WATCH", "MEMORY_PRESSURE_WRITE",
	"XPC_SERVICE_NAME", "XPC_FLAGS",
}

// FixEnvironment makes this process's environment the one a daemon in interface
// mode runs in: PATH is sysenv.Dirs, the locale is C, and of the rest there are
// keptVariables and those that own says are the program's. It answers the names
// of the others, sorted, without those of the locale.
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
// It is for a program whose whole job from here on is the daemon, and is called
// before anything else can be reading the environment. Like sysenv.Fix, it is not put back.
func FixEnvironment(own func(name string) bool) (dropped []string) {
	sysenv.FixPath()
	os.Setenv("LC_ALL", "C")
	var kept [][2]string
	for _, entry := range os.Environ() {
		name, value, named := strings.Cut(entry, "=")
		switch {
		case !named || name == "":
			// It has no name to be taken out by, and goes below.
		case name == "PATH" || name == "LC_ALL" || slices.Contains(keptVariables, name) || own(name):
			kept = append(kept, [2]string{name, value})
		default:
			envknob.Setenv(name, "")
			os.Unsetenv(name)
			if name != "LANG" && name != "LANGUAGE" && !strings.HasPrefix(name, "LC_") {
				dropped = append(dropped, name)
			}
		}
	}
	if len(os.Environ()) != len(kept) {
		os.Clearenv()
		for _, variable := range kept {
			os.Setenv(variable[0], variable[1])
		}
	}
	slices.Sort(dropped)
	return dropped
}
