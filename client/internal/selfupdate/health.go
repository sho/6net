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
// place away, and going back to the binary before would not give it one. So
// does a daemon whose gateway is not confirmed (state.StateGatewayUnconfirmed),
// which writes as often: no binary names the gateway, or vouches for its
// certificate. A status that says the device was revoked is never counted, and
// neither is one that carries a daemon's last word (state.Stopped): the daemon
// that wrote either has ended, and does not go on.
//
// A last word is said to be this daemon's only where that can be known. The
// daemon before writes one too, as the restart stops it, and that is dated
// after since whenever the stop lands a moment later than since was taken.
// A word is added to the snapshot that is there and changes nothing else in
// it (state.Store.MarkStopped), so the file under the word says whose it
// is: where it names want and was written after since, a daemon came up on
// the binary that is wanted, wrote, and ended. Under any other file, or
// with no snapshot under it at all, the word may be the daemon before's,
// and the error is the one for a daemon that has written nothing, with that
// said after it. (Where the daemon before ran want as well, a snapshot it
// wrote in the moment between since and its stop reads as this daemon's.
// An update never installs the release that is running, and a roll-back
// never goes back to the one that failed.)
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
			// A last word since the restart, and whether the file under it
			// shows it to be this daemon's.
			word := err == nil && last.Stopped != nil && last.State != state.StateRevoked && last.Stopped.At.After(since)
			if word && last.Connector == want && last.WrittenAt.After(since) {
				// The daemon's own account of how it ended, and the last
				// thing it wrote: what it ended over is in its log, and the
				// code says what to look for there.
				if seen {
					return fmt.Errorf("the daemon said it was running %s, and then that it stopped (exit code %d)", want, last.Stopped.ExitCode)
				}
				return fmt.Errorf("the daemon says it stopped (exit code %d)", last.Stopped.ExitCode)
			}
			var said error
			switch {
			case seen && restarts > 0:
				said = fmt.Errorf("the daemon said it was running %s and did not stay up: it was started again %d time(s) while it was watched", want, restarts)
			case seen && down:
				said = fmt.Errorf("the daemon said it was running %s, and the supervisor says it is not running", want)
			case seen && early:
				said = fmt.Errorf("the daemon's status says %s passed between two of its writes, and it was not watched that long", sustain)
			case seen:
				said = fmt.Errorf("the daemon said it was running %s once, and not again in the %s it was watched for", want, sustain)
			case err != nil:
				said = fmt.Errorf("the daemon wrote no status to say it is running %s", want)
			case !last.WrittenAt.After(since):
				said = fmt.Errorf("the daemon has written no status since it was restarted to say it is running %s", want)
			case last.State == state.StateRevoked:
				said = fmt.Errorf("the daemon says this device was revoked")
			default:
				said = fmt.Errorf("the daemon says it is running %s, not %s", last.Connector, want)
			}
			if word {
				return fmt.Errorf("%v. The status file holds a daemon's word that it stopped (exit code %d), which may be the word of the daemon before this one", said, last.Stopped.ExitCode)
			}
			return said
		case <-tick.C:
			if w.Each != nil {
				w.Each()
			}
		}
	}
}
