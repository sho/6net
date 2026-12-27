package selfupdate

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"
)

// MarkerPath is where a package or an image says it installed the client:
// one line, "<method> <path of the binary it owns>". The .deb, the .rpm and
// the container image each ship one.
const MarkerPath = "/usr/lib/6net/installed-by"

// Who else can own a client binary.
const (
	ByDeb      = "deb"
	ByRPM      = "rpm"
	ByImage    = "image"
	ByHomebrew = "homebrew"
)

// ManagedBy says what else owns the binary at path, which must have its
// symlinks resolved, and is empty when nothing does. A binary something else
// owns is not replaced: the next upgrade of that package would put the old one
// back, or refuse to run over a file it no longer recognises.
//
// It asks three things, and "nothing owns it" is the answer only when all
// three say so. The marker a package or an image ships names the one path it
// speaks for, so a copy placed elsewhere on a machine that also has the
// package is not the package's. A marker that is there and cannot be read,
// or does not say what a marker says, is an error and not an absence: the
// file means something installed the client, and which binary it meant is
// not known. Then Homebrew's Cellar, and then owner, which asks the
// machine's package manager, because a marker can be gone and the package
// still be there.
func ManagedBy(path, marker string, owner func(path string) (string, error)) (string, error) {
	raw, err := os.ReadFile(marker)
	switch {
	case err == nil:
		fields := strings.Fields(string(raw))
		known := len(fields) == 2 && (fields[0] == ByDeb || fields[0] == ByRPM || fields[0] == ByImage)
		if !known {
			return "", fmt.Errorf("%s does not say what installed this client, so whether %s is a package's cannot be told", marker, path)
		}
		if fields[1] == path {
			return fields[0], nil
		}
	case !os.IsNotExist(err):
		return "", fmt.Errorf("%s cannot be read (%v), so whether %s is a package's cannot be told", marker, err, path)
	}
	// Homebrew keeps every formula's files under its Cellar and links them
	// into its bin directory.
	if strings.Contains(path, "/Cellar/") {
		return ByHomebrew, nil
	}
	if owner == nil {
		return "", nil
	}
	by, err := owner(path)
	if err != nil {
		return "", fmt.Errorf("asking the package manager whose %s is: %w", path, err)
	}
	return by, nil
}

// PackageOwner asks dpkg and rpm, where the machine has them, whether a
// package owns the file at path. tool gives the absolute path of a command,
// so that neither is found through PATH.
func PackageOwner(tool func(name string) string) func(path string) (string, error) {
	return func(path string) (string, error) {
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		for _, manager := range []struct {
			by   string
			argv []string
			// absent is the exit code that says no package owns the file.
			absent int
		}{
			{ByDeb, []string{"dpkg-query", "--search", path}, 1},
			{ByRPM, []string{"rpm", "--query", "--file", path}, 1},
		} {
			command := tool(manager.argv[0])
			if _, err := os.Stat(command); err != nil {
				continue
			}
			// dpkg-query reads what it is asked about as a pattern, so a
			// path with a pattern's characters would ask about other files
			// than this one. No client is installed at such a path; one
			// that is cannot be asked about, which is a refusal.
			if manager.by == ByDeb && strings.ContainsAny(path, `*?[]\`) {
				return "", fmt.Errorf("%s holds a character dpkg-query reads as a pattern, so it cannot be asked whose the file is", path)
			}
			query := exec.CommandContext(ctx, command, manager.argv[1:]...)
			query.Env = []string{"LC_ALL=C"}
			err := query.Run()
			var exit *exec.ExitError
			switch {
			case err == nil:
				return manager.by, nil
			case errors.As(err, &exit) && exit.ExitCode() == manager.absent:
			default:
				return "", fmt.Errorf("%s: %w", strings.Join(append([]string{command}, manager.argv[1:]...), " "), err)
			}
		}
		return "", nil
	}
}
