package embedded

import (
	"os"
	"syscall"
	"testing"
)

// TestMain sets the umask, whoever runs the tests: a test's temporary
// directory is made by it, and a state directory that its group may write in
// is refused (state.ErrOpenDir).
func TestMain(m *testing.M) {
	syscall.Umask(0o022)
	os.Exit(m.Run())
}
