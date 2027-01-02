package supervise

import (
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// atOnce fails the test where f is not over in a few seconds: an open that waits for the
// other end of a pipe never is.
func atOnce(t *testing.T, f func()) {
	t.Helper()
	over := make(chan struct{})
	go func() { defer close(over); f() }()
	select {
	case <-over:
	case <-time.After(5 * time.Second):
		t.Fatal("still waiting after five seconds")
	}
}

// writer stands in for what writes the text of the service's file.
func writer(t *testing.T, write func(*os.File, []byte) error) {
	t.Helper()
	was := writeUnitText
	t.Cleanup(func() { writeUnitText = was })
	writeUnitText = write
}

func names(t *testing.T, dir string) string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	must(t, err)
	var all []string
	for _, entry := range entries {
		all = append(all, entry.Name())
	}
	return strings.Join(all, " ")
}

// roads are the ways an install comes to write the service's file, by what it does to
// the service.
func roads(t *testing.T, each func(t *testing.T, road func(*testing.T) *starts, first bool)) {
	for _, goos := range []string{"linux", "darwin"} {
		for name, road := range map[string]struct {
			of    func(*testing.T) *starts
			first bool
		}{
			"first, with an enrollment": {func(t *testing.T) *starts { return firstInstall(t, goos, true) }, true},
			"first, with nothing to stage": {func(t *testing.T) *starts {
				s := firstInstall(t, goos, true)
				unenrolled(t, &s.opts)
				return s
			}, true},
			"over a service, with an enrollment": {func(t *testing.T) *starts { return again(t, goos, true, true) }, false},
			"a restart":                          {func(t *testing.T) *starts { return again(t, goos, true, false) }, false},
			"of the same again": {func(t *testing.T) *starts {
				opts, runner := served(t, goos)
				exchanged(t, opts.StateDir)
				return startsOf(t, opts, runner)
			}, false},
		} {
			t.Run(goos+", "+name, func(t *testing.T) {
				each(t, func(t *testing.T) *starts {
					s := road.of(t)
					s.opts.BeforeStart = nil
					return s
				}, road.first)
			})
		}
	}
}

// The service's file is the earlier one or the new one, whole: the new one is another
// file under the same name, and the earlier one is never written in.
func TestAnInstallPutsTheServicesFileInPlaceWhole(t *testing.T) {
	roads(t, func(t *testing.T, road func(*testing.T) *starts, first bool) {
		s := road(t)
		var earlier *os.File
		var had string
		if !first {
			had = read(t, s.unit)
			var err error
			earlier, err = os.Open(s.unit)
			must(t, err)
			defer earlier.Close()
		}
		write := writeUnitText
		writer(t, func(f *os.File, text []byte) error {
			if name := filepath.Base(f.Name()); filepath.Dir(f.Name()) != filepath.Dir(s.unit) || !ours(filepath.Base(s.unit)).MatchString(name) {
				t.Errorf("written as %s, for %s", f.Name(), s.unit)
			}
			must(t, write(f, text))
			if now, err := os.ReadFile(s.unit); first != errors.Is(err, fs.ErrNotExist) || string(now) != had {
				t.Errorf("before the new file has its name the service's is %q, %v", now, err)
			}
			return nil
		})
		must(t, Install(context.Background(), s.opts, s.runner))

		info, err := os.Lstat(s.unit)
		must(t, err)
		if info.Mode() != 0o644 {
			t.Errorf("the service's file has mode %v", info.Mode())
		}
		if !strings.Contains(read(t, s.unit), s.opts.StateDir) {
			t.Errorf("the service's file is not the new one: %q", read(t, s.unit))
		}
		if earlier != nil {
			at, err := earlier.Stat()
			must(t, err)
			if os.SameFile(at, info) {
				t.Error("the new text was written in the earlier file")
			}
		}
		if all := names(t, filepath.Dir(s.unit)); strings.Contains(all, "."+filepath.Base(s.unit)) {
			t.Errorf("something was left beside it: %s", all)
		}
	})
}

// A write that fails leaves the earlier file, or none where there was none, and nothing
// beside it.
func TestAFailedWriteLeavesTheEarlierServicesFile(t *testing.T) {
	roads(t, func(t *testing.T, road func(*testing.T) *starts, first bool) {
		s := road(t)
		had, _ := os.ReadFile(s.unit)
		writer(t, func(f *os.File, text []byte) error {
			_, err := f.Write(text[:len(text)/2])
			must(t, err)
			return syscall.ENOSPC
		})
		if err := Install(context.Background(), s.opts, s.runner); !errors.Is(err, syscall.ENOSPC) {
			t.Fatalf("Install = %v, want the write's own error", err)
		}
		if now, err := os.ReadFile(s.unit); first != errors.Is(err, fs.ErrNotExist) || string(now) != string(had) {
			t.Errorf("the service's file is %q, %v", now, err)
		}
		if all := names(t, filepath.Dir(s.unit)); strings.Contains(all, "."+filepath.Base(s.unit)) {
			t.Errorf("something was left beside it: %s", all)
		}
	})
}

// The new file is on disk before it has the service's name, and the directory after. One
// that is in place in a directory that could not be put on disk is in place.
func TestTheServicesFileIsPutOnDiskBeforeItHasItsName(t *testing.T) {
	for what, c := range map[string]struct{ file, dir error }{
		"both": {}, "not the file": {file: syscall.EIO}, "not the directory": {dir: syscall.EIO},
	} {
		t.Run(what, func(t *testing.T) {
			s := again(t, "linux", true, false)
			had := read(t, s.unit)
			was := syncUnit
			t.Cleanup(func() { syncUnit = was })
			var asked []string
			syncUnit = func(f *os.File) error {
				info, err := f.Stat()
				must(t, err)
				if info.IsDir() {
					asked = append(asked, "the directory, with the earlier file: "+strconv.FormatBool(read(t, s.unit) == had))
					return c.dir
				}
				asked = append(asked, "the file, with the earlier one: "+strconv.FormatBool(read(t, s.unit) == had && read(t, f.Name()) != ""))
				return c.file
			}
			said := &strings.Builder{}
			s.opts.Out = said
			err := Install(context.Background(), s.opts, s.runner)
			want := []string{"the file, with the earlier one: true", "the directory, with the earlier file: false"}
			if c.file != nil {
				want = want[:1]
			}
			if !errors.Is(err, c.file) || !slices.Equal(asked, want) {
				t.Errorf("Install = %v, and put on disk %q, want %q", err, asked, want)
			}
			if note := strings.Contains(said.String(), "note: "+s.unit+" is written, and its directory could not be put on disk: "+syscall.EIO.Error()); note != (c.dir != nil) {
				t.Errorf("the install said:\n%s", said)
			}
		})
	}
}

// what can be at the service's path that is not its file.
func notTheFile(t *testing.T) map[string]struct {
	put          func(t *testing.T, path string)
	says, remedy string
} {
	aside := func(t *testing.T) string { return filepath.Join(t.TempDir(), "kept") }
	type other = struct {
		put          func(t *testing.T, path string)
		says, remedy string
	}
	return map[string]other{
		"a link to the file, kept elsewhere": {func(t *testing.T, path string) {
			kept := aside(t)
			if err := os.Rename(path, kept); err != nil {
				must(t, os.WriteFile(kept, []byte("[Unit]\n"), 0o644))
			}
			must(t, os.Symlink(kept, path))
		}, "is a link to \"", "Put a copy of the file there in place of the link"},
		"a link to another service's file": {func(t *testing.T, path string) {
			must(t, os.WriteFile(filepath.Join(filepath.Dir(path), "another"), []byte("[Unit]\n"), 0o644))
			replace(t, path, "another")
		}, "is a link to \"another\"", "remove the link, and put no copy of that file there, which would start the other's program under this name"},
		"a pipe": {func(t *testing.T, path string) {
			must(t, os.RemoveAll(path))
			must(t, unix.Mkfifo(path, 0o644))
		}, "is a pipe", "Take away what is there"},
		"a link to a pipe": {func(t *testing.T, path string) {
			pipe := aside(t)
			must(t, unix.Mkfifo(pipe, 0o644))
			replace(t, path, pipe)
		}, "is a link to \"", "Remove the link"},
		"a directory": {func(t *testing.T, path string) {
			must(t, os.RemoveAll(path))
			must(t, os.Mkdir(path, 0o755))
		}, "is a directory", "Take away what is there"},
	}
}

// An install, and the plan of one, refuse anything but a regular file at the service's
// path, at once, with nothing written and nothing stopped.
func TestAnInstallRefusesWhatIsNotTheServicesFile(t *testing.T) {
	for what, other := range notTheFile(t) {
		t.Run(what, func(t *testing.T) {
			roads(t, func(t *testing.T, road func(*testing.T) *starts, first bool) {
				s := road(t)
				must(t, os.MkdirAll(filepath.Dir(s.unit), 0o755))
				other.put(t, s.unit)
				at, err := os.Lstat(s.unit)
				must(t, err)
				led, _ := os.Readlink(s.unit)
				beside, state := names(t, filepath.Dir(s.unit)), everything(t, s.opts.StateDir)

				refused := func(name string, err error) {
					t.Helper()
					if !errors.Is(err, ErrUnitNotAFile) {
						t.Fatalf("%s = %v, want ErrUnitNotAFile", name, err)
					}
					says(t, err, s.unit+" "+other.says, led, "has to be a regular file at that path itself", other.remedy,
						"Nothing was written, and nothing was stopped")
					saysNoCommandToRunAgain(t, err)
				}
				atOnce(t, func() {
					plan, err := s.opts.withDefaults().planned(context.Background(), s.runner)
					refused("the plan", err)
					if plan.Way != "" || len(plan.Reasons) > 0 {
						t.Errorf("a plan came with the refusal: %+v", plan)
					}
					refused("Install", Install(context.Background(), s.opts, s.runner))
				})
				if len(s.runner.calls) != 0 {
					t.Errorf("commands were run: %v", s.runner.argv())
				}
				if now, err := os.Lstat(s.unit); err != nil || !os.SameFile(at, now) {
					t.Errorf("what was there is there no more: %v, %v", now, err)
				}
				if names(t, filepath.Dir(s.unit)) != beside || everything(t, s.opts.StateDir) != state {
					t.Error("something was written")
				}
			})
		})
	}
	// Linux answers these with errors of their own.
	for what, to := range map[string]string{"a link to the null device": os.DevNull, "a link to nothing": "/nowhere/at/all"} {
		t.Run(what, func(t *testing.T) {
			s := again(t, "darwin", true, false)
			replace(t, s.unit, to)
			if err := Install(context.Background(), s.opts, s.runner); !errors.Is(err, ErrUnitNotAFile) {
				t.Errorf("Install = %v, want ErrUnitNotAFile", err)
			}
			if now, err := os.Readlink(s.unit); err != nil || now != to || len(s.runner.calls) != 0 {
				t.Errorf("the link leads to %q, %v, and %v were run", now, err, s.runner.argv())
			}
		})
	}
}

// The commands that only read the service's file end at once as well. They go by a link
// to a regular file where they did, and by nothing else that is not one.
func TestNoReaderWaitsForWhatIsNotTheServicesFile(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		for what, other := range notTheFile(t) {
			t.Run(goos+", "+what, func(t *testing.T) {
				s := again(t, goos, true, false)
				s.opts.Interface = true
				writeUnit(t, s.opts, unitOf(s.opts))
				other.put(t, s.unit)
				o := s.opts
				if strings.HasPrefix(what, "a link to another") {
					return // Another's file, which says nothing of this service.
				}
				led := strings.HasPrefix(what, "a link to the file")
				atOnce(t, func() {
					if got := UnitIsInterface(goos, o.Root, o.withDefaults().Label); got != led {
						t.Errorf("UnitIsInterface = %v", got)
					}
					if got := UnitRuns(goos, o.Root, o.withDefaults().Label, unitOf(o).BinaryPath); got != led {
						t.Errorf("UnitRuns = %v", got)
					}
					owns, err := OwnsState(o)
					if owns != led || led != (err == nil) || !led && !errors.Is(err, ErrUnitNotAFile) {
						t.Errorf("OwnsState = %v, %v", owns, err)
					}
					// systemd knows a unit that is a link by another name as well.
					reads := led && goos == "darwin"
					dir, err := UnitStateDir(o)
					if reads && (err != nil || dir != o.StateDir) || !reads && !errors.Is(err, ErrUnitNotAFile) {
						t.Errorf("UnitStateDir = %q, %v", dir, err)
					}
				})
			})
		}
	}
}

// What comes to be at the service's path while an install runs is not written over and
// not written through: a unit masked meanwhile stays masked.
func TestWhatComesToBeAtTheServicesPathStays(t *testing.T) {
	roads(t, func(t *testing.T, road func(*testing.T) *starts, first bool) {
		linux := strings.Contains(t.Name(), "linux")
		for what, c := range map[string]struct {
			put         func(t *testing.T, path string)
			linux, want error
		}{
			"a mask":            {func(t *testing.T, path string) { replace(t, path, os.DevNull) }, ErrUnitMasked, ErrUnitNotAFile},
			"a link to nothing": {func(t *testing.T, path string) { replace(t, path, "/nowhere/at/all") }, ErrUnitLeadsNowhere, ErrUnitNotAFile},
			"a link to a file":  {notTheFile(t)["a link to the file, kept elsewhere"].put, ErrUnitNotAFile, ErrUnitNotAFile},
			"a file": {func(t *testing.T, path string) {
				must(t, os.WriteFile(path, []byte("another's"), 0o644))
			}, fs.ErrExist, fs.ErrExist},
		} {
			if what == "a file" && !first {
				continue // The file the install was asked to replace.
			}
			t.Run(what, func(t *testing.T) {
				s := road(t)
				var at fs.FileInfo
				write := writeUnitText
				writer(t, func(f *os.File, text []byte) error {
					c.put(t, s.unit)
					var err error
					at, err = os.Lstat(s.unit)
					must(t, err)
					return write(f, text)
				})
				want := c.want
				if linux {
					want = c.linux
				}
				err := Install(context.Background(), s.opts, s.runner)
				if !errors.Is(err, want) {
					t.Fatalf("Install = %v, want %v", err, want)
				}
				says(t, err, "came to be there while this install ran, and was left as it is")
				saysNoCommandToRunAgain(t, s.opts.withDefaults().meanwhile(s.unit, fs.ErrExist))
				if strings.Contains(err.Error(), "nothing was stopped") {
					t.Errorf("the refusal says what the install does not know: %v", err)
				}
				if now, err := os.Lstat(s.unit); err != nil || !os.SameFile(at, now) {
					t.Errorf("what came to be there is there no more: %v, %v", now, err)
				}
				if what != "a link to a file" {
					return
				}
				if led, err := os.ReadFile(s.unit); err != nil || strings.Contains(string(led), "--require") {
					t.Errorf("the file the link leads to is %q, %v", led, err)
				}
			})
		}
	})
}

// A file system that links no files ends a first install with that error.
func TestAFirstServicesFileIsNeverRenamedIntoPlace(t *testing.T) {
	path := filepath.Join(t.TempDir(), "a.service")
	must(t, os.WriteFile(path, []byte("another's"), 0o644))
	if err := placeUnit(path, []byte("new"), 0o644, false); !errors.Is(err, fs.ErrExist) {
		t.Errorf("placeUnit = %v, want fs.ErrExist", err)
	}
	if got := read(t, path) + names(t, filepath.Dir(path)); got != "another'sa.service" {
		t.Errorf("left: %s", got)
	}
	must(t, os.Remove(path))
	// One that was there when the install looked, and was taken away since.
	was, linked := linkUnit, 0
	t.Cleanup(func() { linkUnit = was })
	linkUnit = func(from, to string) error { linked++; return was(from, to) }
	must(t, placeUnit(path, []byte("new"), 0o644, true))
	if linked != 1 {
		t.Error("the file was renamed to a name that nothing had")
	}
	if got := read(t, path) + names(t, filepath.Dir(path)); got != "newa.service" {
		t.Errorf("left: %s", got)
	}
}

// What an install that was killed left beside the service's file goes with the next
// install, and with the uninstall. What another is writing stays, and so does everything
// that is not by such a name.
func TestWhatAKilledInstallLeftIsCleared(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		for name, run := range map[string]func(t *testing.T, s *starts){
			"install":   func(t *testing.T, s *starts) { must(t, Install(context.Background(), s.opts, s.runner)) },
			"uninstall": func(t *testing.T, s *starts) { must(t, Uninstall(context.Background(), s.opts, s.runner)) },
			"uninstall with no file": func(t *testing.T, s *starts) {
				must(t, os.Remove(s.unit))
				s.runner.loaded = false
				must(t, Uninstall(context.Background(), s.opts, s.runner))
			},
		} {
			t.Run(goos+", "+name, func(t *testing.T) {
				s := again(t, goos, true, false)
				s.opts.BeforeStart = nil
				base := "." + filepath.Base(s.unit)
				at := func(name string) string { return filepath.Join(filepath.Dir(s.unit), name) }
				left, busy := at(base+".1234567"), at(base+".7654321")
				stays := []string{busy, at(base + ".12d"), at(base + ".bak"), at(base), at(base[1:] + ".123"), at("." + "x" + base[1:] + ".12"), at("x" + base + ".12")}
				for _, path := range append(stays, left) {
					must(t, os.WriteFile(path, []byte("half"), 0o644))
				}
				must(t, os.Mkdir(at(base+".44"), 0o755))
				must(t, os.Symlink(s.unit, at(base+".55")))
				stays = append(stays, at(base+".44"), at(base+".55"))
				f, err := os.Open(busy)
				must(t, err)
				defer f.Close()
				must(t, flockUnit(f))

				run(t, s)
				if _, err := os.Lstat(left); !errors.Is(err, fs.ErrNotExist) {
					t.Errorf("%s was left: %v", left, err)
				}
				for _, path := range stays {
					if _, err := os.Lstat(path); err != nil {
						t.Errorf("%s was taken away: %v", path, err)
					}
				}
			})
		}
	}
}

// The file an install is writing is one that another install leaves alone.
func TestTheServicesFileIsHeldWhileItIsWritten(t *testing.T) {
	path := filepath.Join(t.TempDir(), "a.service")
	write := writeUnitText
	writer(t, func(f *os.File, text []byte) error {
		clearUnits(path)
		if _, err := os.Lstat(f.Name()); err != nil {
			t.Errorf("another install took it away: %v", err)
		}
		return write(f, text)
	})
	must(t, placeUnit(path, []byte("new"), 0o644, false))
}

// Nor does another install take it away between its making and its lock.
func TestTheServicesFileIsNotClearedAsItIsMade(t *testing.T) {
	path := filepath.Join(t.TempDir(), "a.service")
	was := syncUnit
	t.Cleanup(func() { syncUnit = was })
	syncUnit = func(*os.File) error { return nil }
	over, done := make(chan struct{}), make(chan struct{})
	for range 2 {
		go func() {
			defer func() { done <- struct{}{} }()
			for {
				select {
				case <-over:
					return
				default:
					clearUnits(path)
				}
			}
		}()
	}
	for end := time.Now().Add(3 * time.Second); time.Now().Before(end); {
		if err := placeUnit(path, []byte("new"), 0o644, true); err != nil {
			t.Errorf("placeUnit = %v", err)
			break
		}
	}
	close(over)
	<-done
	<-done
}

// What takes the file's place between the look and the open is not waited for, not
// followed, and not read as an empty file.
func TestWhatTakesTheServicesFilesPlaceIsNotRead(t *testing.T) {
	for what, put := range map[string]func(path string) error{
		"a pipe": func(path string) error { return unix.Mkfifo(path, 0o644) },
		"a link": func(path string) error { return os.Symlink(filepath.Base(path)+".kept", path) },
	} {
		t.Run(what, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "a.service")
			must(t, os.WriteFile(path, []byte("text"), 0o644))
			look := func(string) (fs.FileInfo, error) {
				info, err := os.Lstat(path)
				must(t, err)
				must(t, os.Rename(path, path+".kept"))
				must(t, put(path))
				return info, nil
			}
			atOnce(t, func() {
				text, err := readUnitBy(path, look, unix.O_NOFOLLOW)
				if !errors.Is(err, ErrUnitNotAFile) {
					t.Errorf("read as %q, %v, want ErrUnitNotAFile", text, err)
					return
				}
				saysNoCommandToRunAgain(t, err)
			})
		})
	}
}

// What is no file is not opened to find that out: a program that waits to write into a
// pipe there is not let go on.
func TestWhatIsNoFileIsNotOpened(t *testing.T) {
	path := filepath.Join(t.TempDir(), "a.service")
	must(t, unix.Mkfifo(path, 0o644))
	opened := make(chan error, 1)
	go func() {
		f, err := os.OpenFile(path, os.O_WRONLY, 0)
		if err == nil {
			f.Close()
		}
		opened <- err
	}()
	for end := time.Now().Add(300 * time.Millisecond); time.Now().Before(end); time.Sleep(time.Millisecond) {
		for _, read := range []func(string) ([]byte, error){readUnit, readUnitLed} {
			if _, err := read(path); !errors.Is(err, ErrUnitNotAFile) {
				t.Fatalf("read: %v", err)
			}
		}
	}
	select {
	case err := <-opened:
		t.Errorf("the writer was let go on: %v", err)
	default:
		f, err := os.OpenFile(path, os.O_RDONLY|unix.O_NONBLOCK, 0)
		must(t, err)
		defer f.Close()
		must(t, <-opened)
	}
}

// saysNoCommandToRunAgain holds an error to what has to be put right. The program that
// asked has its own next step, which may not be the one it asked for.
func saysNoCommandToRunAgain(t *testing.T, err error) {
	t.Helper()
	for _, phrase := range []string{" again", "run install", "run the install"} {
		if strings.Contains(err.Error(), phrase) {
			t.Errorf("it says %q: %v", phrase, err)
		}
	}
}

// refusedAtOnce runs an install that is refused before anything is written or stopped,
// and holds it to that.
func refusedAtOnce(t *testing.T, s *starts) error {
	t.Helper()
	dir := filepath.Dir(s.unit)
	beside, state := names(t, dir), everythingOrNone(t, s.opts.StateDir)
	err := Install(context.Background(), s.opts, s.runner)
	if err == nil {
		t.Fatal("the install went on")
	}
	says(t, err, "Nothing was written, and nothing was stopped")
	if len(s.runner.calls) != 0 {
		t.Errorf("commands were run: %v", s.runner.argv())
	}
	if now := names(t, dir); now != beside || everythingOrNone(t, s.opts.StateDir) != state {
		t.Errorf("something was written: %s", now)
	}
	return err
}

// A service's file that something is mounted on cannot be replaced whole, and is refused
// by the install and by its plan.
func TestAnInstallOverAFileThatIsAMountPointIsRefused(t *testing.T) {
	roads(t, func(t *testing.T, road func(*testing.T) *starts, first bool) {
		if first {
			return
		}
		s, was := road(t), unitMountedOn
		t.Cleanup(func() { unitMountedOn = was })
		unitMountedOn = func(path string) bool { return path == s.unit }
		for name, err := range map[string]error{
			"the install": refusedAtOnce(t, s),
			"the plan":    func() error { _, err := s.opts.withDefaults().planned(context.Background(), s.runner); return err }(),
		} {
			if !errors.Is(err, unix.EBUSY) || errors.Is(err, ErrUnitNotAFile) {
				t.Errorf("%s = %v, want EBUSY", name, err)
			}
			says(t, err, s.unit, "is itself a mount point", "cannot be replaced whole", "Take the mount away", "Nothing was written, and nothing was stopped")
			saysNoCommandToRunAgain(t, err)
		}
	})
}

// Where a file cannot be linked there is no first install, which is said before the
// enrollment is staged. An install over a file links none.
func TestAFirstInstallWhereNoFileCanBeLinkedIsRefused(t *testing.T) {
	roads(t, func(t *testing.T, road func(*testing.T) *starts, first bool) {
		was, tried := linkUnit, 0
		t.Cleanup(func() { linkUnit = was })
		linkUnit = func(from, to string) error {
			tried++
			return &os.LinkError{Op: "link", Old: from, New: to, Err: unix.EPERM}
		}
		s := road(t)
		if !first {
			must(t, Install(context.Background(), s.opts, s.runner))
			if tried != 0 {
				t.Error("a file was linked")
			}
			return
		}
		must(t, os.MkdirAll(filepath.Dir(s.unit), 0o755))
		err := refusedAtOnce(t, s)
		if !errors.Is(err, fs.ErrPermission) {
			t.Errorf("Install = %v, want what the link was refused with", err)
		}
		says(t, err, filepath.Dir(s.unit), "cannot be given a second name (a hard link)", "has to support hard links")
		saysNoCommandToRunAgain(t, err)
	})
}

// The file system is named as the cause where it can be one, and nowhere else.
func TestALinkThatFailsSaysOfTheFileSystemOnlyWhatCanBeSo(t *testing.T) {
	was := linkUnit
	t.Cleanup(func() { linkUnit = was })
	for refusal, lacks := range map[error]bool{
		unix.EPERM: true, unix.EOPNOTSUPP: true, unix.ENOSYS: true, unix.EMLINK: true,
		unix.ENOSPC: false, unix.EDQUOT: false, unix.EIO: false, unix.EACCES: false,
	} {
		linkUnit = func(from, to string) error { return &os.LinkError{Op: "link", Old: from, New: to, Err: refusal} }
		err := unitDirLinksAFile(filepath.Join(t.TempDir(), "a.service"))
		if !errors.Is(err, refusal) {
			t.Fatalf("%v: %v", refusal, err)
		}
		says(t, err, "cannot be given a second name (a hard link)", refusal.Error())
		if strings.Contains(err.Error(), "has to support hard links") != lacks {
			t.Errorf("says of the file system that it has to support links, or does not where it has to: %v", err)
		}
	}
}

// A directory that links files is left as it was.
func TestADirectoryThatLinksAFileIsLeftAsItWas(t *testing.T) {
	dir := t.TempDir()
	was, linked := linkUnit, 0
	t.Cleanup(func() { linkUnit = was })
	linkUnit = func(from, to string) error {
		linked++
		for _, name := range []string{from, to} {
			if !ours("a.service").MatchString(filepath.Base(name)) {
				t.Errorf("killed here, it leaves %s, which no later install clears", name)
			}
		}
		return was(from, to)
	}
	must(t, unitDirLinksAFile(filepath.Join(dir, "a.service")))
	if all := names(t, dir); all != "" || linked != 1 {
		t.Errorf("%d files were linked, and there is %s", linked, all)
	}
}

// A directory that is not there is not asked about, and nothing is made above it.
func TestADirectoryThatIsNotThereIsNotAskedForALink(t *testing.T) {
	top := t.TempDir()
	was := linkUnit
	t.Cleanup(func() { linkUnit = was })
	linkUnit = func(from, to string) error { t.Errorf("%s was linked", from); return nil }
	must(t, os.Chmod(top, 0o555)) // Nothing can be made here, were it tried.
	t.Cleanup(func() { os.Chmod(top, 0o755) })
	must(t, unitDirLinksAFile(filepath.Join(top, "system", "a.service")))
	if all := names(t, top); all != "" {
		t.Errorf("there is %s", all)
	}
}

// A link into any directory the supervisor reads services from leads to another's file.
func TestALinkToAnotherServiceIsOnlyToBeRemoved(t *testing.T) {
	for goos, dirs := range map[string][]string{
		"linux":  {"/etc/systemd/system", "/run/systemd/system", "/usr/lib/systemd/system"},
		"darwin": {"/Library/LaunchDaemons", "/System/Library/LaunchDaemons", "/Library/LaunchAgents", "/System/Library/LaunchAgents"},
	} {
		for _, dir := range append(dirs, "/srv/kept") {
			t.Run(goos+", "+dir, func(t *testing.T) {
				s := again(t, goos, true, false)
				other := filepath.Join(s.opts.Root, dir, "another")
				must(t, os.MkdirAll(filepath.Dir(other), 0o755))
				must(t, os.WriteFile(other, []byte("[Unit]\n"), 0o644))
				replace(t, s.unit, other)
				err := refusedAtOnce(t, s)
				if theirs := strings.Contains(err.Error(), "put no copy of that file there"); theirs != (dir != "/srv/kept") {
					t.Errorf("Install = %v", err)
				}
			})
		}
	}
}

// A directory no file can be put in is found before anything is stopped. So is a link in
// it, whose refusal says more.
func TestAnInstallIntoADirectoryThatTakesNoFile(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root writes in a directory of any mode")
	}
	roads(t, func(t *testing.T, road func(*testing.T) *starts, first bool) {
		for _, linked := range []bool{false, true} {
			s := road(t)
			dir := filepath.Dir(s.unit)
			must(t, os.MkdirAll(dir, 0o755))
			if linked {
				notTheFile(t)["a link to the file, kept elsewhere"].put(t, s.unit)
			}
			// The directory is itself a link to one that is read-only.
			store := filepath.Join(t.TempDir(), "store")
			must(t, os.Rename(dir, store))
			must(t, os.Symlink(store, dir))
			must(t, os.Chmod(store, 0o555))
			t.Cleanup(func() { os.Chmod(store, 0o755) })
			err := Install(context.Background(), s.opts, s.runner)
			if linked != errors.Is(err, ErrUnitNotAFile) || !linked && !errors.Is(err, fs.ErrPermission) {
				t.Fatalf("Install = %v", err)
			}
			says(t, err, dir, "Nothing was written, and nothing was stopped")
			if len(s.runner.calls) != 0 {
				t.Errorf("commands were run: %v", s.runner.argv())
			}
		}
	})
}

// Uninstall, as a program calls it, takes a link at the service's path away with the
// service, and never what it leads to. UnitInstalled answers for what it leads to.
func TestUninstallRemovesALinkAndNotWhatItLeadsTo(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			s := again(t, goos, true, false)
			text := read(t, s.unit)
			notTheFile(t)["a link to the file, kept elsewhere"].put(t, s.unit)
			kept, err := os.Readlink(s.unit)
			must(t, err)
			installed := func() bool { return UnitInstalled(goos, s.opts.Root, s.opts.withDefaults().Label) }
			if !installed() {
				t.Error("UnitInstalled is false for a link to the file")
			}
			must(t, Uninstall(context.Background(), s.opts, s.runner))
			if _, err := os.Lstat(s.unit); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("the link is still there: %v", err)
			}
			if read(t, kept) != text {
				t.Error("the file the link led to was changed")
			}
			if installed() {
				t.Error("UnitInstalled is true after the uninstall")
			}
			must(t, os.Symlink(filepath.Join(t.TempDir(), "gone"), s.unit))
			if installed() {
				t.Error("UnitInstalled is true for a link to nothing")
			}
		})
	}
}
