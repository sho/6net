package supervise

import (
	"encoding/xml"
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"
)

// RenderLaunchd renders the launchd daemon plist for u.
//
// KeepAlive is SuccessfulExit=false: launchd restarts the job on any non-zero
// exit — which keeps the binary-swap restart working without the node asking
// anyone's permission — and leaves a clean exit alone.
//
// This is weaker than the systemd unit, and the gap is a documented platform
// limitation, not an oversight. launchd's KeepAlive has no exit-code
// allowlist: SuccessfulExit and Crashed are the whole vocabulary, so there is
// no way to say "and never come back from a 3". A refused node on darwin is
// therefore restarted anyway; ThrottleInterval is the only brake available,
// and it holds the loop to one attempt every 30 seconds rather than launchd's
// default 10. Linux is the real server platform — the systemd unit stops a
// refusal outright — and darwin is for a developer's machine, where the loop
// is visible and short-lived.
//
// RunAtLoad brings it up at boot. ProcessType Interactive runs the connector
// in the class apps run in, because a person is waiting on every packet it
// carries. Background ran it at priority 4, the throttled class: under a
// loaded Mac it went minutes without a core, and ipnlocal's watchdog
// panicked on locks held by goroutines that were runnable but never ran
// (T-450). Unset would mean Standard, priority 20, still below the agents and
// builds it competes with.
//
// ExitTimeOut is how long a stop may take before launchd kills the daemon
// (launchdStopSeconds).
func RenderLaunchd(u Unit) (string, error) {
	if err := u.validate(); err != nil {
		return "", err
	}
	// A property list is XML, which has no way to write most control
	// characters or text that is not UTF-8: escapeXML puts U+FFFD where one
	// was, and the daemon would be started on a directory of another name.
	for _, path := range []struct{ name, value string }{{"the state directory", u.StateDir}, {"the binary's path", u.BinaryPath}, {"the log directory", u.LogDir}} {
		if what, bad := unwritable(path.value); bad {
			return "", fmt.Errorf("supervise: %s, %q, %s, which a launchd property list cannot hold. Use one without", path.name, path.value, what)
		}
	}
	return renderLaunchd(u), nil
}

// launchdStopSeconds is how long launchd lets the daemon take to stop. It is
// longer than the daemon's own limits add up to (serve.StopLimit), with time
// over for putting the machine's routes and resolver back in interface mode,
// and shorter than an install waits for launchd to let go of the label
// (unloadGrace). A plist reads back only as it is written (launchdUnit), so a
// change of this number makes another plist to read.
const launchdStopSeconds = 25

// launchdStop is the key that says so, as it stands in the plist.
var launchdStop = fmt.Sprintf("\t<key>ExitTimeOut</key>\n\t<integer>%d</integer>\n", launchdStopSeconds)

// renderLaunchd is the plist for u as it is written, with nothing about u
// checked. RenderLaunchd checks, and is the only one that writes a file; the
// reader renders what it read again to see that the file is that and no
// more (launchdStateDir).
func renderLaunchd(u Unit) string {
	var b strings.Builder
	b.WriteString(`<?xml version="1.0" encoding="UTF-8"?>` + "\n")
	b.WriteString(`<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">` + "\n")
	b.WriteString(`<plist version="1.0">` + "\n")
	b.WriteString("<dict>\n")
	b.WriteString("\t<key>Label</key>\n")
	b.WriteString("\t<string>" + escapeXML(u.Label) + "</string>\n")
	b.WriteString("\t<key>ProgramArguments</key>\n")
	b.WriteString("\t<array>\n")
	for _, arg := range u.args() {
		b.WriteString("\t\t<string>" + escapeXML(arg) + "</string>\n")
	}
	b.WriteString("\t</array>\n")
	b.WriteString("\t<key>RunAtLoad</key>\n")
	b.WriteString("\t<true/>\n")
	b.WriteString("\t<key>KeepAlive</key>\n")
	b.WriteString("\t<dict>\n")
	b.WriteString("\t\t<key>SuccessfulExit</key>\n")
	b.WriteString("\t\t<false/>\n")
	b.WriteString("\t</dict>\n")
	b.WriteString("\t<key>ThrottleInterval</key>\n")
	b.WriteString("\t<integer>30</integer>\n")
	b.WriteString(launchdStop)
	b.WriteString("\t<key>ProcessType</key>\n")
	b.WriteString("\t<string>Interactive</string>\n")
	b.WriteString("\t<key>StandardOutPath</key>\n")
	b.WriteString("\t<string>" + escapeXML(u.stdoutPath()) + "</string>\n")
	b.WriteString("\t<key>StandardErrorPath</key>\n")
	b.WriteString("\t<string>" + escapeXML(u.stderrPath()) + "</string>\n")
	b.WriteString("</dict>\n")
	b.WriteString("</plist>\n")
	return b.String()
}

// escapeXML makes a path safe to sit between plist tags. A path with an
// ampersand in it is legal on both platforms and would otherwise render a
// plist launchd refuses to parse.
func escapeXML(s string) string {
	var b strings.Builder
	// xml.EscapeText only fails when the writer does, and strings.Builder
	// never does.
	_ = xml.EscapeText(&b, []byte(s))
	return b.String()
}

// unwritable says what in a path a property list cannot hold as it stands: a
// control character, a line break and a tab among them, one of the two code
// points XML leaves out, or bytes that are not UTF-8.
func unwritable(path string) (string, bool) {
	if !utf8.ValidString(path) {
		return "is not UTF-8", true
	}
	for _, r := range path {
		switch {
		case unicode.IsControl(r):
			return fmt.Sprintf("has a control character in it (%q)", r), true
		case r == 0xFFFE || r == 0xFFFF:
			return fmt.Sprintf("has a character in it that XML leaves out (%q)", r), true
		}
	}
	return "", false
}
