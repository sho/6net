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

// The log directory that was made is told from another of root's by its mode,
// and by being empty.
func TestTheLogDirectoryThatWasMadeIsKnown(t *testing.T) {
	for mode, want := range map[uint32]bool{
		0o500: true, unix.S_ISGID | 0o500: true,
		unix.S_ISUID | 0o500: false, unix.S_ISVTX | 0o500: false, 0o700: false, 0o550: false, 0o755: false,
	} {
		for _, empty := range []bool{true, false} {
			at := filepath.Join(t.TempDir(), "6net")
			must(t, os.Mkdir(at, 0o700))
			if !empty {
				must(t, os.WriteFile(filepath.Join(at, "file"), nil, 0o600))
			}
			must(t, unix.Chmod(at, mode))
			dir, err := os.Open(at)
			must(t, err)
			defer dir.Close()
			l := &rootsLook{owner: func(string, uint32) uint32 { return 0 }}
			if got, err := l.justMade(dir); err != nil || got != (want && empty) {
				t.Errorf("mode %o, empty %t: %t, %v, want %t", mode, empty, got, err, want && empty)
			}
			must(t, unix.Chmod(at, 0o700))
		}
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
