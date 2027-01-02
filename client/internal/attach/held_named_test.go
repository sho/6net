package attach

import (
	"errors"
	"fmt"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// A directory that is held while its lock file is free is held by a 6net
// from before the lock was a file, or by another program, and the refusal
// that finds it so names the process the system's lock table has for it.
// Every other command passes that on. This one replaced it with "a program
// that does not take enrolments" and named nobody.
func TestTheRefusalForAHeldDirectoryKeepsTheHolderTheTableNames(t *testing.T) {
	held := &state.HeldDirError{Dir: "/var/lib/6net", PID: 4711, UID: -1, Command: "6net-v0.3.2\x1b[2J\a"}
	for name, busy := range map[string]error{
		"as it is":                 held,
		"with its exit code":       exitcodes.Wrap(exitcodes.Temporary, held),
		"with words around it too": fmt.Errorf("taking the directory: %w", exitcodes.Wrap(exitcodes.Temporary, held)),
	} {
		t.Run(name, func(t *testing.T) {
			err := noWatcher(busy)
			if !errors.Is(err, ErrNoWatcher) {
				t.Fatalf("noWatcher = %v, want it to be ErrNoWatcher", err)
			}
			var same *state.HeldDirError
			if !errors.As(err, &same) || same != held {
				t.Errorf("noWatcher = %v, want the refusal it was made from kept", err)
			}
			text := err.Error()
			for _, said := range []string{ErrNoWatcher.Error(), "The system's lock table names process 4711 (6net-v0.3.2", "as the one that took the directory's lock", "which may not be what holds it now"} {
				if !strings.Contains(text, said) {
					t.Errorf("the refusal does not say %q:\n%s", said, text)
				}
			}
			for _, r := range text {
				if r < 0x20 || (r >= 0x7f && r <= 0x9f) {
					t.Fatalf("the refusal prints a control character (%U) from the holder's name:\n%q", r, text)
				}
			}
		})
	}

	t.Run("a name that is not known", func(t *testing.T) {
		err := noWatcher(&state.HeldDirError{Dir: "/var/lib/6net", PID: 4711, UID: -1})
		if text := err.Error(); !strings.Contains(text, "names process 4711 as the one that took") {
			t.Errorf("the refusal names the process otherwise than by its number:\n%s", text)
		}
	})

	for name, busy := range map[string]error{
		"a directory whose lock file is held": exitcodes.Wrap(exitcodes.Temporary, state.ErrBusy),
		"a holder the table does not name":    exitcodes.Wrap(exitcodes.Temporary, &state.HeldDirError{Dir: "/var/lib/6net", UID: -1}),
	} {
		t.Run(name, func(t *testing.T) {
			if err := noWatcher(busy); err != ErrNoWatcher {
				t.Errorf("noWatcher = %v, want ErrNoWatcher as it is", err)
			}
		})
	}
}
