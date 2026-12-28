package main

import (
	"bytes"
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/sixnet"
)

// `leave --state-dir` for a directory that is not there: no device, so
// nothing to withdraw, which is said and is exit 0, and the directory is
// not made.
func TestLeaveOfAStateDirectoryThatIsNotThereMakesNoneAndIsNoFailure(t *testing.T) {
	for _, installed := range []bool{false, true} {
		base := t.TempDir()
		dir := filepath.Join(base, "mistyped", "6net")
		uninstalls := 0
		deps := accountDeps{
			IsTerminal:        func(io.Reader) bool { return false },
			ServiceInstalled:  func(sixnet.Service) bool { return installed },
			ServiceSupervises: func(sixnet.Service) (bool, error) { return false, nil },
			UninstallService:  func(context.Context, sixnet.Service) error { uninstalls++; return nil },
			Euid:              func() int { return 0 },
		}
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"leave", "--state-dir", dir}, strings.NewReader(""), &out, &stderr, sixnet.Service.CheckOwner, deps)
		if code != 0 {
			t.Errorf("installed=%v: leave of a directory that is not there = %d:\n%s%s", installed, code, out.String(), stderr.String())
		}
		if !strings.Contains(out.String(), "There is no state directory at "+dir) || strings.Contains(out.String(), "No local identity remains") {
			t.Errorf("installed=%v: leave said:\n%s", installed, out.String())
		}
		for _, path := range []string{dir, filepath.Dir(dir)} {
			if _, err := os.Lstat(path); !os.IsNotExist(err) {
				t.Errorf("installed=%v: the leave made %s (%v)", installed, path, err)
			}
		}
		if uninstalls != 0 {
			t.Errorf("installed=%v: a service that is not this directory's was uninstalled", installed)
		}
	}
}
