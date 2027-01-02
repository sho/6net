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

// A link that leads nowhere, as the first file by the unit's name, used to
// be passed over as no unit at all. On a real systemd it is not nothing:
// with one in /etc/systemd/system.control under a running daemon, an install
// with an identity to discard ran its whole course (the daemon stopped, the
// identity discarded, the enrollment staged) and failed at `enable --now`,
// with `Unit file 6net-connector.service does not exist` from 252 and `Failed
// to lookup unit file state: Invalid argument` from 239, and nothing
// running. The next install failed the same way until the link was gone.
//
// It is refused where the masks are, before anything is written or run, on
// every systemd, and the refusal names the link.
func TestInstallRefusesALinkThatLeadsNowhereAtTheUnitsName(t *testing.T) {
	const unit = "6net-connector.service"
	plant := func(t *testing.T, target, link string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(link), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(target, link); err != nil {
			t.Fatal(err)
		}
	}
	for name, tc := range map[string]struct {
		at     string
		target string
		// more is what else is planted, given the root.
		more  func(t *testing.T, root string)
		wants []string
	}{
		"in system.control, to a path with nothing at it": {
			at: "/etc/systemd/system.control/" + unit, target: "/srv/units/no-such-unit",
			wants: []string{`is a link to "/srv/units/no-such-unit", and nothing is there`},
		},
		"in the run-time system.control, by a path from where it is": {
			at: "/run/systemd/system.control/" + unit, target: "../gone/" + unit,
			wants: []string{`is a link to "../gone/` + unit + `", and nothing is there`},
		},
		// A path from where the link is, is not one from the root's top.
		"by a path from where it is, which leads somewhere from the root's top": {
			at: "/etc/systemd/system.control/" + unit, target: "srv/units/" + unit,
			more: func(t *testing.T, root string) {
				if err := os.MkdirAll(filepath.Join(root, "srv/units"), 0o755); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(filepath.Join(root, "srv/units", unit), []byte("[Service]\nExecStart=/bin/true\n"), 0o644); err != nil {
					t.Fatal(err)
				}
			},
			wants: []string{`is a link to "srv/units/` + unit + `", and nothing is there`},
		},
		// What comes after it is not read: 252 has no unit by the name
		// whatever comes after, and the remedy for the mask would not be
		// the remedy.
		"in system.control, with a mask after it": {
			at: "/etc/systemd/system.control/" + unit, target: "/nowhere/that/is",
			more: func(t *testing.T, root string) {
				mask := filepath.Join(root, "run/systemd/system.control", unit)
				if err := os.MkdirAll(filepath.Dir(mask), 0o755); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(mask, nil, 0o644); err != nil {
					t.Fatal(err)
				}
			},
			wants: []string{`is a link to "/nowhere/that/is", and nothing is there`},
		},
		"a link to itself": {
			at: "/etc/systemd/system.control/" + unit, target: unit,
			wants: []string{`is a link to "` + unit + `", and it cannot be followed (too many levels of symbolic links)`},
		},
		"a link through a file that is no directory": {
			at: "/etc/systemd/system.control/" + unit, target: "plain/" + unit,
			more: func(t *testing.T, root string) {
				if err := os.WriteFile(filepath.Join(root, "etc/systemd/system.control/plain"), []byte("x"), 0o644); err != nil {
					t.Fatal(err)
				}
			},
			wants: []string{`and it cannot be followed (not a directory)`},
		},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, node := replacing(t, "linux")
			link := filepath.Join(opts.Root, tc.at)
			plant(t, tc.target, link)
			if tc.more != nil {
				tc.more(t, opts.Root)
			}
			text := unitText(t, opts)
			before := everything(t, opts.StateDir)

			err := Install(context.Background(), opts, runner)
			if !errors.Is(err, ErrUnitLeadsNowhere) {
				t.Fatalf("Install = %v, want ErrUnitLeadsNowhere", err)
			}
			if errors.Is(err, ErrUnitMasked) {
				t.Errorf("a link that leads nowhere was called a mask: %v", err)
			}
			says(t, err, append([]string{link + " is a link to", "It is the first file by the name " + unit + " that systemd finds",
				"Nothing was written, and nothing was stopped", "Remove " + link + " and run `systemctl daemon-reload`"}, tc.wants...)...)
			saysNoCommandToRunAgain(t, err)
			if strings.Contains(err.Error(), "unmask") {
				t.Errorf("the refusal speaks of unmasking, and there is no mask: %v", err)
			}
			if len(runner.calls) != 0 {
				t.Errorf("commands were run, and the daemon was running:\n%v", runner.argv())
			}
			if got := unitText(t, opts); got != text {
				t.Errorf("the unit was written:\n%s", got)
			}
			if got, err := os.Readlink(link); err != nil || got != tc.target {
				t.Errorf("the link is no longer what it was: %q, %v", got, err)
			}
			if _, err := os.Lstat(opts.LogDir); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("%s was made: %v", opts.LogDir, err)
			}
			if everything(t, opts.StateDir) != before {
				t.Error("the state directory changed")
			}
			whole(t, opts.StateDir, node)
		})
	}
}

// A first install has no unit in /etc to be outranked or to outrank: the
// link is the first file by the name wherever it is, and where it is the
// unit's own name the unit's text would be written through it, to wherever
// it leads.
func TestAFirstInstallIsRefusedByALinkThatLeadsNowhere(t *testing.T) {
	const unit = "6net-connector.service"
	for name, at := range map[string]string{
		"in system.control":      "/etc/systemd/system.control/" + unit,
		"for this boot":          "/run/systemd/system/" + unit,
		"at the unit's own name": "/etc/systemd/system/" + unit,
	} {
		t.Run(name, func(t *testing.T) {
			opts := options(t, "linux")
			seedEnrollment(t, opts.SourceStateDir)
			link := filepath.Join(opts.Root, at)
			target := filepath.Join(opts.Root, "srv/units", unit)
			for _, dir := range []string{filepath.Dir(link), filepath.Dir(target)} {
				if err := os.MkdirAll(dir, 0o755); err != nil {
					t.Fatal(err)
				}
			}
			if err := os.Symlink(target, link); err != nil {
				t.Fatal(err)
			}
			runner := &fakeRunner{}
			err := Install(context.Background(), opts, runner)
			if !errors.Is(err, ErrUnitLeadsNowhere) {
				t.Fatalf("Install = %v, want ErrUnitLeadsNowhere", err)
			}
			says(t, err, link+" is a link to", "and nothing is there", "Nothing was written", "Remove "+link+" and run `systemctl daemon-reload`")
			if len(runner.calls) != 0 {
				t.Errorf("commands were run:\n%v", runner.argv())
			}
			if _, err := os.Lstat(target); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("something was written through the link, to %s: %v", target, err)
			}
			if at != "/etc/systemd/system/"+unit {
				if _, err := os.Lstat(unitPathOf(t, opts)); !errors.Is(err, fs.ErrNotExist) {
					t.Errorf("the unit was written: %v", err)
				}
			}
			if got := loadEnrollment(t, opts.SourceStateDir); got != enrollment() {
				t.Errorf("the enrollment was taken from where it was: %+v", got)
			}
		})
	}
}

// A link that leads somewhere is what it leads to: a unit in a directory
// read before /etc outranks a mask after it, and an install goes on; one
// that leads to an empty file is a mask. Under a root that is not this
// machine's, a target written from that root's top is looked for there.
func TestALinkAtTheUnitsNameIsWhatItLeadsTo(t *testing.T) {
	const unit = "6net-connector.service"
	for name, tc := range map[string]struct {
		// target is the link's, given the root; holds is what is written
		// where it leads.
		target func(root string) string
		holds  string
		masked bool
	}{
		"to a unit, by its path on this machine":      {target: func(root string) string { return filepath.Join(root, "srv/units", unit) }, holds: "[Service]\nExecStart=/bin/true\n"},
		"to a unit, by its path from the root":        {target: func(string) string { return "/srv/units/" + unit }, holds: "[Service]\nExecStart=/bin/true\n"},
		"to an empty file, by its path from here":     {target: func(string) string { return "../../../srv/units/" + unit }, masked: true},
		"to an empty file, by its path from the root": {target: func(string) string { return "/srv/units/" + unit }, masked: true},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, _ := replacing(t, "linux")
			link := filepath.Join(opts.Root, "etc/systemd/system.control", unit)
			led := filepath.Join(opts.Root, "srv/units", unit)
			for _, dir := range []string{filepath.Dir(link), filepath.Dir(led)} {
				if err := os.MkdirAll(dir, 0o755); err != nil {
					t.Fatal(err)
				}
			}
			if err := os.WriteFile(led, []byte(tc.holds), 0o644); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(tc.target(opts.Root), link); err != nil {
				t.Fatal(err)
			}
			err := Install(context.Background(), opts, runner)
			if errors.Is(err, ErrUnitLeadsNowhere) {
				t.Fatalf("a link that leads to a file was refused as leading nowhere: %v", err)
			}
			if tc.masked {
				if !errors.Is(err, ErrUnitMasked) {
					t.Fatalf("Install = %v, want ErrUnitMasked", err)
				}
				says(t, err, link+" is ", "and it is the first file by that name systemd finds")
				if len(runner.calls) != 0 {
					t.Errorf("commands were run:\n%v", runner.argv())
				}
				return
			}
			if err != nil {
				t.Fatalf("Install: %v", err)
			}
			if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
				t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
			}
		})
	}
}

// Go's flag package reads one dash as two, so `-state-dir` names the state
// directory as `--state-dir` does, and the daemon runs on the last one
// given: `serve --state-dir /B -state-dir /A` runs on /A. Neither reading of
// a command counted the one-dash spelling, and both said /B.
func TestTheStateDirectoryFlagIsReadWithOneDashOrTwo(t *testing.T) {
	for word, want := range map[string]struct {
		dir          string
		inline, flag bool
	}{
		"--state-dir":        {"", false, true},
		"-state-dir":         {"", false, true},
		"--state-dir=/A":     {"/A", true, true},
		"-state-dir=/A":      {"/A", true, true},
		"-state-dir=":        {"", true, true},
		"---state-dir":       {},
		"state-dir":          {},
		"--state-dirs":       {},
		"-state-dir/A":       {},
		"x-state-dir":        {},
		"--source-state-dir": {},
		"":                   {},
		"-":                  {},
		"--":                 {},
	} {
		dir, inline, flag := stateDirFlag(word)
		if dir != want.dir || inline != want.inline || flag != want.flag {
			t.Errorf("stateDirFlag(%q) = %q, %v, %v, want %q, %v, %v", word, dir, inline, flag, want.dir, want.inline, want.flag)
		}
	}

	for name, tc := range map[string]struct {
		argv []string
		dir  string
		ok   bool
	}{
		"two dashes":                 {[]string{"/b", "serve", "--state-dir", "/A"}, "/A", true},
		"one dash":                   {[]string{"/b", "serve", "-state-dir", "/A"}, "/A", true},
		"one dash and =":             {[]string{"/b", "serve", "-state-dir=/A"}, "/A", true},
		"two, the second with one":   {[]string{"/b", "serve", "--state-dir", "/B", "-state-dir", "/A"}, "", false},
		"two, the first with one":    {[]string{"/b", "serve", "-state-dir", "/A", "--state-dir", "/B"}, "", false},
		"two, the second with one =": {[]string{"/b", "serve", "--state-dir=/B", "-state-dir=/A"}, "", false},
		"one dash and nothing after": {[]string{"/b", "serve", "-state-dir"}, "", false},
		"one dash, not a whole path": {[]string{"/b", "serve", "-state-dir", "A"}, "", false},
	} {
		if dir, ok := startedStateDir(tc.argv); dir != tc.dir || ok != tc.ok {
			t.Errorf("%s: startedStateDir(%q) = %q, %v, want %q, %v", name, tc.argv, dir, ok, tc.dir, tc.ok)
		}
	}
}
