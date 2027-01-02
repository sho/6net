package supervise

import (
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// unitPathOf is where opts's install writes its unit, with the directory it
// goes in made.
func unitPathOf(t *testing.T, opts Options) string {
	t.Helper()
	p, err := platformFor(opts.withDefaults())
	if err != nil {
		t.Fatalf("platformFor: %v", err)
	}
	if err := os.MkdirAll(filepath.Dir(p.unitPath), 0o755); err != nil {
		t.Fatal(err)
	}
	return p.unitPath
}

// A masked unit is a link to /dev/null where the unit's file goes, or an
// empty file there, which systemd takes the same way. An install used to
// write the unit's text through the link, where it was lost, or over the
// empty file, which undid a mask somebody made; it went on to give the
// directories away and stage the enrolment. It is refused now before
// anything is written: it says the unit is masked and what unmasks it, runs
// no command, makes no directory, leaves the enrolment where it came from,
// and leaves the mask as it was. It is read from the files, under whatever
// root, with no systemd asked.
func TestInstallRefusesAMaskedUnitBeforeAnythingIsWritten(t *testing.T) {
	for name, mask := range map[string]func(t *testing.T, unitPath string){
		"an empty file": func(t *testing.T, unitPath string) {
			if err := os.WriteFile(unitPath, nil, 0o644); err != nil {
				t.Fatal(err)
			}
		},
		"a link to an empty file": func(t *testing.T, unitPath string) {
			empty := filepath.Join(filepath.Dir(unitPath), "empty")
			if err := os.WriteFile(empty, nil, 0o644); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(empty, unitPath); err != nil {
				t.Fatal(err)
			}
		},
		"a link to /dev/null, as systemctl mask makes it": func(t *testing.T, unitPath string) {
			if err := os.Symlink(os.DevNull, unitPath); err != nil {
				t.Fatal(err)
			}
		},
		"a link that leads to /dev/null by way of another": func(t *testing.T, unitPath string) {
			by := filepath.Join(filepath.Dir(unitPath), "by-way-of")
			if err := os.Symlink(os.DevNull, by); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink("by-way-of", unitPath); err != nil {
				t.Fatal(err)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			opts := options(t, "linux")
			seedEnrollment(t, opts.SourceStateDir)
			unitPath := unitPathOf(t, opts)
			mask(t, unitPath)
			was, err := os.Lstat(unitPath)
			if err != nil {
				t.Fatal(err)
			}
			runner := &fakeRunner{}

			err = Install(context.Background(), opts, runner)
			if !errors.Is(err, ErrUnitMasked) {
				t.Fatalf("Install over a masked unit = %v, want ErrUnitMasked", err)
			}
			unit := filepath.Base(unitPath)
			for _, want := range []string{"the unit is masked", unitPath, "Nothing was written", "`systemctl unmask " + unit + "`"} {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("the refusal does not say %q: %v", want, err)
				}
			}
			saysNoCommandToRunAgain(t, err)
			if len(runner.calls) != 0 {
				t.Errorf("a refused install ran commands: %v", runner.argv())
			}
			for _, dir := range []string{opts.StateDir, opts.LogDir} {
				if _, err := os.Lstat(dir); !errors.Is(err, fs.ErrNotExist) {
					t.Errorf("a refused install made %s: %v", dir, err)
				}
			}
			if got := loadEnrollment(t, opts.SourceStateDir); got != enrollment() {
				t.Errorf("a refused install took the enrollment from where it was: %+v", got)
			}
			if info, err := os.Lstat(unitPath); err != nil || info.Mode() != was.Mode() || info.Size() != was.Size() {
				t.Errorf("the mask is no longer what it was: %v, %v", info, err)
			}
			if null, err := os.Stat(os.DevNull); err != nil || null.Mode()&fs.ModeCharDevice == 0 {
				t.Errorf("%s is no longer the device it was: %v, %v", os.DevNull, null, err)
			}

			// Unmasked, as `systemctl unmask` does it: the link is taken
			// away, and the same install goes through.
			if err := os.Remove(unitPath); err != nil {
				t.Fatal(err)
			}
			if err := Install(context.Background(), opts, runner); err != nil {
				t.Fatalf("Install once the unit is unmasked: %v", err)
			}
			if text, err := os.ReadFile(unitPath); err != nil || !strings.Contains(string(text), opts.StateDir) {
				t.Errorf("the unit after the install: %q, %v", text, err)
			}
		})
	}
}

// What is refused as a mask is a mask and nothing wider. A unit file that is a
// link to a file somebody keeps elsewhere is refused as what it is
// (ErrUnitNotAFile); and launchd has no such thing as a mask, so a link there is
// refused as a link, and an empty file is written over.
func TestInstallOverAUnitThatIsNotMaskedIsNotRefusedAsOne(t *testing.T) {
	t.Run("a link to a unit kept elsewhere", func(t *testing.T) {
		opts := options(t, "linux")
		unitPath := unitPathOf(t, opts)
		kept := filepath.Join(t.TempDir(), "kept.service")
		if err := os.WriteFile(kept, []byte("[Unit]\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(kept, unitPath); err != nil {
			t.Fatal(err)
		}
		if err := Install(context.Background(), opts, &fakeRunner{}); errors.Is(err, ErrUnitMasked) {
			t.Fatalf("a link to a unit kept elsewhere was taken for a mask: %v", err)
		}
	})
	t.Run("launchd, an empty property list", func(t *testing.T) {
		opts := options(t, "darwin")
		unitPath := unitPathOf(t, opts)
		if err := os.WriteFile(unitPath, nil, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := Install(context.Background(), opts, &fakeRunner{}); errors.Is(err, ErrUnitMasked) {
			t.Fatalf("an empty property list was taken for a masked unit: %v", err)
		}
	})
	t.Run("launchd", func(t *testing.T) {
		opts := options(t, "darwin")
		unitPath := unitPathOf(t, opts)
		if err := os.Symlink(os.DevNull, unitPath); err != nil {
			t.Fatal(err)
		}
		if err := Install(context.Background(), opts, &fakeRunner{}); errors.Is(err, ErrUnitMasked) {
			t.Fatalf("a property list that is a link was taken for a masked unit: %v", err)
		}
	})
}
