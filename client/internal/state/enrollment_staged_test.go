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
		"a second name of another device's enrollment": {
			put: func(t *testing.T, path string) {
				if err := os.Link(elsewhere(t), path); err != nil {
					t.Skipf("no second name can be made for a file here: %v", err)
				}
			},
			notAFile: true, says: "is a file with 2 names",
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

// A held store reads the directory it holds, whatever its name leads to by
// then: an install reads what is staged a good while before it clears it,
// with a daemon stopped in between, and the directory's name is the
// account's to change.
func TestTheStagedEnrollmentIsReadThroughTheDirectoryThatIsHeld(t *testing.T) {
	first := Enrollment{EnrollmentID: "enr_01", PreauthKey: "tskey-auth-first", Nonce: "nonce-01", HeadURL: "https://head.example", ExpiresAt: "2026-09-06T12:00:00Z"}
	second := first
	second.EnrollmentID, second.PreauthKey = "enr_02", "tskey-auth-second"
	for name, make := range map[string]func(d *os.File, dir string) *Store{
		"a store that Hold made":   nil,
		"a store on an opened one": Opened,
	} {
		t.Run(name, func(t *testing.T) {
			top := t.TempDir()
			dir, moved := filepath.Join(top, "state"), filepath.Join(top, "moved")
			if err := os.Mkdir(dir, 0o700); err != nil {
				t.Fatal(err)
			}
			if err := (&Store{Dir: dir}).SaveEnrollment(first); err != nil {
				t.Fatal(err)
			}
			var held *Store
			if make == nil {
				var err error
				if held, err = Hold(dir); err != nil {
					t.Fatal(err)
				}
			} else {
				d, err := os.Open(dir)
				if err != nil {
					t.Fatal(err)
				}
				held = make(d, dir)
			}
			defer held.Close()

			// Another directory, with another enrollment, under the name.
			if err := os.Rename(dir, moved); err != nil {
				t.Fatal(err)
			}
			if err := os.Mkdir(dir, 0o700); err != nil {
				t.Fatal(err)
			}
			if err := (&Store{Dir: dir}).SaveEnrollment(second); err != nil {
				t.Fatal(err)
			}
			if got, err := held.LoadStagedEnrollment(); err != nil || got != first {
				t.Errorf("LoadStagedEnrollment = %+v, %v, want the enrollment in the directory that is held, %s", got, err, first.EnrollmentID)
			}
			if got, err := (&Store{Dir: dir}).LoadStagedEnrollment(); err != nil || got != second {
				t.Errorf("by the name: %+v, %v, want %s", got, err, second.EnrollmentID)
			}
			// And with nothing under the name at all.
			if err := os.RemoveAll(dir); err != nil {
				t.Fatal(err)
			}
			if got, err := held.LoadStagedEnrollment(); err != nil || got != first {
				t.Errorf("with nothing under the name: %+v, %v, want %s", got, err, first.EnrollmentID)
			}
		})
	}
}

// The file is another account's, and what is said of it is printed for
// root: a file that is no enrollment is said to be none, by where it stops
// being one, and with no byte of what is in it. The decoder's own words
// quote what it read.
func TestAStagedEnrollmentThatDoesNotParseIsSaidWithNothingOfTheFileInIt(t *testing.T) {
	for name, text := range map[string]string{
		"not JSON":                           "root:$6$sekrit-hash:19000:0:99999:7:::\n",
		"JSON that stops":                    `{"preauth_key":"tskey-auth-sekrit","nonce":"sekrit-nonce"`,
		"a letter where a value starts":      `{"preauth_key":sekrit}`,
		"a string where the object is":       `"tskey-auth-sekrit"`,
		"a number for a field that is text":  `{"enrollment_id":"enr_sekrit","preauth_key":12345678901}`,
		"an object for a field that is text": `{"preauth_key":{"sekrit":"sekrit-value"}}`,
		"an escape that is none":             `{"preauth_key":"tskey-\qsekrit"}`,
		"bytes that are no text":             "{\"preauth_key\":\"\xff\xfesekrit\x00\"",
		"a list":                             `["sekrit-one","sekrit-two"]`,
	} {
		for _, how := range []string{"by its path", "through the directory it holds"} {
			t.Run(name+", "+how, func(t *testing.T) {
				dir := filepath.Join(t.TempDir(), "state")
				if err := os.Mkdir(dir, 0o711); err != nil {
					t.Fatal(err)
				}
				path := filepath.Join(dir, enrollmentFile)
				putText(t, path, text)
				store := &Store{Dir: dir}
				if how != "by its path" {
					held, err := Hold(dir)
					if err != nil {
						t.Fatal(err)
					}
					defer held.Close()
					store = held
				}
				got, err := store.LoadStagedEnrollment()
				if err == nil || errors.Is(err, ErrNoEnrollment) || got != (Enrollment{}) {
					t.Fatalf("LoadStagedEnrollment = %+v, %v, want a refusal that says the file does not parse", got, err)
				}
				said := err.Error()
				if !strings.Contains(said, "parsing "+path+": it is not an enrollment as this program writes one") {
					t.Errorf("the refusal does not say what it could not read:\n%s", said)
				}
				// Nothing of the file: no run of four of its bytes, apart
				// from what the path and the sentence themselves say.
				plain := strings.ReplaceAll(said, path, "")
				for i := 0; i+4 <= len(text); i++ {
					if piece := text[i : i+4]; strings.Contains(plain, piece) && !strings.Contains("parsing : it is not an enrollment as this program writes one (it stops being JSON at byte ) (a value of another kind than the field it is for, at byte )", piece) {
						t.Errorf("the refusal carries %q, which is in the file:\n%s", piece, said)
					}
				}
				for _, r := range said {
					if r < 32 || r == 0xfffd || r >= 127 && r <= 159 {
						t.Errorf("the refusal carries the byte %#x:\n%q", r, said)
					}
				}
			})
		}
	}
}
