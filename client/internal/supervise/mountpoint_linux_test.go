package supervise

import (
	"os"
	"path/filepath"
	"testing"
)

// What is mounted on a path is told from what is in the directory, through a link to the
// directory too. A mount above the directory is none on the file.
func TestMountedOnIsAboutThePathItself(t *testing.T) {
	file := filepath.Join(t.TempDir(), "a file")
	must(t, os.WriteFile(file, nil, 0o644))
	root := filepath.Join(t.TempDir(), "root")
	must(t, os.Symlink("/", root))
	proc := filepath.Join(t.TempDir(), "proc")
	must(t, os.Symlink("/proc", proc))
	for path, want := range map[string]bool{
		"/proc":                       true,
		filepath.Join(root, "proc"):   true,
		"/proc/version":               false,
		file:                          false,
		filepath.Dir(file):            false,
		root:                          false,
		proc:                          false,
		filepath.Join(file, "nobody"): false,
		file + ".gone":                false,
	} {
		if got := mountedOn(path); got != want {
			t.Errorf("mountedOn(%s) = %t", path, got)
		}
	}
}
