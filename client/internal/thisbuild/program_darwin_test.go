package thisbuild

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The program that is handed over is a copy only its owner can reach, and it
// is there only when it was confirmed, or when there is no telling, which is
// said. What is not handed over is not left behind either.
func TestTheProgramToStartIsACopyThatWasConfirmed(t *testing.T) {
	source := filepath.Join(t.TempDir(), "source")
	write(t, source, "the program")
	was := copies
	t.Cleanup(func() { copies = was })
	unasked := errors.New("codesign does not run")
	for _, tc := range []struct {
		name      string
		confirmed error
		want      error
		note      bool
	}{
		{"the running build", nil, nil, false},
		{"without a signature", ErrUnsigned, nil, true},
		{"another build", ErrUnconfirmed, ErrUnconfirmed, false},
		{"no answer", unasked, unasked, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			copies = t.TempDir()
			b, err := Named(source)
			if err != nil {
				t.Fatal(err)
			}
			asked := ""
			b.Confirm = func(_ context.Context, copied string) error { asked = copied; return tc.confirmed }
			var out bytes.Buffer
			program, done, err := b.program(t.Context(), "6net", &out)
			if !errors.Is(err, tc.want) {
				t.Fatalf("program = %v, want %v", err, tc.want)
			}
			if said := strings.Contains(out.String(), "note: this build has no code signature"); said != tc.note {
				t.Errorf("said %q", out.String())
			}
			if err == nil {
				if program != asked || filepath.Base(program) != "6net" {
					t.Errorf("program = %s, and the copy that was confirmed is %s", program, asked)
				}
				if got, err := os.ReadFile(program); err != nil || string(got) != "the program" {
					t.Errorf("the copy is %q (%v)", got, err)
				}
				for _, path := range []string{program, filepath.Dir(program)} {
					if info, err := os.Lstat(path); err != nil || info.Mode().Perm() != 0o700 {
						t.Errorf("%s is %v (%v), want its owner's alone", path, info, err)
					}
				}
				done()
			}
			if left, err := os.ReadDir(copies); err != nil || len(left) != 0 {
				t.Errorf("left behind: %v (%v)", left, err)
			}
		})
	}
}
