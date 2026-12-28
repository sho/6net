package selfupdate

import (
	"context"
	"fmt"
	"time"

	"github.com/sho/6net/client/internal/state"
)

// Watch is how an update tells that a daemon came up and stayed up.
type Watch struct {
	// Store is the daemon's state directory, where it writes its status.
	Store *state.Store
	// Instance asks the supervisor whether a daemon process is running and
	// which: a name that changes whenever the daemon is started again.
	Instance func(context.Context) (name string, running bool)
	// Sustain is how much later than the first status a second one must be,
	// from the same process. Zero is DefaultSustain.
	Sustain time.Duration
	// Each, when not nil, runs between looks.
	Each func()
}

// DefaultSustain is less than the 30 seconds between a daemon's heartbeats,
// each of which rewrites its status, and more than the moment between the
// two writes a daemon makes as it starts. So the status that ends the wait is
// written on a later heartbeat than the first.
const DefaultSustain = 20 * time.Second

// AwaitHealthy waits until the daemon has shown that it runs want and goes on
// running it, and returns an error saying how far it got when ctx ends first.
//
// One status is not that. A daemon writes its status once it has joined the
// overlay and applied a config document, so a status after since that names
// want says a daemon got that far on the new binary; a daemon that then
// crashes has said so too, and a supervisor that starts it again gets the
// same line from every attempt. So the wait ends on a second status, written
// at least Sustain after the first, while the supervisor says the daemon
// running is the same process it was when the first was seen. A daemon that
// was started again in between starts the count again.
//
// A daemon whose device has no place in any organization counts as one that
// stays up. It has joined nothing and applied no document; it writes that it
// waits (state.StateNoPlace) when it starts and every 30 seconds after, as
// the other writes its status, and the same rule is put to those writes. It
// runs want and goes on running it, the update did not take the device's
// place away, and going back to the binary before would not give it one. A
// status that says the device was revoked is never counted, and neither is
// one that carries a daemon's last word (state.Stopped): the daemon that
// wrote either has ended, and does not go on. The word is added to the
// daemon's last snapshot, which names want and is dated after since where
// the daemon came up on the new binary, wrote, and ended.
//
// The time between the two is measured twice: by the times the daemon wrote
// in its status, and by this process's own clock between seeing the first
// and seeing the second. The first alone would let whoever writes the file,
// or a clock stepped forward, say that twenty seconds had passed.
func AwaitHealthy(ctx context.Context, w Watch, want string, since time.Time) error {
	sustain := w.Sustain
	if sustain == 0 {
		sustain = DefaultSustain
	}
	tick := time.NewTicker(500 * time.Millisecond)
	defer tick.Stop()

	var (
		first    time.Time // when the status that started the count was written
		sighted  time.Time // when it was seen here, on this process's clock
		instance string    // the process that was running when it was seen
		early    bool      // a later status was seen before Sustain had passed here
		seen     bool      // a status naming want was written after since
		restarts int       // times the count started again on another process
		down     bool      // the supervisor last said no daemon was running
	)
	for {
		last, err := w.Store.LoadStatus()
		// A waiting daemon's mark is a status like another here; a revoked
		// device's is left out, and so is the last word of one that stopped.
		if err == nil && last.Connector == want && last.WrittenAt.After(since) && last.State != state.StateRevoked && last.Stopped == nil {
			seen = true
			if first.IsZero() || !last.WrittenAt.Before(first.Add(sustain)) {
				name, running := w.Instance(ctx)
				down = !running
				switch {
				case !running:
					first = time.Time{}
				case first.IsZero():
					first, sighted, instance = last.WrittenAt, time.Now(), name
				case name != instance:
					restarts++
					first, sighted, instance = last.WrittenAt, time.Now(), name
				case time.Since(sighted) < sustain:
					// The file says long enough has passed. It has not.
					early = true
				default:
					return nil
				}
			}
		}
		select {
		case <-ctx.Done():
			switch {
			case err == nil && last.Stopped != nil && last.State != state.StateRevoked && last.Stopped.At.After(since):
				// The daemon's own account of how it ended, and the last
				// thing it wrote: what it ended over is in its log, and the
				// code says what to look for there.
				if seen {
					return fmt.Errorf("the daemon said it was running %s, and then that it stopped (exit code %d)", want, last.Stopped.ExitCode)
				}
				return fmt.Errorf("the daemon says it stopped (exit code %d)", last.Stopped.ExitCode)
			case seen && restarts > 0:
				return fmt.Errorf("the daemon said it was running %s and did not stay up: it was started again %d time(s) while it was watched", want, restarts)
			case seen && down:
				return fmt.Errorf("the daemon said it was running %s, and the supervisor says it is not running", want)
			case seen && early:
				return fmt.Errorf("the daemon's status says %s passed between two of its writes, and it was not watched that long", sustain)
			case seen:
				return fmt.Errorf("the daemon said it was running %s once, and not again in the %s it was watched for", want, sustain)
			case err != nil:
				return fmt.Errorf("the daemon wrote no status to say it is running %s", want)
			case !last.WrittenAt.After(since):
				return fmt.Errorf("the daemon has written no status since it was restarted to say it is running %s", want)
			case last.State == state.StateRevoked:
				return fmt.Errorf("the daemon says this device was revoked")
			default:
				return fmt.Errorf("the daemon says it is running %s, not %s", last.Connector, want)
			}
		case <-tick.C:
			if w.Each != nil {
				w.Each()
			}
		}
	}
}
