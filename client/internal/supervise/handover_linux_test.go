package supervise

import (
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

// The log directory that is made is given, and has its mode, whatever the umask
// and in a directory that hands its setgid bit down.
func TestTheLogDirectoryThatIsMadeHasItsModeWhereverItIs(t *testing.T) {
	for name, above := range map[string]os.FileMode{"a plain directory": 0o755, "a setgid directory": 0o755 | os.ModeSetgid} {
		t.Run(name, func(t *testing.T) {
			opts, _ := onLinux(t, false)
			must(t, os.RemoveAll(opts.LogDir))
			must(t, os.Chmod(filepath.Dir(opts.LogDir), above))
			was := unix.Umask(0o077)
			defer unix.Umask(was)
			must(t, PrepareDirectories(t.Context(), opts, &fakeRunner{}))
			info, err := os.Stat(opts.LogDir)
			must(t, err)
			if got := whose(t, opts, opts.LogDir); got != serviceUID || info.Mode() != os.ModeDir|0o755 {
				t.Errorf("the log directory is uid %d's with mode %v, want uid %d's with 0755", got, info.Mode(), serviceUID)
			}
		})
	}
}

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
