package state

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

// The identity an install reads is a regular file in the directory itself,
// with the one name, and anything else by the name is refused.
func TestTheIdentityAnInstallReadsIsAFileInTheDirectoryItself(t *testing.T) {
	identity := Node{NodeID: "node_01", NodeCredential: "cred-secret", LastRevision: 7, HeadURL: "https://head.example", Hostname: "shipyard"}
	another := Node{NodeID: "node_another_device", NodeCredential: "cred-of-another", LastRevision: 3, HeadURL: "https://head.example", Hostname: "another"}
	elsewhere := func(t *testing.T) string {
		t.Helper()
		other := &Store{Dir: filepath.Join(t.TempDir(), "another-device")}
		if err := other.SaveNode(another); err != nil {
			t.Fatal(err)
		}
		return filepath.Join(other.Dir, nodeFile)
	}

	for name, row := range map[string]struct {
		put func(t *testing.T, path string)
		// want is the identity, notAFile the refusal, none ErrNotEnrolled.
		want, notAFile, none bool
		says                 string
	}{
		"a file": {
			put: func(t *testing.T, path string) {
				if err := (&Store{Dir: filepath.Dir(path)}).SaveNode(identity); err != nil {
					t.Fatal(err)
				}
			},
			want: true,
		},
		"nothing": {put: func(*testing.T, string) {}, none: true},
		"a file that names no credential": {
			put:  func(t *testing.T, path string) { putText(t, path, `{"node_id":"node_01"}`) },
			none: true,
		},
		"a link to another device's identity": {
			put: func(t *testing.T, path string) {
				if err := os.Symlink(elsewhere(t), path); err != nil {
					t.Fatal(err)
				}
			},
			notAFile: true, says: "is a symbolic link",
		},
		"a link to a name that is not there": {
			put: func(t *testing.T, path string) {
				if err := os.Symlink(filepath.Join(t.TempDir(), "nothing"), path); err != nil {
					t.Fatal(err)
				}
			},
			notAFile: true, says: "is a symbolic link",
		},
		"a second name of another device's identity": {
			put: func(t *testing.T, path string) {
				if err := os.Link(elsewhere(t), path); err != nil {
					t.Skipf("no second name can be made for a file here: %v", err)
				}
			},
			notAFile: true, says: "is a file with 2 names",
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
				if err := syscall.Mkfifo(path, 0o600); err != nil {
					t.Fatal(err)
				}
			},
			notAFile: true, says: "is a pipe",
		},
	} {
		for _, how := range []string{"by its path", "through the directory it holds"} {
			t.Run(name+", "+how, func(t *testing.T) {
				dir := filepath.Join(t.TempDir(), "state")
				if err := os.Mkdir(dir, 0o711); err != nil {
					t.Fatal(err)
				}
				row.put(t, filepath.Join(dir, nodeFile))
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
					node Node
					err  error
				}
				answered := make(chan answer, 1)
				go func() {
					node, err := store.LoadNodeInPlace()
					answered <- answer{node, err}
				}()
				var got answer
				select {
				case got = <-answered:
				case <-time.After(5 * time.Second):
					t.Fatal("LoadNodeInPlace did not answer: it waits on what is there")
				}

				switch {
				case row.want:
					if got.err != nil || got.node != identity {
						t.Fatalf("LoadNodeInPlace = %+v, %v, want the identity", got.node, got.err)
					}
				case row.none:
					if !errors.Is(got.err, ErrNotEnrolled) {
						t.Fatalf("LoadNodeInPlace = %v, want ErrNotEnrolled", got.err)
					}
				case row.notAFile:
					// Never "not enrolled": an install that heard that would
					// stage an enrollment over what is there.
					if !errors.Is(got.err, ErrNodeNotAFile) || IsNotEnrolled(got.err) {
						t.Fatalf("LoadNodeInPlace = %v, want ErrNodeNotAFile", got.err)
					}
					if !strings.Contains(got.err.Error(), filepath.Join(dir, nodeFile)+" "+row.says) {
						t.Errorf("LoadNodeInPlace = %v, want it to name the file and say it %s", got.err, row.says)
					}
					if got.node != (Node{}) {
						t.Errorf("LoadNodeInPlace answered an identity with its refusal: %+v", got.node)
					}
					for _, of := range []string{another.NodeID, another.NodeCredential, another.Hostname} {
						if strings.Contains(got.err.Error(), of) {
							t.Errorf("the refusal says %q, which is in the file the name led to: %v", of, got.err)
						}
					}
				}
			})
		}
	}
}

// LoadNode, which the daemon reads its own directory with, follows a link.
func TestTheDaemonsOwnReadOfItsIdentityFollowsALink(t *testing.T) {
	identity := Node{NodeID: "node_01", NodeCredential: "cred-secret", LastRevision: 7, HeadURL: "https://head.example", Hostname: "shipyard"}
	other := &Store{Dir: filepath.Join(t.TempDir(), "kept-elsewhere")}
	if err := other.SaveNode(identity); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(t.TempDir(), "state")
	if err := os.Mkdir(dir, 0o711); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(other.Dir, nodeFile), filepath.Join(dir, nodeFile)); err != nil {
		t.Fatal(err)
	}
	if got, err := (&Store{Dir: dir}).LoadNode(); err != nil || got != identity {
		t.Fatalf("LoadNode = %+v, %v, want the identity the link leads to", got, err)
	}
}

// A file that is no identity is said to be none by where it stops being one,
// and with no byte of what is in it: the file is another account's, and the
// sentence is printed for root.
func TestAnIdentityThatDoesNotParseIsSaidWithNothingOfWhatIsInIt(t *testing.T) {
	for name, text := range map[string]string{
		"not JSON":                 "root:$6$hunter2secret:19000:0:99999:7:::\n",
		"JSON that stops":          `{"node_id":"node_hunter2secret","node_credential":"cred-hunter2secret`,
		"a value of another kind":  `{"node_id":"node_hunter2secret","node_credential":"cred-hunter2secret","last_revision":"hunter2secret"}`,
		"a field of another shape": `{"node_id":{"hunter2secret":1},"node_credential":"cred-hunter2secret"}`,
	} {
		t.Run(name, func(t *testing.T) {
			dir := filepath.Join(t.TempDir(), "state")
			if err := os.Mkdir(dir, 0o711); err != nil {
				t.Fatal(err)
			}
			putText(t, filepath.Join(dir, nodeFile), text)
			node, err := (&Store{Dir: dir}).LoadNodeInPlace()
			if err == nil || IsNotEnrolled(err) || errors.Is(err, ErrNodeNotAFile) {
				t.Fatalf("LoadNodeInPlace = %+v, %v, want a refusal of its own", node, err)
			}
			if !strings.Contains(err.Error(), "parsing "+filepath.Join(dir, nodeFile)+": it is not an identity as this program writes one") {
				t.Errorf("LoadNodeInPlace = %v, want it to name the file and say it is no identity", err)
			}
			// Nothing of the file: not a word of it, and not the one
			// character a decoder quotes where it stopped.
			said := strings.TrimPrefix(err.Error(), "parsing "+filepath.Join(dir, nodeFile))
			for _, of := range []string{"hunter2", "secret", "root", "$6$", "cred", "node_h", "'"} {
				if strings.Contains(said, of) {
					t.Errorf("the refusal says %q, which is in the file: %v", of, err)
				}
			}
			if node != (Node{}) {
				t.Errorf("LoadNodeInPlace answered an identity with its refusal: %+v", node)
			}
		})
	}
}

// An identity carries the gateway's CA, which is most of it: a chain of
// certificates is read whole, and is not taken for too large.
func TestAnIdentityWithTheGatewaysCAIsReadInPlace(t *testing.T) {
	pem := "-----BEGIN CERTIFICATE-----\n" + strings.Repeat(strings.Repeat("A", 64)+"\n", 30) + "-----END CERTIFICATE-----\n"
	identity := Node{NodeID: "node_01", NodeCredential: "cred-secret", LastRevision: 7, GatewayAddr: "fd06:6e7:0:1::9", GatewayPort: 443,
		CAPEM: strings.Repeat(pem, 4), HeadURL: "https://head.example", Hostname: "shipyard"}
	store := &Store{Dir: t.TempDir()}
	if err := store.SaveNode(identity); err != nil {
		t.Fatal(err)
	}
	if got, err := store.LoadNodeInPlace(); err != nil || got != identity {
		t.Fatalf("LoadNodeInPlace = %+v, %v, want the identity that was written", got, err)
	}
}

// A state directory whose own path is a loop of links is said to be that, and
// what is by a name in it is not: nothing there was seen.
func TestAStateDirectoryThatIsALoopOfLinksIsSaidToBeThat(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	if err := os.Symlink(dir, dir); err != nil {
		t.Fatal(err)
	}
	store := &Store{Dir: dir}
	_, node := store.LoadNodeInPlace()
	_, staged := store.LoadStagedEnrollment()
	for of, err := range map[string]error{"the identity": node, "the staged enrollment": staged} {
		if !errors.Is(err, syscall.ELOOP) || !strings.Contains(err.Error(), dir+" cannot be opened: its own path is a loop of symbolic links") {
			t.Errorf("%s: %v, want the directory's path said to be a loop", of, err)
		}
		if errors.Is(err, ErrNodeNotAFile) || errors.Is(err, ErrEnrollmentNotAFile) || IsNotEnrolled(err) || IsNoEnrollment(err) {
			t.Errorf("%s is said to be something, or to be absent, and was not seen: %v", of, err)
		}
	}
	if _, used := store.ClaimedWith("node_01", "enr_01"); used {
		t.Error("ClaimedWith answered yes in a directory that cannot be opened")
	}
}

// A file larger than any identity is not read to its end.
func TestAnIdentityLargerThanAnyIsRefused(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	if err := os.Mkdir(dir, 0o711); err != nil {
		t.Fatal(err)
	}
	putText(t, filepath.Join(dir, nodeFile), `{"node_credential":"`+strings.Repeat("k", maxNode)+`"}`)
	_, err := (&Store{Dir: dir}).LoadNodeInPlace()
	if err == nil || !strings.Contains(err.Error(), "larger than any identity") || IsNotEnrolled(err) {
		t.Fatalf("LoadNodeInPlace = %v, want a refusal for its size", err)
	}
}
