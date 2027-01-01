package supervise

import (
	"fmt"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/sho/6net/client/internal/exitcodes"
)

// refusals are the exit codes systemd must not restart into: the connector
// said no, and it will say no again two seconds later. They are read from the
// exitcodes package rather than written out here so the unit and the exit
// vocabulary cannot drift apart. Temporary and Restart are deliberately
// absent — both mean "start me again".
var refusals = []int{
	exitcodes.Usage,
	exitcodes.EnrollRefused,
	exitcodes.MaterialExpired,
	exitcodes.CapverTooOld,
}

// systemdStopSeconds is how long systemd lets the daemon take to stop. It is
// longer than the daemon's own limits add up to (serve.StopLimit), with time
// over for putting the machine's routes and resolver back in interface mode.
//
// systemd allows the same again to ExecStopPost, and once more from telling it
// to end to killing it. So a stop in interface mode can take three times this,
// and an update waits longer than that (selfupdate.RestartTimeout).
const systemdStopSeconds = 35

// RenderSystemd renders the systemd service unit for u.
//
// network-online.target rather than network.target: the connector's first act
// is to reach the mothership, and network.target only promises the stack is
// configured, not routable.
//
// Restart=on-failure with RestartPreventExitStatus is the whole of the restart
// policy: a crash or a Temporary exit comes back after two seconds, the
// binary-swap Restart exit comes back as the new binary, a clean exit stays
// stopped — and a refusal (a revoked node, a stale enrollment, a binary too
// old) stays stopped too, rather than knocking on the mothership's door every
// two seconds forever.
//
// StartLimitIntervalSec=0 is no limit to how often it is started, so that a
// daemon whose error can pass goes on being started for as long as it takes,
// whatever limit the host has set for its services. A limit would be one more
// number to keep in step with RestartSec, which is the brake here.
//
// TimeoutStopSec is how long a stop may take before systemd kills the daemon
// (systemdStopSeconds), whatever the host allows its services.
//
// The hardening lines are the ordinary daemon minimum: no privilege
// escalation, a private /tmp, and a read-only system with exactly two
// directories carved back out — the state directory it must write and the log
// directory it writes into.
//
// An interface unit keeps the first two and loosens the rest, because the
// interface is root's work and so is the machine's DNS. It names no User=,
// since only root creates a network interface. It is ProtectSystem=true rather
// than strict or full: /usr and /boot stay read-only, but /etc stays writable
// (full would make /etc read-only too, by systemd.exec(5)), because on a host
// without systemd-resolved the overlay's DNS is a write to /etc/resolv.conf.
// It carves out no ReadWritePaths, because true leaves /var, and the state
// and log directories with it, writable. And it orders itself after
// NetworkManager and systemd-resolved, as tailscaled.service does, so the DNS
// manager it picks at start is talking to a resolver that is already up.
//
// It also runs `cleanup --interface` after every stop (ExecStopPost runs after
// a crash and a kill as well as a clean exit), so a daemon that died without
// closing does not leave the machine's DNS pointing at a resolver that is
// gone until its next start.
func RenderSystemd(u Unit) (string, error) {
	if err := u.validate(); err != nil {
		return "", err
	}
	// systemd does not load a unit that is not UTF-8: its LoadState is
	// "error", and the service never starts.
	for _, path := range []struct{ name, value string }{{"the state directory", u.StateDir}, {"the binary's path", u.BinaryPath}, {"the log directory", u.LogDir}} {
		if !utf8.ValidString(path.value) {
			return "", fmt.Errorf("supervise: %s, %q, is not UTF-8, and systemd does not load a unit that is not. Use one that is", path.name, path.value)
		}
	}
	// systemd reads a unit a line at a time, quotes or no quotes, so a path
	// with a line break in it makes a unit it will not load.
	for _, path := range []struct{ name, value string }{{"the state directory", u.StateDir}, {"the log directory", u.LogDir}} {
		if strings.ContainsAny(path.value, "\n\r") {
			return "", fmt.Errorf("supervise: %s, %q, has a line break in it, which a systemd unit cannot hold. Use one without", path.name, path.value)
		}
	}
	// The program is held to more than its arguments are. systemd 252, which
	// RHEL 9 and Debian 12 have, will not start a program whose path it had
	// to unquote ("Executable name contains special characters"), and one
	// with a `$` in its path is started under another name than its own.
	if what, bad := unstartable(u.BinaryPath); bad {
		return "", fmt.Errorf("supervise: the binary's path, %q, has %s in it, and systemd does not start a program from such a path. Put the binary at a path without", u.BinaryPath, what)
	}

	var b strings.Builder
	b.WriteString("[Unit]\n")
	b.WriteString("Description=" + u.Product.Resolve().Name + " connector (" + u.Label + ")\n")
	if u.Interface {
		b.WriteString("After=network-online.target NetworkManager.service systemd-resolved.service\n")
	} else {
		b.WriteString("After=network-online.target\n")
	}
	b.WriteString("Wants=network-online.target\n")
	b.WriteString("StartLimitIntervalSec=0\n")
	b.WriteString("\n")
	b.WriteString("[Service]\n")
	b.WriteString("Type=simple\n")
	b.WriteString("ExecStart=" + strings.Join(quoteCommand(u.args()), " ") + "\n")
	if u.Interface {
		b.WriteString("ExecStopPost=" + strings.Join(quoteCommand([]string{u.BinaryPath, "cleanup", "--interface"}), " ") + "\n")
	}
	b.WriteString("Restart=on-failure\n")
	b.WriteString("RestartPreventExitStatus=" + strings.Join(codes(refusals), " ") + "\n")
	b.WriteString("RestartSec=2\n")
	b.WriteString("TimeoutStopSec=" + strconv.Itoa(systemdStopSeconds) + "\n")
	if !u.Interface {
		b.WriteString("User=" + u.Product.Resolve().ServiceUser + "\n")
	}
	b.WriteString("NoNewPrivileges=true\n")
	// A /tmp of its own, unless that is where its state is kept: the daemon
	// would then be started on an empty directory, and the one that holds
	// its identity would be a directory only everybody else sees.
	if !u.stateInTmp() {
		b.WriteString("PrivateTmp=true\n")
	}
	if u.Interface {
		b.WriteString("ProtectSystem=true\n")
	} else {
		b.WriteString("ProtectSystem=strict\n")
		b.WriteString("ReadWritePaths=" + quoteWord(u.StateDir) + " " + quoteWord(u.LogDir) + "\n")
	}
	b.WriteString("\n")
	b.WriteString("[Install]\n")
	b.WriteString("WantedBy=multi-user.target\n")
	return b.String(), nil
}

// quoteWord renders s as one word of a systemd directive.
//
// systemd splits ExecStart and its space-separated path lists on whitespace,
// so a state directory named "/var/lib/6net node" would otherwise reach
// `serve` as two arguments — Usage, which the unit above prevents restarting,
// so the service stays down and nothing in it says why. A binary path with a
// space in it would name a program that does not exist.
//
// The answer is systemd's own C-style quoting: double quotes around the word,
// with backslashes and double quotes inside it escaped. It is applied only when
// the word actually needs it, so every path a real installation uses — and
// every golden unit — renders exactly as it did before.
//
// This is the whole of it for a word of a path list, and for the program a
// command line starts with: systemd takes a `$` in either as it stands. An
// argument of a command line is quoteArg's.
func quoteWord(s string) string {
	// systemd expands specifiers even inside quotes.
	s = strings.ReplaceAll(s, "%", "%%")
	if !strings.ContainsAny(s, " \t\n\r\v\f\"'\\") {
		return s
	}
	return `"` + strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(s) + `"`
}

// quoteArg renders s as one argument of a command line: quoteWord, with every
// `$` doubled.
//
// systemd puts an environment variable's value where an argument has
// `${NAME}`, quoted or not, or is `$NAME` and nothing else, and makes one `$`
// of `$$`. A state directory named "/srv/${site}/6net" written as it stands
// would start the daemon on "/srv//6net", and one named "/srv/a$$b" on
// "/srv/a$b". Doubled, each reaches `serve` as it was given.
//
// Only the arguments: systemd does none of this to the program a command line
// starts with, and would look for a file with two `$` in its name.
func quoteArg(s string) string {
	return quoteWord(strings.ReplaceAll(s, "$", "$$"))
}

// quoteCommand renders a command line's words: the program, then its
// arguments.
func quoteCommand(args []string) []string {
	out := make([]string, len(args))
	for i, a := range args {
		if i == 0 {
			out[i] = quoteWord(a)
		} else {
			out[i] = quoteArg(a)
		}
	}
	return out
}

// unstartable names the first character of a program's path that systemd does
// not take in the program of a command line: a quote of either kind, a
// backslash, a `$`, or a control character, a tab and a line break among
// them. A space is not one, nor a `%`.
func unstartable(path string) (string, bool) {
	for _, r := range path {
		switch {
		case r == '"':
			return `a double quote (")`, true
		case r == '\'':
			return "a single quote (')", true
		case r == '\\':
			return `a backslash (\)`, true
		case r == '$':
			return "a dollar sign ($)", true
		case unicode.IsControl(r):
			return fmt.Sprintf("a control character (%q)", r), true
		}
	}
	return "", false
}

// codes renders exit codes as the words systemd's directive expects.
func codes(cs []int) []string {
	out := make([]string, len(cs))
	for i, c := range cs {
		out[i] = strconv.Itoa(c)
	}
	return out
}
