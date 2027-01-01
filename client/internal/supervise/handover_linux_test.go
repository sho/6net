package supervise

import (
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

// What is opened to be given is what has the name, and not what it leads to,
// and a pipe is not waited for.
func TestWhatIsOpenedToBeGivenIsWhatHasTheName(t *testing.T) {
	in := t.TempDir()
	must(t, os.Symlink("/", filepath.Join(in, "link")))
	must(t, unix.Mkfifo(filepath.Join(in, "pipe"), 0o600))
	dir, err := os.Open(in)
	must(t, err)
	defer dir.Close()
	for name, want := range map[string]uint32{"link": unix.S_IFLNK, "pipe": unix.S_IFIFO} {
		f, err := openToGive(dir, name)
		must(t, err)
		defer f.Close()
		var st unix.Stat_t
		must(t, fstat(f, &st))
		if got := st.Mode & unix.S_IFMT; got != want {
			t.Errorf("%s was opened as %o, want %o", name, got, want)
		}
	}
}
