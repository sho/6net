package supervise

import (
	"context"
	"errors"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
)

// timed is a runner that writes down how long each command had left.
type timed struct {
	Runner
	left map[string]time.Duration
}

func (r *timed) Run(ctx context.Context, name string, args ...string) error {
	if until, bounded := ctx.Deadline(); bounded {
		r.left[strings.Join(append([]string{name}, args...), " ")] = time.Until(until)
	}
	return r.Runner.Run(ctx, name, args...)
}

// What the service user had there takes as long to take away as that account made
// it take: many files, or a delegation on each (F_SETDELEG), which the system waits
// for. The service is stopped by then, so the start has the whole time all the same.
func TestTheStartHasItsOwnTime(t *testing.T) {
	const slow = 300 * time.Millisecond
	for name, stages := range map[string]bool{"what is kept": false, "an enrollment that is staged": true} {
		m := changes(t)
		if stages {
			m.stages(t)
		}
		give, done := m.opts.look.give, false
		m.opts.look.give = func(f *os.File, uid, gid int) error {
			if !done {
				done = true
				time.Sleep(slow)
			}
			return give(f, uid, gid)
		}
		runner := &timed{m.runner, map[string]time.Duration{}}
		must(t, Install(t.Context(), m.opts, runner))
		for _, line := range []string{"systemctl daemon-reload", "systemctl enable --now 6net-connector"} {
			if left, ran := runner.left[line]; !ran || left <= finishTime-slow {
				t.Errorf("%s: %s had %v left (run: %t), want %v", name, line, left, ran, finishTime)
			}
		}
	}
}

// An enrollment that waits there and has run out is none, as one is that is about to.
func TestAnEnrollmentThatHasRunOutIsNone(t *testing.T) {
	m := changes(t)
	must(t, os.Remove(m.opts.StateDir+"/node.json"))
	e := mintedEnrollment()
	e.ExpiresAt = now.Add(-time.Hour).UTC().Format(time.RFC3339)
	save(t, m.opts.StateDir, e)
	belongs(serviceUID, m.opts.StateDir+"/enrollment.json")
	err := Install(t.Context(), m.opts, m.runner)
	if !errors.Is(err, state.ErrNoEnrollment) || len(m.runner.calls) != 0 {
		t.Errorf("Install = %v, and ran %q", err, m.runner.argv())
	}
	m.asItWas(t)
}
