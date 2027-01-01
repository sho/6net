package attach

import (
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
)

// A command waits for the daemon longer than the daemon can take: a second to
// find the handoff and the whole of one attach, every ask of it. A daemon
// that could take longer would be given up on with its answer still to come,
// and the command would say the enrolment may have been spent when a busy
// control plane had said each time that it was not.
func TestACommandOutwaitsTheDaemonsWholeAttach(t *testing.T) {
	const looks = time.Second
	if most := looks + enroll.AttachTime; DefaultWait < most+10*time.Second {
		t.Fatalf("a command waits %s for a daemon that may take %s to answer", DefaultWait, most)
	}
	if answerWait <= enroll.AttachTime {
		t.Fatalf("a command waits %s more for a daemon that has just taken its enrolment and may take %s to answer", answerWait, enroll.AttachTime)
	}
	if enroll.AttachTime != 30*time.Second || DefaultWait != time.Minute {
		t.Errorf("an attach takes at most %s and a command waits %s; the README says 30 seconds and a minute", enroll.AttachTime, DefaultWait)
	}
}
