package supervise

import (
	"context"
	"errors"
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

// calling is a systemd that answers id when it is asked whose the service's name is. asked
// is how often it was.
func calling(opts *Options, id string, asked *int) {
	opts.Show = func(unit string, properties []string) (string, error) {
		if unit == ourName && strings.Join(properties, ",") == "Id,FragmentPath" {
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

// What an uninstall does goes by what is at the unit's path, and by whose systemd has the
// service's name as, which it is asked once. In an answer, BESIDE is the directory the unit
// is in, and ASIDE one that systemd loads nothing from.
func TestUninstallGoesByWhatIsAtTheUnitsPath(t *testing.T) {
	ours, own := []string{stops, disables, rereads}, "Id="+ourName+"\nFragmentPath=BESIDE/"+ourName+"\n"
	// A change of path after systemd read it as a link to another unit.
	another := "Id=another.service\nFragmentPath=BESIDE/another.service\n"
	aside := func(name string) string { return "Id=" + name + "\nFragmentPath=ASIDE/" + name + "\n" }
	then := func(first, second func(t *testing.T, path, aside string)) func(t *testing.T, path, aside string) {
		return func(t *testing.T, path, aside string) { first(t, path, aside); second(t, path, aside) }
	}
	without := func(t *testing.T, path, _ string) {
		must(t, os.Remove(filepath.Join(filepath.Dir(path), "another.service")))
	}
	file := func(*testing.T, string, string) {}
	directory := func(t *testing.T, path, _ string) { must(t, errors.Join(os.Remove(path), os.Mkdir(path, 0o755))) }
	for what, c := range map[string]struct {
		put func(t *testing.T, path, aside string)
		id  string
		ran []string
		// unit is the other unit of the error, which is nil where it is empty.
		unit        string
		unconfirmed bool
		// path: it is systemd alone that has the name as the other unit's.
		path bool
	}{
		"a file":                           {put: file, id: own, ran: ours},
		"a link to a file kept elsewhere":  {put: keptAs(ourName), id: own, ran: ours},
		"one kept by another name":         {put: keptAs("kept.service"), id: aside("kept.service"), ran: ours},
		"a link that leads nowhere":        {put: linkTo("gone.service"), id: own, ran: ours},
		"a link through what is a file":    {put: linkTo("another.service/gone.service"), id: own, ran: ours},
		"a link to itself":                 {put: linkTo(ourName), id: own, ran: ours},
		"a mask":                           {put: linkTo(os.DevNull), id: own, ran: ours},
		"another unit":                     {put: linkTo("another.service"), id: "Id=another.service\n", ran: []string{rereads}, unit: "another.service"},
		"another, by systemd's own name":   {put: linkTo("another.service"), id: "Id=third.service\n", ran: []string{rereads}, unit: "third.service", path: true},
		"another, and the service is ours": {put: linkTo("another.service"), id: "Id=" + ourName + "\n", ran: []string{stops, rereads}},
		"another, and an empty name":       {put: linkTo("another.service"), id: "Id=\n", ran: []string{rereads}, unit: "another.service", unconfirmed: true},
		"another, and other lines":         {put: linkTo("another.service"), id: "ActiveState=active\nMainPID=7\n", ran: []string{rereads}, unit: "another.service", unconfirmed: true},
		"another, and two names":           {put: linkTo("another.service"), id: "Id=" + ourName + "\nId=another.service\n", ran: []string{rereads}, unit: "another.service", unconfirmed: true},
		"another, and another property":    {put: linkTo("another.service"), id: "Names=" + ourName + "\nId=another.service\n", ran: []string{rereads}, unit: "another.service"},
		"another, and a path":              {put: linkTo("another.service"), id: "Id=a/third.service\n", ran: []string{rereads}, unit: "another.service", unconfirmed: true},
		"another, and words":               {put: linkTo("another.service"), id: "Id=a third.service\n", ran: []string{rereads}, unit: "another.service", unconfirmed: true},
		"an empty directory":               {put: directory, id: "Id=\n", ran: ours},
		"another, and no name of a unit":   {put: linkTo("another.service"), id: "Id=x\n", ran: []string{rereads}, unit: "another.service", unconfirmed: true},
		"another, and no answer":           {put: linkTo("another.service"), id: "no answer", ran: []string{rereads}, unit: "another.service", unconfirmed: true},
		"another, in another of systemd's directories": {put: func(t *testing.T, path, _ string) {
			lib := filepath.Join(filepath.Dir(path), "../../../usr/lib/systemd/system")
			must(t, os.MkdirAll(lib, 0o755))
			must(t, os.WriteFile(filepath.Join(lib, "packaged.service"), nil, 0o644))
			replace(t, path, filepath.Join(lib, "packaged.service"))
		}, id: "Id=\n", ran: []string{rereads}, unit: "packaged.service", unconfirmed: true},
		"another, itself a link to a file kept elsewhere": {put: func(t *testing.T, path, aside string) {
			kept := filepath.Join(aside, "kept.service")
			must(t, os.Rename(filepath.Join(filepath.Dir(path), "another.service"), kept))
			must(t, os.Symlink(kept, filepath.Join(filepath.Dir(path), "another.service")))
			replace(t, path, "another.service")
		}, id: "Id=another.service\n", ran: []string{rereads}, unit: "another.service"},
		"another, kept elsewhere by the service's name, and no answer": {put: func(t *testing.T, path, aside string) {
			must(t, os.Rename(path, filepath.Join(aside, ourName)))
			replace(t, filepath.Join(filepath.Dir(path), "another.service"), filepath.Join(aside, ourName))
			replace(t, path, "another.service")
		}, id: "no answer", ran: []string{rereads}, unit: "another.service", unconfirmed: true},
		"another, through a third unit's name and two links elsewhere": {put: func(t *testing.T, path, aside string) {
			must(t, os.Mkdir(filepath.Join(aside, "in"), 0o755))
			must(t, os.Symlink(filepath.Join(aside, "in", "one"), filepath.Join(filepath.Dir(path), "third.service")))
			must(t, os.Symlink("../two", filepath.Join(aside, "in", "one")))
			must(t, os.Symlink(filepath.Join(filepath.Dir(path), "another.service"), filepath.Join(aside, "two")))
			replace(t, path, "third.service")
		}, id: "Id=\n", ran: []string{rereads}, unit: "another.service", unconfirmed: true},
		"a directory above": {put: linkTo(".."), id: own, ran: ours},
		"the service's own name in one of them": {put: func(t *testing.T, path, _ string) {
			lib := filepath.Join(filepath.Dir(path), "../../../usr/lib/systemd/system")
			must(t, os.MkdirAll(lib, 0o755))
			must(t, os.WriteFile(filepath.Join(lib, ourName), nil, 0o644))
			replace(t, path, filepath.Join(lib, ourName))
		}, id: "Id=\n", ran: ours},
		// Another unit's by systemd's word, whatever is at the path.
		"a file, and another's":                            {put: file, id: another, ran: []string{rereads}, unit: "another.service", path: true},
		"a file, and one that is gone":                     {put: without, id: another, ran: []string{rereads}, unit: "another.service", path: true},
		"a file, and one with no file":                     {put: file, id: "Id=gone.service\nFragmentPath=\n", ran: []string{rereads}, unit: "gone.service", path: true},
		"a file, and a name alone":                         {put: file, id: "Id=gone.service\n", ran: []string{rereads}, unit: "gone.service", path: true},
		"a file, and one linked from elsewhere":            {put: without, id: aside("another.service"), ran: []string{rereads}, unit: "another.service", path: true},
		"kept elsewhere, and another's":                    {put: keptAs("kept.service"), id: another, ran: []string{rereads}, unit: "another.service", path: true},
		"kept elsewhere, and one that is gone":             {put: then(without, keptAs("kept.service")), id: another, ran: []string{rereads}, unit: "another.service", path: true},
		"kept elsewhere by an installed unit's name, read": {put: keptAs("another.service"), id: aside("another.service"), ran: []string{rereads}, unit: "another.service", path: true},
		"kept elsewhere, and another's file there":         {put: keptAs("kept.service"), id: aside("gone.service"), ran: []string{rereads}, unit: "gone.service", path: true},
		"kept elsewhere, and no file":                      {put: keptAs("kept.service"), id: "Id=kept.service\nFragmentPath=\n", ran: []string{rereads}, unit: "kept.service", path: true},
		"a link that leads nowhere, and another's":         {put: linkTo("gone.service"), id: another, ran: []string{rereads}, unit: "another.service", path: true},
		"another that is gone":                             {put: then(linkTo("another.service"), without), id: another, ran: []string{rereads}, unit: "another.service", path: true},
		"a link to itself, and another's":                  {put: linkTo(ourName), id: another, ran: []string{rereads}, unit: "another.service", path: true},
		"a mask, and another's":                            {put: linkTo(os.DevNull), id: another, ran: []string{rereads}, unit: "another.service", path: true},
		"a directory, and another's":                       {put: directory, id: another, ran: []string{rereads}, unit: "another.service", path: true},
		// The service's own by another name: its file is the one systemd read.
		"kept elsewhere by way of a link": {put: then(keptAs("kept.service"), func(t *testing.T, path, aside string) {
			must(t, os.Symlink(aside, filepath.Join(aside, "by")))
			replace(t, path, filepath.Join(aside, "by", "kept.service"))
		}), id: aside("kept.service"), ran: ours},
		"kept elsewhere, and read by way of a link": {put: then(keptAs("kept.service"), func(t *testing.T, _, aside string) {
			must(t, os.Symlink(aside, filepath.Join(aside, "by")))
		}), id: "Id=kept.service\nFragmentPath=ASIDE/by/kept.service\n", ran: ours},
		"kept elsewhere by a relative link in a linked directory": {put: then(keptAs("kept.service"), func(t *testing.T, path, aside string) {
			must(t, os.MkdirAll(filepath.Join(aside, "in", "deep"), 0o755))
			must(t, os.Symlink("in/deep", filepath.Join(aside, "by")))
			must(t, os.Rename(filepath.Join(aside, "kept.service"), filepath.Join(aside, "in", "kept.service")))
			must(t, os.Symlink("../kept.service", filepath.Join(aside, "by", "one.service")))
			replace(t, path, filepath.Join(aside, "by", "one.service"))
		}), id: "Id=kept.service\nFragmentPath=ASIDE/by/../kept.service\n", ran: ours},
		"kept elsewhere through a link by an installed unit's name": {put: then(keptAs("kept.service"), func(t *testing.T, path, aside string) {
			must(t, os.Symlink("kept.service", filepath.Join(aside, "another.service")))
			replace(t, path, filepath.Join(aside, "another.service"))
		}), id: own, ran: []string{stops, rereads}},
		// Whether a disable would be another unit's too is not known, so none is run.
		"a link by way of a directory that leads round": {put: func(t *testing.T, path, aside string) {
			must(t, os.Symlink("round", filepath.Join(aside, "round")))
			replace(t, path, filepath.Join(aside, "round", "another.service"))
		}, id: own, ran: []string{stops, rereads}},
		"kept elsewhere, and the directory is gone": {put: then(keptAs("kept.service"), func(t *testing.T, path, aside string) {
			must(t, os.Rename(filepath.Join(aside, "kept.service"), filepath.Join(filepath.Dir(path), "..", "kept")))
			must(t, os.Remove(aside))
		}), id: aside("kept.service"), ran: ours},
		"kept elsewhere by way of a file, by an installed unit's name": {put: linkTo("another.service/another.service"), id: own, ran: []string{stops, rereads}},
		"kept elsewhere, and that file is gone": {put: then(keptAs("kept.service"), func(t *testing.T, _, aside string) {
			must(t, os.Remove(filepath.Join(aside, "kept.service")))
		}), id: aside("kept.service"), ran: ours},
		"kept elsewhere by an installed unit's name": {put: keptAs("another.service"), id: own, ran: []string{stops, rereads}},
		"a file, and no answer":                      {put: file, id: "no answer", ran: ours},
		"kept elsewhere, and no answer":              {put: keptAs("kept.service"), id: "no answer", ran: ours},
		"a file, and no name of a unit":              {put: file, id: "Id=x\nFragmentPath=BESIDE/another.service\n", ran: ours},
	} {
		t.Run(what, func(t *testing.T) {
			kept := ""
			opts, path, said := uninstalled(t, func(t *testing.T, path, aside string) { kept = aside; c.put(t, path, aside) })
			led := ""
			if at, err := os.Lstat(path); err == nil && at.Mode()&fs.ModeSymlink != 0 {
				led, _ = filepath.EvalSymlinks(path)
			}
			text, unread := os.ReadFile(led)
			asked := 0
			calling(&opts, strings.NewReplacer("BESIDE", filepath.Dir(path), "ASIDE", kept).Replace(c.id), &asked)
			runner := &fakeRunner{}
			err := Uninstall(context.Background(), opts, runner)
			runner.wants(t, c.ran...)
			if asked != 1 {
				t.Errorf("systemd was asked whose the name is %d times, want once", asked)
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
				// It is another service where a link leads to it, and no more than a unit
				// where systemd alone has the name as that one's.
				want := "the service's file was a link to another service, " + c.unit + ". The link was removed"
				if c.path {
					want = "systemd had the service's name as the unit " + c.unit + ". What was at the service's path was removed"
				}
				want += ", and " + c.unit + " was left as it was: it was neither stopped nor disabled"
				if c.unconfirmed {
					want += ". systemd did not say whether it still had this service under its own name, so this service may still be running"
				}
				if err.Error() != want {
					t.Errorf("it says: %v\nwant: %s", err, want)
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

// What systemd 239 and 257 answer for each state of the service's path, as they were asked,
// and what is run by the service's name then. No state stops or disables the other unit.
func TestUninstallByWhatEachSystemdAnswers(t *testing.T) {
	own, beside := "Id="+ourName+"\nFragmentPath=BESIDE/"+ourName+"\n", "Id=another.service\nFragmentPath=BESIDE/another.service\n"
	aside := func(name string) string { return "Id=" + name + "\nFragmentPath=ASIDE/" + name + "\n" }
	other := func(path string) string { return filepath.Join(filepath.Dir(path), "another.service") }
	// The other unit is a link to a file kept elsewhere.
	linked := func(t *testing.T, path, aside string) {
		must(t, os.Rename(other(path), filepath.Join(aside, "another.service")))
		must(t, os.Symlink(filepath.Join(aside, "another.service"), other(path)))
	}
	gone := func(t *testing.T, path, _ string) { must(t, os.Remove(other(path))) }
	file := func(*testing.T, string, string) {}
	then := func(all ...func(t *testing.T, path, aside string)) func(t *testing.T, path, aside string) {
		return func(t *testing.T, path, aside string) {
			for _, put := range all {
				put(t, path, aside)
			}
		}
	}
	both, stop, none := []string{stops, disables, rereads}, []string{stops, rereads}, []string{rereads}
	for what, c := range map[string]struct {
		put  func(t *testing.T, path, aside string)
		says [2]string   // 239 and 257
		runs [2][]string // and what is run for each
	}{
		"a file":                      {file, [2]string{own, own}, [2][]string{both, both}},
		"a link to another, not read": {linkTo("another.service"), [2]string{own, own}, [2][]string{stop, stop}},
		"a link to another, read, and that one stopped":    {linkTo("another.service"), [2]string{beside, beside}, [2][]string{none, none}},
		"kept elsewhere, read":                             {keptAs("kept.service"), [2]string{aside("kept.service"), own}, [2][]string{both, both}},
		"kept elsewhere by an installed name, not read":    {keptAs("another.service"), [2]string{own, own}, [2][]string{stop, stop}},
		"kept elsewhere by an installed name, read":        {keptAs("another.service"), [2]string{aside("another.service"), own}, [2][]string{none, stop}},
		"read as another's, and then that one's file gone": {then(linkTo("another.service"), gone), [2]string{beside, beside}, [2][]string{none, none}},
		"read as another's, and then a file":               {file, [2]string{beside, beside}, [2][]string{none, none}},
		"read as another's, and then kept elsewhere":       {keptAs("kept.service"), [2]string{beside, beside}, [2][]string{none, none}},
		"another is a link, read":                          {then(linked, linkTo("another.service")), [2]string{aside("another.service"), beside}, [2][]string{none, none}},
		"another is a link, read, and then a file":         {linked, [2]string{aside("another.service"), beside}, [2][]string{none, none}},
		"another is a link, read, and then both gone":      {then(linked, gone), [2]string{aside("another.service"), beside}, [2][]string{none, none}},
		"kept elsewhere, read, and then that file gone": {then(keptAs("kept.service"), func(t *testing.T, _, aside string) {
			must(t, os.Remove(filepath.Join(aside, "kept.service")))
		}), [2]string{aside("kept.service"), own}, [2][]string{both, both}},
		// 239 says of these three what it says of another unit that is gone, so the daemon is left.
		"kept elsewhere, read, and then a file": {file, [2]string{aside("kept.service"), own}, [2][]string{none, both}},
		"kept elsewhere, read, and then by another name": {then(keptAs("kept.service"), func(t *testing.T, path, aside string) {
			must(t, os.WriteFile(filepath.Join(aside, "again.service"), []byte("[Unit]\n"), 0o644))
			replace(t, path, filepath.Join(aside, "again.service"))
		}), [2]string{aside("kept.service"), own}, [2][]string{none, both}},
		"kept elsewhere, read, and then a mask": {then(keptAs("kept.service"), linkTo(os.DevNull)), [2]string{aside("kept.service"), own}, [2][]string{none, both}},
		"a link to nothing, read":               {linkTo("gone.service"), [2]string{"Id=" + ourName + "\nFragmentPath=\n", "Id=" + ourName + "\nFragmentPath=\n"}, [2][]string{both, both}},
		"a mask, read":                          {linkTo(os.DevNull), [2]string{"Id=" + ourName + "\nFragmentPath=/dev/null\n", own}, [2][]string{both, both}},
	} {
		for i, release := range []string{"239", "257"} {
			t.Run(what+", "+release, func(t *testing.T) {
				kept := ""
				opts, path, _ := uninstalled(t, func(t *testing.T, path, aside string) { kept = aside; c.put(t, path, aside) })
				asked := 0
				calling(&opts, strings.NewReplacer("BESIDE", filepath.Dir(path), "ASIDE", kept).Replace(c.says[i]), &asked)
				runner := &fakeRunner{}
				err := Uninstall(context.Background(), opts, runner)
				runner.wants(t, c.runs[i]...)
				var other *OtherUnitError
				if left := len(c.runs[i]) == 1; errors.As(err, &other) != left || !left && err != nil {
					t.Errorf("Uninstall = %v", err)
				}
				if _, err := os.Lstat(path); !errors.Is(err, fs.ErrNotExist) {
					t.Errorf("the path: %v", err)
				}
				if left := names(t, filepath.Join(filepath.Dir(path), "multi-user.target.wants")); left != "another.service" {
					t.Errorf("enabled are %q, want the other unit alone", left)
				}
			})
		}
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

// A removal that fails after the service is stopped is the error, and a stop that was
// refused before it is in it.
func TestUninstallThatCannotRemoveTheUnitSaysThatTheStopWasRefused(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		for _, fails := range []string{"stop", "nothing"} {
			t.Run(goos+", "+fails, func(t *testing.T) {
				opts := options(t, goos)
				path := writeUnit(t, opts, unitOf(opts))
				if goos == "linux" {
					must(t, errors.Join(os.Remove(path), os.MkdirAll(filepath.Join(path, "in"), 0o755)))
				} else if os.Getuid() == 0 {
					t.Skip("root removes it all the same")
				} else {
					must(t, os.Chmod(filepath.Dir(path), 0o555))
					t.Cleanup(func() { os.Chmod(filepath.Dir(path), 0o755) })
				}
				asked := 0
				calling(&opts, "Id="+ourName+"\n", &asked)
				var runner Runner = &only{fails: fails}
				if goos == "darwin" && fails == "stop" {
					withLaunchctl(t, "echo 'Operation not permitted'; exit 1")
					runner = Exec{Stderr: opts.Out}
				}
				err := Uninstall(context.Background(), opts, runner)
				var stop *StopError
				var at *fs.PathError
				if !errors.As(err, &at) || at.Path != path || errors.As(err, &stop) != (fails == "stop") {
					t.Fatalf("Uninstall = %v", err)
				}
				says(t, err, "removing "+path)
				if fails == "stop" {
					says(t, err, "the supervisor did not stop the daemon: ")
				}
				if _, err := os.Lstat(path); err != nil {
					t.Error(err)
				}
			})
		}
	}
}

// What a disable took away is said as its doing.
func TestUninstallSaysWhatTheDisableRemoved(t *testing.T) {
	opts, path, said := uninstalled(t, keptAs("kept.service"))
	asked := 0
	calling(&opts, "Id="+ourName+"\n", &asked)
	err := Uninstall(context.Background(), opts, disabling{&fakeRunner{}, path})
	if err != nil || !strings.Contains(said.String(), "systemctl removed "+path+"\n") || strings.Contains(said.String(), "no unit at") {
		t.Errorf("Uninstall = %v, and says\n%s", err, said)
	}
}

// disabling is a systemctl whose disable removes the unit, as it does a link.
type disabling struct {
	*fakeRunner
	path string
}

func (d disabling) Run(ctx context.Context, name string, args ...string) error {
	if args[0] == "disable" {
		if err := os.Remove(d.path); err != nil {
			return err
		}
	}
	return d.fakeRunner.Run(ctx, name, args...)
}

// An OtherUnitError says that the rest was done. Where the link cannot be removed, or
// systemd not be told, that is the error, with the other unit named.
func TestUninstallBesideAnotherUnitThatDoesNotFinishSaysAtWhat(t *testing.T) {
	aFile := func(*testing.T, string, string) {}
	for what, c := range map[string]struct {
		put func(t *testing.T, path, aside string)
		id  string
	}{
		"a link":                {linkTo("another.service"), "Id=another.service\n"},
		"a link, and no answer": {linkTo("another.service"), "Id=\n"},
		"a file":                {aFile, "Id=another.service\n"},
	} {
		for _, fails := range []string{"the removal", "daemon-reload"} {
			t.Run(what+", "+fails, func(t *testing.T) {
				opts, path, _ := uninstalled(t, c.put)
				asked := 0
				calling(&opts, c.id, &asked)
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
				says(t, err, "supervise: the service's file or its name was the unit another.service's, which was left as it was, and the uninstall did not finish: ")
				if fails == "the removal" {
					if !errors.Is(err, fs.ErrPermission) || len(runner.calls) != 0 {
						t.Errorf("Uninstall = %v, after %v", err, runner.argv())
					}
					return
				}
				says(t, err, "daemon-reload: exit status 1", "what was at the service's path was removed")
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

// Whether a unit is installed by a name is not known where one of systemd's directories
// cannot be looked at, so a service that systemd calls by it is not told from that unit.
func TestUninstallWhereAUnitDirectoryCannotBeLookedAtStopsNothing(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("root looks at it")
	}
	kept := ""
	opts, path, _ := uninstalled(t, func(t *testing.T, path, aside string) { kept = aside; keptAs("kept.service")(t, path, aside) })
	lib := filepath.Join(filepath.Dir(path), "../../../usr/lib/systemd/system")
	must(t, os.MkdirAll(lib, 0o755))
	must(t, os.Chmod(lib, 0))
	t.Cleanup(func() { os.Chmod(lib, 0o755) })
	asked := 0
	calling(&opts, "Id=kept.service\nFragmentPath="+filepath.Join(kept, "kept.service")+"\n", &asked)
	runner := &fakeRunner{}
	err := Uninstall(context.Background(), opts, runner)
	runner.wants(t, rereads)
	var other *OtherUnitError
	if !errors.As(err, &other) || other.Unit != "kept.service" {
		t.Errorf("Uninstall = %v, want an OtherUnitError for kept.service", err)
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
		// What is at the state directory's path, where that is no directory.
		put func(t *testing.T, path string)
	}{
		"a process":               {holders: []state.LockHolder{{PID: 4242, Command: "6net"}}, names: "4242"},
		"nobody":                  {},
		"this one":                {holders: []state.LockHolder{{PID: os.Getpid()}}},
		"one that is not named":   {holders: []state.LockHolder{{}}},
		"one that has ended":      {holders: []state.LockHolder{{PID: 4242, Ended: true}}},
		"a table that is not had": {unread: state.ErrNoLockTable},
		"a link for a directory": {holders: []state.LockHolder{{PID: 4242, Command: "6net"}}, put: func(t *testing.T, path string) {
			must(t, os.Symlink(t.TempDir(), path))
		}},
	} {
		t.Run(what, func(t *testing.T) {
			opts, _, said := uninstalled(t, linkTo("another.service"))
			must(t, os.MkdirAll(opts.StateDir, 0o700))
			if c.put != nil {
				must(t, os.Remove(opts.StateDir))
				c.put(t, opts.StateDir)
			}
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
