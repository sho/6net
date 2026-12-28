package supervise

import (
	"os"
	"path/filepath"
	"testing"
)

// A place this command reaches through a link is looked at where the link
// leads, as the process's side of it is. It is one thing with the process's
// when both come to the same file, and the link itself is not what is
// compared.
func TestAPlaceReachedThroughALinkIsComparedWhereItLeads(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	target, other, link := filepath.Join(dir, "target"), filepath.Join(dir, "other"), filepath.Join(dir, "link")
	for _, file := range []string{target, other} {
		if err := os.WriteFile(file, nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	root, err := os.Open("/")
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()

	if same, err := sameUnder(root, link, link); err != nil || !same {
		t.Errorf("a link that leads the process and this command to one file: same = %t, %v, want one thing", same, err)
	}
	if same, err := sameUnder(root, target, link); err != nil || !same {
		t.Errorf("the file for the process, and a link to it for this command: same = %t, %v, want one thing", same, err)
	}
	if same, err := sameUnder(root, other, link); err != nil || same {
		t.Errorf("another file for the process than the link leads this command to: same = %t, %v, want a difference", same, err)
	}
}
