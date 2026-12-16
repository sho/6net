package supervise

import (
	"os"
	"strings"
)

// OwnsState checks the exact argument emitted by our unit renderers. A
// mismatched --state-dir must never remove a different device's supervisor.
func OwnsState(opts Options) (bool, error) {
	o := opts.withDefaults()
	p, err := platformFor(o)
	if err != nil {
		return false, err
	}
	content, err := os.ReadFile(p.unitPath)
	if err != nil {
		return false, err
	}
	var needle string
	if o.GOOS == "darwin" {
		needle = "<string>--state-dir</string>\n\t\t<string>" + escapeXML(o.StateDir) + "</string>"
	} else {
		needle = " --state-dir " + quoteArg(o.StateDir) + " --interface\n"
	}
	return strings.Contains(string(content), needle), nil
}
