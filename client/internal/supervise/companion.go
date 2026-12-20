package supervise

import (
	"context"
	"io"
)

// Activation describes a companion unit's supervisor commands (for example a
// per-user launchd agent or systemd --user unit) so it can reuse the daemon
// installer's activation, launchd spawn-failed recovery, and bootout-wait
// state machine.
type Activation struct {
	Label    string
	Loaded   []string
	Unload   [][]string
	Activate [][]string
	Restart  [][]string
}

// Activate runs the supervisor activation state machine for a companion unit.
// changed indicates the unit file on disk changed; restart forces a restart
// when the unit is already loaded.
func Activate(ctx context.Context, runner Runner, a Activation, changed, restart bool, out io.Writer) error {
	if out == nil {
		out = io.Discard
	}
	p := platform{
		loaded:   a.Loaded,
		unload:   a.Unload,
		activate: a.Activate,
		restart:  a.Restart,
	}
	_, _, err := activateUnit(ctx, runner, p, a.Label, changed, restart, out)
	return err
}
