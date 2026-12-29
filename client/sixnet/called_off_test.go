package sixnet

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

// calledOff is a runner whose caller gives up while a command runs.
type calledOff struct {
	ranCommands
	cancel func()
}

func (c *calledOff) Run(ctx context.Context, name string, args ...string) error {
	c.cancel()
	return errors.Join(ctx.Err(), c.ranCommands.Run(ctx, name, args...))
}

// An uninstall called off once it has begun removes the service and runs the
// resolver cleanup after it. One called off before does neither.
func TestAnUninstallThatHasBegunRestoresTheResolver(t *testing.T) {
	for name, begun := range map[string]bool{"called off before it began": false, "called off while the service was being stopped": true} {
		t.Run(name, func(t *testing.T) {
			dir := filepath.Join(t.TempDir(), "state")
			if err := os.Mkdir(dir, 0o700); err != nil {
				t.Fatal(err)
			}
			root := t.TempDir()
			unit := unitFor(t, "darwin", root, dir)
			cleaned := filepath.Join(t.TempDir(), "cleaned")
			program := filepath.Join(t.TempDir(), "6net")
			if err := os.WriteFile(program, []byte("#!/bin/sh\necho \"$*\" > "+cleaned+"\n"), 0o755); err != nil {
				t.Fatal(err)
			}
			service := serviceOn(dir)
			service.self = func() (string, error) { return program, nil }
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			runner := &calledOff{cancel: cancel}
			if !begun {
				cancel()
			}

			err := service.uninstall(ctx, "darwin", root, 0, runner)
			if begun && err != nil || !begun && !errors.Is(err, context.Canceled) {
				t.Errorf("uninstall = %v", err)
			}
			if ran := len(runner.ran) != 0; ran != begun {
				t.Errorf("it ran %v", runner.ran)
			}
			if _, err := os.Lstat(unit); errors.Is(err, os.ErrNotExist) != begun {
				t.Errorf("the unit: %v", err)
			}
			if _, err := os.Lstat(cleaned); (err == nil) != begun {
				t.Errorf("what the cleanup wrote: %v", err)
			}
		})
	}
}
