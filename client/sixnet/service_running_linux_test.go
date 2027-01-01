package sixnet

import (
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/thisbuild"
)

// The program a cleanup is run as is the one this process is running, and
// not whatever is at the path it was started from: an update replaces that
// file, and an uninstall may have removed it. Here a copy of this program
// removes its own file and then starts itself again.
func TestTheProgramStartsItselfAgainAfterItsFileIsGone(t *testing.T) {
	const stage = "SIXNET_TEST_STARTS_ITSELF"
	only := "-test.run=^" + t.Name() + "$"
	switch os.Getenv(stage) {
	case "started":
		os.Stdout.WriteString("started again\n")
		os.Exit(0)
	case "gone":
		// The copy: its file is taken away, and it starts what it is.
		if err := os.Remove(os.Getenv(stage + "_FILE")); err != nil {
			os.Stdout.WriteString("the file could not be removed: " + err.Error() + "\n")
			os.Exit(1)
		}
		program, _, err := thisbuild.Program(t.Context(), "6net", io.Discard)
		if err != nil {
			os.Stdout.WriteString("finding itself: " + err.Error() + "\n")
			os.Exit(1)
		}
		cmd := exec.Command(program, only)
		cmd.Env = []string{stage + "=started"}
		cmd.Stdout, cmd.Stderr = os.Stdout, os.Stdout
		if err := cmd.Run(); err != nil {
			os.Stdout.WriteString("started as " + program + ": " + err.Error() + "\n")
			os.Exit(1)
		}
		os.Exit(0)
	}
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	from, err := os.Open(self)
	if err != nil {
		t.Fatal(err)
	}
	defer from.Close()
	copied := filepath.Join(t.TempDir(), "program")
	to, err := os.OpenFile(copied, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o755)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.Copy(to, from); err != nil {
		t.Fatal(err)
	}
	if err := to.Close(); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(copied, only)
	cmd.Env = []string{stage + "=gone", stage + "_FILE=" + copied}
	out, err := cmd.CombinedOutput()
	if err != nil || !strings.Contains(string(out), "started again") {
		t.Fatalf("a program whose file was removed did not start itself again: %v\n%s", err, out)
	}
	if _, err := os.Lstat(copied); err == nil {
		t.Fatal("the copy's file is still there, and the test showed nothing")
	}
}
