package supervise

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
	"golang.org/x/sys/unix"
)

const (
	stops, disables, rereads = "systemctl stop 6net-connector", "systemctl disable 6net-connector", "systemctl daemon-reload"
	ourName                  = "6net-connector.service"
)

// calling is a systemd that has the service's name as id's. asked is how often it was
// asked whose the name is.
func calling(opts *Options, id string, asked *int) {
	opts.Show = func(unit string, properties []string) (string, error) {
		if strings.Join(properties, ",") == "Id" {
			*asked++
			if id == "no answer" {
				return "", errors.New("no answer")
			}
			return id, nil
		}
		return "ActiveState=inactive\nMainPID=0\n", nil
	}
}

// uninstalled is what an uninstall on Linux is run over: what put leaves at the unit's
// path, which it is given with a directory aside that systemd loads nothing from.
func uninstalled(t *testing.T, put func(t *testing.T, path, aside string)) (opts Options, path string, said *strings.Builder) {
	t.Helper()
	opts = options(t, "linux")
	path = writeUnit(t, opts, unitOf(opts))
	must(t, os.WriteFile(filepath.Join(filepath.Dir(path), "another.service"), []byte("[Unit]\n"), 0o644))
	wants := filepath.Join(filepath.Dir(path), "multi-user.target.wants")
	must(t, os.MkdirAll(wants, 0o755))
	must(t, os.Symlink("/etc/systemd/system/"+ourName, filepath.Join(wants, ourName)))
	must(t, os.Symlink("/etc/systemd/system/another.service", filepath.Join(wants, "another.service")))
	put(t, path, t.TempDir())
	said = &strings.Builder{}
	opts.Out = said
	return opts, path, said
}

func linkTo(name string) func(t *testing.T, path, aside string) {
	return func(t *testing.T, path, aside string) { replace(t, path, name) }
}

func keptAs(name string) func(t *testing.T, path, aside string) {
	return func(t *testing.T, path, aside string) {
		must(t, os.Rename(path, filepath.Join(aside, name)))
		must(t, os.Symlink(filepath.Join(aside, name), path))
	}
}

// What an uninstall does goes by what is at the unit's path, and only where that is a
// link to another unit by what systemd calls the service.
func TestUninstallGoesByWhatIsAtTheUnitsPath(t *testing.T) {
	ours := []string{stops, disables, rereads}
	for what, c := range map[string]struct {
		put func(t *testing.T, path, aside string)
		id  string
		ran []string
		// unit is the other unit of the error, which is nil where it is empty.
		unit        string
		unconfirmed bool
		asked       int
	}{
		"a file":                           {put: func(*testing.T, string, string) {}, id: "Id=another.service\n", ran: ours},
		"a link to a file kept elsewhere":  {put: keptAs(ourName), id: "Id=another.service\n", ran: ours},
		"one kept by another name":         {put: keptAs("kept.service"), id: "Id=kept.service\n", ran: ours},
		"a link that leads nowhere":        {put: linkTo("gone.service"), id: "Id=another.service\n", ran: ours},
		"a link through what is a file":    {put: linkTo("another.service/gone.service"), id: "Id=another.service\n", ran: ours},
		"a link to itself":                 {put: linkTo(ourName), id: "Id=another.service\n", ran: ours},
		"a mask":                           {put: linkTo(os.DevNull), id: "Id=another.service\n", ran: ours},
		"another unit":                     {put: linkTo("another.service"), id: "Id=another.service\n", ran: []string{rereads}, unit: "another.service", asked: 1},
		"another, by systemd's own name":   {put: linkTo("another.service"), id: "Id=third.service\n", ran: []string{rereads}, unit: "third.service", asked: 1},
		"another, and the service is ours": {put: linkTo("another.service"), id: "Id=" + ourName + "\n", ran: []string{stops, rereads}, asked: 1},
		"another, and an empty name":       {put: linkTo("another.service"), id: "Id=\n", ran: []string{rereads}, unit: "another.service", unconfirmed: true, asked: 1},
		"another, and other lines":         {put: linkTo("another.service"), id: "ActiveState=active\nMainPID=7\n", ran: []string{rereads}, unit: "another.service", unconfirmed: true, asked: 1},
		"another, and two names":           {put: linkTo("another.service"), id: "Id=" + ourName + "\nId=another.service\n", ran: []string{rereads}, unit: "another.service", unconfirmed: true, asked: 1},
		"another, and no name of a unit":   {put: linkTo("another.service"), id: "Id=x\n", ran: []string{rereads}, unit: "another.service", unconfirmed: true, asked: 1},
		"another, and no answer":           {put: linkTo("another.service"), id: "no answer", ran: []string{rereads}, unit: "another.service", unconfirmed: true, asked: 1},
		"another, in another of systemd's directories": {put: func(t *testing.T, path, _ string) {
			lib := filepath.Join(filepath.Dir(path), "../../../usr/lib/systemd/system")
			must(t, os.MkdirAll(lib, 0o755))
			must(t, os.WriteFile(filepath.Join(lib, "packaged.service"), nil, 0o644))
			replace(t, path, filepath.Join(lib, "packaged.service"))
		}, id: "Id=\n", ran: []string{rereads}, unit: "packaged.service", unconfirmed: true, asked: 1},
		"another, itself a link to a file kept elsewhere": {put: func(t *testing.T, path, aside string) {
			kept := filepath.Join(aside, "kept.service")
			must(t, os.Rename(filepath.Join(filepath.Dir(path), "another.service"), kept))
			must(t, os.Symlink(kept, filepath.Join(filepath.Dir(path), "another.service")))
			replace(t, path, "another.service")
		}, id: "Id=another.service\n", ran: []string{rereads}, unit: "another.service", asked: 1},
		"another, kept elsewhere by the service's name, and no answer": {put: func(t *testing.T, path, aside string) {
			must(t, os.Rename(path, filepath.Join(aside, ourName)))
			replace(t, filepath.Join(filepath.Dir(path), "another.service"), filepath.Join(aside, ourName))
			replace(t, path, "another.service")
		}, id: "no answer", ran: []string{rereads}, unit: "another.service", unconfirmed: true, asked: 1},
		"another, through a third unit's name and two links elsewhere": {put: func(t *testing.T, path, aside string) {
			must(t, os.Mkdir(filepath.Join(aside, "in"), 0o755))
			must(t, os.Symlink(filepath.Join(aside, "in", "one"), filepath.Join(filepath.Dir(path), "third.service")))
			must(t, os.Symlink("../two", filepath.Join(aside, "in", "one")))
			must(t, os.Symlink(filepath.Join(filepath.Dir(path), "another.service"), filepath.Join(aside, "two")))
			replace(t, path, "third.service")
		}, id: "Id=\n", ran: []string{rereads}, unit: "another.service", unconfirmed: true, asked: 1},
		"a directory above": {put: linkTo(".."), id: "Id=another.service\n", ran: ours},
		"the service's own name in one of them": {put: func(t *testing.T, path, _ string) {
			lib := filepath.Join(filepath.Dir(path), "../../../usr/lib/systemd/system")
			must(t, os.MkdirAll(lib, 0o755))
			must(t, os.WriteFile(filepath.Join(lib, ourName), nil, 0o644))
			replace(t, path, filepath.Join(lib, ourName))
		}, id: "Id=\n", ran: ours},
	} {
		t.Run(what, func(t *testing.T) {
			opts, path, said := uninstalled(t, c.put)
			led := ""
			if at, err := os.Lstat(path); err == nil && at.Mode()&fs.ModeSymlink != 0 {
				led, _ = filepath.EvalSymlinks(path)
			}
			text, unread := os.ReadFile(led)
			asked := 0
			calling(&opts, c.id, &asked)
			runner := &fakeRunner{}
			err := Uninstall(context.Background(), opts, runner)
			runner.wants(t, c.ran...)
			if asked != c.asked {
				t.Errorf("systemd was asked whose the name is %d times, want %d", asked, c.asked)
			}
			var other *OtherUnitError
			var stop *StopError
			switch {
			case c.unit == "" && err != nil:
				t.Errorf("Uninstall = %v", err)
			case c.unit == "":
			case !errors.As(err, &other) || errors.As(err, &stop):
				t.Errorf("Uninstall = %v, want an OtherUnitError and no StopError", err)
			default:
				if other.Unit != c.unit || other.Unconfirmed != c.unconfirmed {
					t.Errorf("Unit %q, Unconfirmed %t, want %q, %t", other.Unit, other.Unconfirmed, c.unit, c.unconfirmed)
				}
				says(t, err, c.unit, "left as it was")
				if strings.Contains(err.Error(), "may still be running") != c.unconfirmed {
					t.Errorf("Unconfirmed is %t, and it says: %v", c.unconfirmed, err)
				}
				if !strings.Contains(said.String(), "note: "+err.Error()) {
					t.Errorf("it is not said:\n%s", said)
				}
			}
			if _, err := os.Lstat(path); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("the path: %v", err)
			}
			wants := filepath.Join(filepath.Dir(path), "multi-user.target.wants")
			if left := names(t, wants); left != "another.service" {
				t.Errorf("enabled are %q, want the other unit alone", left)
			}
			if unread == nil {
				if now, err := os.ReadFile(led); err != nil || string(now) != string(text) {
					t.Errorf("what the link led to was changed: %v", err)
				}
			}
		})
	}
}

// A disable that fails after the stop is a line and no error: the service is stopped, and
// the link that enabled it goes with the unit. A stop that fails is a StopError, and the
// disable is run all the same.
func TestUninstallTellsAStopThatFailsFromADisable(t *testing.T) {
	for _, fails := range []string{"disable", "stop"} {
		opts, path, said := uninstalled(t, func(*testing.T, string, string) {})
		asked := 0
		calling(&opts, "Id=\n", &asked)
		runner := &only{fails: fails}
		err := Uninstall(context.Background(), opts, runner)
		runner.wants(t, stops, disables, rereads)
		var stop *StopError
		if errors.As(err, &stop) != (fails == "stop") || fails == "disable" && err != nil {
			t.Errorf("the %s failed: Uninstall = %v", fails, err)
		}
		if !strings.Contains(said.String(), "note: systemctl "+fails) {
			t.Errorf("the %s that failed is not said:\n%s", fails, said)
		}
		if left := names(t, filepath.Dir(path)); left != "another.service multi-user.target.wants" {
			t.Errorf("left are %q", left)
		}
	}
}

// An OtherUnitError says that the rest was done. Where the link cannot be removed, or
// systemd not be told, that is the error, with the other unit named.
func TestUninstallBesideAnotherUnitThatDoesNotFinishSaysAtWhat(t *testing.T) {
	for _, id := range []string{"Id=another.service\n", "Id=\n"} {
		for _, fails := range []string{"the removal", "daemon-reload"} {
			t.Run(fmt.Sprintf("%s, %q", fails, id), func(t *testing.T) {
				opts, path, _ := uninstalled(t, linkTo("another.service"))
				asked := 0
				calling(&opts, id, &asked)
				runner := &only{fails: fails}
				if fails == "the removal" {
					if os.Getuid() == 0 {
						t.Skip("root removes it all the same")
					}
					must(t, os.Chmod(filepath.Dir(path), 0o555))
					t.Cleanup(func() { os.Chmod(filepath.Dir(path), 0o755) })
				}
				err := Uninstall(context.Background(), opts, runner)
				var other *OtherUnitError
				var stop *StopError
				if err == nil || errors.As(err, &other) || errors.As(err, &stop) {
					t.Fatalf("Uninstall = %v, want what failed, and neither of the two", err)
				}
				says(t, err, "another.service", "left as it was", "did not finish")
				if fails == "the removal" {
					if !errors.Is(err, fs.ErrPermission) || len(runner.calls) != 0 {
						t.Errorf("Uninstall = %v, after %v", err, runner.argv())
					}
					return
				}
				says(t, err, "daemon-reload: exit status 1", "the link was removed")
				if _, err := os.Lstat(path); !errors.Is(err, fs.ErrNotExist) {
					t.Errorf("the link: %v", err)
				}
			})
		}
	}
}

// Whose a link is that cannot be followed is not known, so nothing is done about it.
func TestUninstallOverALinkThatCannotBeFollowedDoesNothing(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("root follows it")
	}
	opts, path, _ := uninstalled(t, func(t *testing.T, path, aside string) {
		shut := filepath.Join(aside, "shut")
		must(t, os.Mkdir(shut, 0o700))
		must(t, os.Rename(path, filepath.Join(shut, "kept.service")))
		must(t, os.Symlink(filepath.Join(shut, "kept.service"), path))
		must(t, os.Chmod(shut, 0))
		t.Cleanup(func() { os.Chmod(shut, 0o700) })
	})
	asked := 0
	calling(&opts, "Id=\n", &asked)
	runner := &fakeRunner{}
	err := Uninstall(context.Background(), opts, runner)
	var other *OtherUnitError
	if !errors.Is(err, fs.ErrPermission) || errors.As(err, &other) {
		t.Errorf("Uninstall = %v", err)
	}
	says(t, err, path, "Nothing was stopped, and nothing was removed")
	saysNoCommandToRunAgain(t, err)
	if _, err := os.Lstat(path); err != nil || len(runner.calls) != 0 {
		t.Errorf("the link: %v, after %v", err, runner.argv())
	}
}

// A file that something is mounted on cannot be removed, which is said before the service
// is stopped.
func TestUninstallOfAFileThatIsAMountPointStopsNothing(t *testing.T) {
	for _, booted := range []bool{true, false} {
		opts, path, _ := uninstalled(t, func(*testing.T, string, string) {})
		was := unitMountedOn
		t.Cleanup(func() { unitMountedOn = was })
		unitMountedOn = func(at string) bool { return at == path }
		asked := 0
		calling(&opts, "Id=\n", &asked)
		opts.Booted = func() bool { return booted }
		text, beside := read(t, path), names(t, filepath.Dir(path))
		runner := &fakeRunner{}
		err := Uninstall(context.Background(), opts, runner)
		var stop *StopError
		if !errors.Is(err, unix.EBUSY) || errors.As(err, &stop) {
			t.Fatalf("Uninstall = %v, want EBUSY and no StopError", err)
		}
		says(t, err, path, "is itself a mount point", "Nothing was stopped, and nothing was removed", "Take the mount away")
		saysNoCommandToRunAgain(t, err)
		if len(runner.calls) != 0 || read(t, path) != text || names(t, filepath.Dir(path)) != beside {
			t.Errorf("after %v there is %s", runner.argv(), names(t, filepath.Dir(path)))
		}
	}
}

// A systemd that does not run does not say whose the service's name is, and is not
// asked. What is no link to another unit is removed there as it ever was.
func TestUninstallWhereSystemdDoesNotRun(t *testing.T) {
	for what, c := range map[string]struct {
		put  func(t *testing.T, path, aside string)
		unit string
	}{
		"another unit":                    {linkTo("another.service"), "another.service"},
		"a file":                          {func(*testing.T, string, string) {}, ""},
		"a link to a file kept elsewhere": {keptAs("kept.service"), ""},
		"a link that leads nowhere":       {linkTo("gone.service"), ""},
		"a mask":                          {linkTo(os.DevNull), ""},
	} {
		t.Run(what, func(t *testing.T) {
			opts, path, said := uninstalled(t, c.put)
			asked := 0
			calling(&opts, "Id="+ourName+"\n", &asked)
			opts.Booted = func() bool { return false }
			runner := &fakeRunner{}
			err := Uninstall(context.Background(), opts, runner)
			var other *OtherUnitError
			if c.unit == "" && err != nil {
				t.Errorf("Uninstall = %v", err)
			} else if c.unit != "" && (!errors.As(err, &other) || other.Unit != c.unit || !other.Unconfirmed) {
				t.Errorf("Uninstall = %v, want an OtherUnitError for %s, unconfirmed", err, c.unit)
			}
			if none := strings.Contains(said.String(), "there was no service to stop"); none != (c.unit == "") || !strings.Contains(said.String(), "systemd is not running here") {
				t.Errorf("it says:\n%s", said)
			}
			if _, err := os.Lstat(path); !errors.Is(err, fs.ErrNotExist) || len(runner.calls) != 0 || asked != 0 {
				t.Errorf("the path: %v, after %v, systemd asked %d times", err, runner.argv(), asked)
			}
		})
	}
}

// A process that has the state directory is named beside the other unit: systemd knows a
// daemon of the service no longer, once it has read the name as another's.
func TestUninstallBesideAnotherUnitNamesWhoHasTheStateDirectory(t *testing.T) {
	for what, c := range map[string]struct {
		holders []state.LockHolder
		unread  error
		names   string
	}{
		"a process":               {holders: []state.LockHolder{{PID: 4242, Command: "6net"}}, names: "4242"},
		"nobody":                  {},
		"this one":                {holders: []state.LockHolder{{PID: os.Getpid()}}},
		"one that is not named":   {holders: []state.LockHolder{{}}},
		"one that has ended":      {holders: []state.LockHolder{{PID: 4242, Ended: true}}},
		"a table that is not had": {unread: state.ErrNoLockTable},
	} {
		t.Run(what, func(t *testing.T) {
			opts, _, said := uninstalled(t, linkTo("another.service"))
			must(t, os.MkdirAll(opts.StateDir, 0o700))
			asked := 0
			calling(&opts, "Id=another.service\n", &asked)
			opts.look = opts.looks()
			opts.look.locked = func(string) ([]state.LockHolder, error) { return c.holders, c.unread }
			err := Uninstall(context.Background(), opts, &fakeRunner{})
			var other *OtherUnitError
			if !errors.As(err, &other) {
				t.Fatalf("Uninstall = %v", err)
			}
			if strings.Contains(err.Error(), "lock table names") != (c.names != "") || !strings.Contains(err.Error(), c.names) || !strings.Contains(said.String(), err.Error()) {
				t.Errorf("it says %v\n%s", err, said)
			}
		})
	}
}
