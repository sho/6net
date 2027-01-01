package supervise

import (
	"fmt"
	"os"
	"strings"
	"testing"
)

// Linux has a path to try the look itself with that is not taken name by name:
// an open directory by its number, whose name is gone and whose link says a
// name that is another's.
func TestAPathThatIsNotTakenNameByNameIsNoPass(t *testing.T) {
	gone, err := os.MkdirTemp("/run", "6net-test")
	if err != nil {
		t.Skip("only root makes a directory in one that only root can change")
	}
	held, err := os.Open(gone)
	must(t, os.Remove(gone))
	must(t, err)
	defer held.Close()
	must(t, os.Mkdir(gone+" (deleted)", 0o755))
	defer os.Remove(gone + " (deleted)")
	// Whose /proc is, is not the question: in a container it may be nobody's.
	l := rootsLook{top: "/", owner: func(string, uint32) uint32 { return 0 }}
	whole := fmt.Sprintf("/proc/%d/fd/%d", os.Getpid(), held.Fd())
	// And so is what is not there below it, which an install would make where
	// the whole path leads.
	for _, name := range []string{whole, whole + "/none", whole + "/none/deeper"} {
		err := l.in(name, func(*os.File) error { return nil })
		if err == nil || !strings.Contains(err.Error(), "leads somewhere else") {
			t.Errorf("the look at %s = %v, want it refused", name, err)
		}
	}
}
