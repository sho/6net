package sixnet

import (
	"fmt"
	"os"
	"syscall"
	"testing"
)

const cleanedUpAs = "the running build cleaned up as "

// TestMain sets the umask, whoever runs the tests: a test's temporary
// directory is made by it, and a state directory that its group may write in
// is refused (state.ErrOpenDir).
//
// It also lets this test's own program be the one an uninstall starts to clean
// up. That one is handed no environment, so it is told by its arguments, and
// only says that it ran.
func TestMain(m *testing.M) {
	if len(os.Args) == 3 && os.Args[1] == "cleanup" && os.Args[2] == "--interface" {
		fmt.Printf("%s%s\n", cleanedUpAs, os.Args[0])
		os.Exit(0)
	}
	syscall.Umask(0o022)
	os.Exit(m.Run())
}
