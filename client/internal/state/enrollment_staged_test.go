package state

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// What an install reads as staged for the daemon is a regular file in the
// directory itself. The directory is the account's the daemon runs as, and a
// link there leads wherever that account likes.
func TestTheStagedEnrollmentIsReadFromAFileInTheDirectoryItself(t *testing.T) {
	material := Enrollment{EnrollmentID: "enr_01", PreauthKey: "tskey-auth-secret", Nonce: "nonce-01", HeadURL: "https://head.example", ExpiresAt: "2026-09-06T12:00:00Z"}
	elsewhere := func(t *testing.T) string {
		t.Helper()
		other := &Store{Dir: filepath.Join(t.TempDir(), "another-device")}
		if err := other.SaveEnrollment(material); err != nil {
			t.Fatal(err)
		}
		return filepath.Join(other.Dir, enrollmentFile)
	}

	for name, row := range map[string]struct {
		put func(t *testing.T, path string)
		// want is the material, notAFile the refusal, none ErrNoEnrollment.
		want, notAFile, none bool
		says                 string
	}{
		"a file": {
			put: func(t *testing.T, path string) {
				if err := (&Store{Dir: filepath.Dir(path)}).SaveEnrollment(material); err != nil {
					t.Fatal(err)
				}
			},
			want: true,
		},
		"nothing": {put: func(*testing.T, string) {}, none: true},
		"a file that names no key": {
			put:  func(t *testing.T, path string) { putText(t, path, `{"enrollment_id":"enr_01"}`) },
			none: true,
		},
		"a link to another device's enrollment": {
			put: func(t *testing.T, path string) {
				if err := os.Symlink(elsewhere(t), path); err != nil {
					t.Fatal(err)
				}
			},
			notAFile: true, says: "is a symbolic link",
		},
		"a link that leads nowhere": {
			put: func(t *testing.T, path string) {
				if err := os.Symlink(filepath.Join(t.TempDir(), "not-there"), path); err != nil {
					t.Fatal(err)
				}
			},
			notAFile: true, says: "is a symbolic link",
		},
		"a directory": {
			put: func(t *testing.T, path string) {
				if err := os.Mkdir(path, 0o700); err != nil {
					t.Fatal(err)
				}
			},
			notAFile: true, says: "is a directory",
		},
		"a pipe nobody writes to": {
			put: func(t *testing.T, path string) {
				if err := unix.Mkfifo(path, 0o600); err != nil {
					t.Fatal(err)
				}
			},
			notAFile: true, says: "is a pipe",
		},
		"a socket": {
			put: func(t *testing.T, path string) {
				// A socket's name is bound through a short link to the
				// directory: the whole path is longer than a socket's name
				// may be.
				short, err := os.MkdirTemp("", "s")
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { os.RemoveAll(short) })
				if err := os.Symlink(filepath.Dir(path), filepath.Join(short, "l")); err != nil {
					t.Fatal(err)
				}
				fd, err := unix.Socket(unix.AF_UNIX, unix.SOCK_STREAM, 0)
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { unix.Close(fd) })
				if err := unix.Bind(fd, &unix.SockaddrUnix{Name: filepath.Join(short, "l", filepath.Base(path))}); err != nil {
					t.Fatal(err)
				}
			},
			notAFile: true, says: "is a socket",
		},
	} {
		for _, how := range []string{"by its path", "through the directory it holds"} {
			t.Run(name+", "+how, func(t *testing.T) {
				dir := filepath.Join(t.TempDir(), "state")
				if err := os.Mkdir(dir, 0o711); err != nil {
					t.Fatal(err)
				}
				row.put(t, filepath.Join(dir, enrollmentFile))
				store := &Store{Dir: dir}
				if how != "by its path" {
					held, err := Hold(dir)
					if err != nil {
						t.Fatal(err)
					}
					defer held.Close()
					store = held
				}

				type answer struct {
					e   Enrollment
					err error
				}
				answered := make(chan answer, 1)
				go func() {
					e, err := store.LoadStagedEnrollment()
					answered <- answer{e, err}
				}()
				var got answer
				select {
				case got = <-answered:
				case <-time.After(5 * time.Second):
					t.Fatal("LoadStagedEnrollment did not answer: it waits on what is there")
				}

				switch {
				case row.want:
					if got.err != nil || got.e != material {
						t.Fatalf("LoadStagedEnrollment = %+v, %v, want the material", got.e, got.err)
					}
				case row.none:
					if !errors.Is(got.err, ErrNoEnrollment) {
						t.Fatalf("LoadStagedEnrollment = %v, want ErrNoEnrollment", got.err)
					}
				case row.notAFile:
					if !errors.Is(got.err, ErrEnrollmentNotAFile) || IsNoEnrollment(got.err) {
						t.Fatalf("LoadStagedEnrollment = %v, want ErrEnrollmentNotAFile", got.err)
					}
					if !strings.Contains(got.err.Error(), filepath.Join(dir, enrollmentFile)+" "+row.says) {
						t.Errorf("LoadStagedEnrollment = %v, want it to name the file and say it %s", got.err, row.says)
					}
					if got.e != (Enrollment{}) {
						t.Errorf("LoadStagedEnrollment answered material with its refusal: %+v", got.e)
					}
				}
			})
		}
	}
}

// LoadEnrollment, which the daemon reads its own directory with, is as it
// was: it follows a link.
func TestTheDaemonsOwnReadOfItsEnrollmentFollowsALink(t *testing.T) {
	material := Enrollment{EnrollmentID: "enr_01", PreauthKey: "tskey-auth-secret", Nonce: "nonce-01", HeadURL: "https://head.example", ExpiresAt: "2026-09-06T12:00:00Z"}
	other := &Store{Dir: filepath.Join(t.TempDir(), "kept-elsewhere")}
	if err := other.SaveEnrollment(material); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(t.TempDir(), "state")
	if err := os.Mkdir(dir, 0o711); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(other.Dir, enrollmentFile), filepath.Join(dir, enrollmentFile)); err != nil {
		t.Fatal(err)
	}
	if got, err := (&Store{Dir: dir}).LoadEnrollment(); err != nil || got != material {
		t.Fatalf("LoadEnrollment = %+v, %v, want the material the link leads to", got, err)
	}
}

// A file larger than any enrollment is not read to its end.
func TestAStagedEnrollmentLargerThanAnyIsRefused(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	if err := os.Mkdir(dir, 0o711); err != nil {
		t.Fatal(err)
	}
	putText(t, filepath.Join(dir, enrollmentFile), `{"preauth_key":"`+strings.Repeat("k", maxEnrollment)+`"}`)
	_, err := (&Store{Dir: dir}).LoadStagedEnrollment()
	if err == nil || !strings.Contains(err.Error(), "larger than any enrollment") {
		t.Fatalf("LoadStagedEnrollment = %v, want a refusal for its size", err)
	}
}

func putText(t *testing.T, path, text string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
}
