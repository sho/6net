package tsnode

import (
	"bytes"
	"encoding/json"
	"os"
	"os/exec"
	"slices"
	"strings"
	"testing"

	"tailscale.com/envknob"
)

// asAProgram names the variable that has this test's binary fix its environment
// and say what came of it, as a program that is started in the environment it is
// given: the engine reads its own variables before main runs.
const asAProgram = "SIXNET_TEST_ENVIRONMENT"

// settled is what that program says.
type settled struct {
	Dropped, Environ []string
	UsesIPCommand    bool
	FirewallMode     string
}

// The engine's package has asked for this one by the time main runs.
var usesIPCommand = envknob.RegisterBool("TS_DEBUG_USE_IP_COMMAND")

func TestTheEnvironmentAsAProgram(t *testing.T) {
	if os.Getenv(asAProgram) == "" {
		t.Skip("run by startedIn")
	}
	// The fixtures this binary is built with set these as they are loaded
	// (tsnodetest), which no program but a test does.
	for _, name := range []string{"TS_DISABLE_PORTMAPPER", "TS_NO_LOGS_NO_SUPPORT"} {
		envknob.Setenv(name, "")
		os.Unsetenv(name)
	}
	if os.Getenv(asAProgram) == "fixed" {
		dropped := FixEnvironment(func(name string) bool { return strings.HasPrefix(name, "SIXNET_") })
		json.NewEncoder(os.Stderr).Encode(settled{dropped, os.Environ(), usesIPCommand(), envknob.String("TS_DEBUG_FIREWALL_MODE")})
		return
	}
	json.NewEncoder(os.Stderr).Encode(settled{nil, os.Environ(), usesIPCommand(), envknob.String("TS_DEBUG_FIREWALL_MODE")})
}

// startedIn starts a program in environment, and answers what it says.
func startedIn(t *testing.T, how string, environment ...string) settled {
	t.Helper()
	cmd := exec.Command(os.Args[0], "-test.run", "^TestTheEnvironmentAsAProgram$")
	cmd.Env = append(environment, asAProgram+"="+how)
	var said bytes.Buffer
	cmd.Stderr = &said
	if err := cmd.Run(); err != nil {
		t.Fatalf("%v: %s", err, &said)
	}
	var got settled
	if err := json.Unmarshal(said.Bytes(), &got); err != nil {
		t.Fatalf("%v: %q", err, &said)
	}
	slices.Sort(got.Environ)
	return got
}

// A daemon in interface mode keeps the variables that are written here in full,
// with what they hold, and of the others nothing: not what a command of the
// system's is steered by, not an entry with no name, and not one with no "=".
func TestADaemonKeepsTheVariablesItKnows(t *testing.T) {
	kept := []string{
		"ALL_PROXY", "GODEBUG", "GOGC", "GOMAXPROCS", "GOMEMLIMIT", "GOTRACEBACK", "HTTPS_PROXY", "HTTP_PROXY", "INVOCATION_ID", "JOURNAL_STREAM",
		"MEMORY_PRESSURE_WATCH", "MEMORY_PRESSURE_WRITE", "NO_PROXY", "SSL_CERT_DIR", "SSL_CERT_FILE", "SYSTEMD_EXEC_PID", "TZ", "USER", "XPC_FLAGS", "XPC_SERVICE_NAME",
		"all_proxy", "http_proxy", "https_proxy", "no_proxy",
	}
	if got := slices.Sorted(slices.Values(keptVariables)); !slices.Equal(got, kept) {
		t.Fatalf("a daemon keeps %q, want %q", got, kept)
	}
	goes := []string{
		"BASH_ENV", "DBUS_SYSTEM_BUS_ADDRESS", "ENV", "HOME", "IPTABLES_LIB_DIR", "LD_LIBRARY_PATH", "LD_PRELOAD", "MODPROBE_OPTIONS", "SSLKEYLOGFILE",
		"SYSTEMD_BUS_ADDRESS", "TMPDIR", "TS_DEBUG_FIREWALL_MODE", "TS_DEBUG_USE_IP_COMMAND", "XTABLES_LIBDIR", "godebug",
	}
	// The values are what each may hold without the program ending on it.
	values := map[string]string{"GODEBUG": "netdns=go", "GOGC": "100", "GOMAXPROCS": "2", "GOMEMLIMIT": "1GiB", "GOTRACEBACK": "all", "TS_DEBUG_USE_IP_COMMAND": "true", "TS_DEBUG_FIREWALL_MODE": "nftables", "LD_PRELOAD": "", "XPC_FLAGS": "0x2", "LD_LIBRARY_PATH": "/nowhere"}
	var given []string
	want := []string{"LC_ALL=C", "PATH=/usr/bin:/bin:/usr/sbin:/sbin:/run/current-system/sw/bin", asAProgram + "=fixed", "SIXNET_ANY=own"}
	for _, name := range slices.Concat(kept, goes) {
		value, known := values[name]
		if !known {
			value = "a=b c"
		}
		given = append(given, name+"="+value)
		if slices.Contains(kept, name) {
			want = append(want, name+"="+value)
		}
	}
	// Out of order, since what it names is sorted.
	slices.Reverse(given)
	given = append(given, "PATH=/somebody/elses:/usr/bin", "SIXNET_ANY=own", "LANG=de_DE.UTF-8", "LANGUAGE=de", "LC_ALL=de_DE.UTF-8", "LC_MESSAGES=de_DE.UTF-8", "=nameless", "no value")
	slices.Sort(want)

	got := startedIn(t, "fixed", given...)
	if !slices.Equal(got.Environ, want) {
		t.Errorf("the environment is\n%q, want\n%q", got.Environ, want)
	}
	if !slices.Equal(got.Dropped, goes) {
		t.Errorf("it names\n%q, want\n%q", got.Dropped, goes)
	}
	if got := startedIn(t, "fixed", "PATH=/usr/bin", "LANG=C.UTF-8", "TZ=UTC"); len(got.Dropped) != 0 {
		t.Errorf("with nothing to drop it names %q", got.Dropped)
	}
}

// What the engine read of its own variables before main ran is taken back in it.
func TestADaemonTakesBackWhatTheEngineHasRead(t *testing.T) {
	given := []string{"PATH=/usr/bin", "TS_DEBUG_USE_IP_COMMAND=true", "TS_DEBUG_FIREWALL_MODE=nftables"}
	if was := startedIn(t, "as it is", given...); !was.UsesIPCommand || was.FirewallMode != "nftables" {
		t.Fatalf("the engine reads %+v of %q: the test shows nothing", was, given)
	}
	if now := startedIn(t, "fixed", given...); now.UsesIPCommand || now.FirewallMode != "" {
		t.Errorf("the engine has %+v once the environment is fixed", now)
	}
}
