package supervise

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
	"unicode"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// engineState is the engine's state file for a node that has joined in userspace
// mode.
func engineState(t *testing.T) []byte {
	t.Helper()
	return tsnodetest.EngineState(t)
}

// Every name the client has in the state directory has one treatment, and nothing
// else has: whoever adds a name says here what an install to root does with it.
func TestEveryNameHasATreatment(t *testing.T) {
	names := append(state.Names(), state.TSNetDir, state.LoginDir)
	for _, name := range names {
		if does := treatments[name]; does < writtenAnew || does > handed {
			t.Errorf("%s has no treatment", name)
		}
	}
	if len(treatments) != len(names) {
		t.Errorf("there are %d treatments for %d names", len(treatments), len(names))
	}
}

const manifest = "https://releases.example/manifest.json"

// lived has the service user's directory hold everything the client ever leaves
// in one, and answers its paths.
func (m *changing) lived(t *testing.T) []string {
	t.Helper()
	in := func(name string) string { return filepath.Join(m.opts.StateDir, name) }
	s := &state.Store{Dir: m.opts.StateDir}
	node := m.node
	node.RuntimeToken, node.LastRevision = "the tenant's", 41
	must(t, s.SaveNode(node))
	must(t, s.SaveMode(state.Mode{Interface: "6net0", NodeID: node.NodeID, At: now}))
	must(t, s.SaveStatus(state.Status{WrittenAt: now, Revision: 41, Interface: "6net0", Connector: "0.3.4", Name: "cedar",
		Update: &state.UpdateStatus{LatestVersion: "9.9.9", MinVersion: "9.9.9", ManifestURL: manifest}}))
	must(t, os.WriteFile(in("claims.json"), []byte(`{"version": 1, "node_id": "node_01", "claims": [{"via": "login", "network_id": "net_01"}]}`), 0o600))
	for _, name := range append(state.Names(), unfinished, state.TSNetDir+"/late") {
		if _, err := os.Lstat(in(name)); errors.Is(err, os.ErrNotExist) && name != "enrollment.json" {
			must(t, os.WriteFile(in(name), []byte("{}"), 0o600))
		}
	}
	must(t, os.Chmod(in(state.TSNetDir), 0o755))
	must(t, os.MkdirAll(in("accounts/42"), 0o700))
	must(t, os.WriteFile(in("accounts/42/auth.json"), []byte("{}"), 0o600))
	paths := append(strings.Split(everything(t, m.opts.StateDir), "\n"), in(state.LockFile))
	belongs(serviceUID, paths...)
	return paths
}

// Nothing of what the service user had is root's after: what is kept is in files
// root made, and the rest is gone. So a handle that account has on a file, or
// another name it has given one, reaches nothing that root's daemon reads.
func TestRootsDaemonRunsOnNoFileOfTheServiceUsers(t *testing.T) {
	m := changes(t)
	in := func(name string) string { return filepath.Join(m.opts.StateDir, name) }
	top := filepath.Dir(m.opts.StateDir)
	handed := []string{in(state.LockFile), in(".attach.lock"), in(".watch.lock")}
	var held []*os.File
	was := map[uint64]string{}
	for i, path := range m.lived(t) {
		info, err := os.Lstat(path)
		must(t, err)
		if !info.Mode().IsRegular() || slices.Contains(handed, path) {
			continue
		}
		f, err := os.OpenFile(path, os.O_RDWR, 0)
		must(t, err)
		defer f.Close()
		must(t, os.Link(path, filepath.Join(top, "second-"+string(rune('a'+i)))))
		held, was[fileAt(path).ino] = append(held, f), path
	}
	if len(held) < 12 {
		t.Fatalf("there are %d files: the test set up something else", len(held))
	}

	must(t, Install(t.Context(), m.opts, m.runner))
	m.finished(t)
	must(t, state.CheckRootsStart(m.opts.StateDir, ""))
	for _, f := range held {
		_, err := f.WriteAt(bytes.Repeat([]byte("theirs "), 400), 0)
		must(t, err)
	}
	var names []string
	for _, path := range append(strings.Split(everything(t, m.opts.StateDir), "\n"), in(state.LockFile)) {
		name, err := filepath.Rel(m.opts.StateDir, path)
		must(t, err)
		if name != "." {
			names = append(names, name)
		}
		if of := was[fileAt(path).ino]; of != "" {
			t.Errorf("%s is the file that %s was", path, of)
		}
		if info, err := os.Lstat(path); err != nil || info.Mode().Perm()&0o022 != 0 || info.Mode().IsRegular() && read(t, path) != strings.ReplaceAll(read(t, path), "theirs ", "") {
			t.Errorf("%s: %v, %v, and the old handle reaches it", path, info, err)
		}
	}
	slices.Sort(names)
	if want := []string{".attach.lock", ".lock", ".watch.lock", "claims.json", "mode.json", "node.json", "status.json", "tailscale", "tailscale/tailscaled.state"}; !slices.Equal(names, want) {
		t.Errorf("there is %q\nwant %q", names, want)
	}
	if info, err := os.Lstat(in(state.TSNetDir)); err != nil || info.Mode().Perm() != 0o700 {
		t.Errorf("the engine's directory is %v, %v, want mode 0700", info, err)
	}

	// What is kept says what it said, and no more.
	whole(t, m.opts.StateDir, m.node)
	s := &state.Store{Dir: m.opts.StateDir}
	if claims, err := s.LoadClaims(m.node.NodeID); err != nil || len(claims) != 1 || claims[0] != (state.Claim{Via: state.ViaLogin, NetworkID: "net_01"}) {
		t.Errorf("the record of claims: %+v, %v", claims, err)
	}
	if got, err := s.LoadStatus(); !errors.Is(err, state.ErrNoStatus) {
		t.Errorf("LoadStatus = %+v, %v, want ErrNoStatus: no daemon of root's has written", got, err)
	}
	if update, err := s.LoadUpdate(); err != nil || update == nil || *update != (state.UpdateStatus{ManifestURL: manifest}) {
		t.Errorf("LoadUpdate = %+v, %v, want the manifest's address alone", update, err)
	}
	if ran, evidence := s.RanOnInterface(); ran || !strings.Contains(evidence, "it was changed from userspace mode on 2026-09-06T11:00:00Z") {
		t.Errorf("RanOnInterface = %t, %s", ran, evidence)
	}
	for _, want := range []string{
		"kept node node_01 in " + m.opts.StateDir + ", on https://head.example\n",
		"dropped what this program had kept there: .attach.taken, attach-outcome.json, attach.json, ingress.json, net-check.json\n",
		"removed the login in " + in(state.LoginDir) + ", which was the 6net account's: log in again as root\n",
	} {
		if strings.Count(m.said.String(), want) != 1 {
			t.Errorf("it said\n%s\nwant once\n%s", m.said, want)
		}
	}

	// The next install finds root's own files and writes none of them.
	before := read(t, in("node.json"))
	inodes := []ownedFile{fileAt(in("node.json")), fileAt(in("mode.json")), fileAt(in("tailscale/tailscaled.state"))}
	m.opts.ExpectHeadURL = ""
	must(t, Install(t.Context(), m.opts, m.runner))
	if after := []ownedFile{fileAt(in("node.json")), fileAt(in("mode.json")), fileAt(in("tailscale/tailscaled.state"))}; !slices.Equal(inodes, after) || read(t, in("node.json")) != before {
		t.Error("an install that changes nothing wrote the files again")
	}
}

// What an install cannot keep is refused before anything is stopped, with the
// field or the file that is at fault and what to do. What the service user changes
// while the install runs is refused the same way, with the service started again.
func TestAnIdentityThatCannotBeKeptIsRefused(t *testing.T) {
	type faults struct {
		how  func(t *testing.T, in func(string) string, s *state.Store, n state.Node)
		says string
		todo string
	}
	const again = "Enroll this machine again"
	field := func(name string, how func(*state.Node)) faults {
		return faults{func(t *testing.T, _ func(string) string, s *state.Store, n state.Node) {
			how(&n)
			must(t, s.SaveNode(n))
		},
			"supervise: the identity in %s cannot be kept: its " + name + " is not one an install takes over", again}
	}
	writes := func(name, text, says, todo string) faults {
		return faults{func(t *testing.T, in func(string) string, _ *state.Store, _ state.Node) {
			must(t, os.WriteFile(in(name), []byte(text), 0o600))
		}, says, todo}
	}
	for name, c := range map[string]faults{
		"a credential with a line in it": field("node_credential", func(n *state.Node) { n.NodeCredential = "a\nb" }),
		"a node that is a path":          field("node_id", func(n *state.Node) { n.NodeID = "../../etc" }),
		"no name":                        field("hostname", func(n *state.Node) { n.Hostname = "" }),
		"a gateway of another network":   field("gateway_addr", func(n *state.Node) { n.GatewayAddr, n.GatewayPort = "192.0.2.1", 443 }),
		"a record that is none": writes("claims.json", "{", "supervise: the identity in %s cannot be kept: the record of who this device was given to cannot be read",
			"Put the record's own file there in its place. Without one this device is taken for one that other people may have been given too: if that will do, remove it. Then run the install again"),
		"an engine with no keys":  writes("tailscale/tailscaled.state", "{}", "supervise: the identity in %s cannot be kept: ", again),
		"an engine's file of one": writes("tailscale/tailscaled.state", "words", "supervise: the identity in %s cannot be kept: ", again),
	} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			in := func(name string) string { return filepath.Join(m.opts.StateDir, name) }
			c.how(t, in, &state.Store{Dir: m.opts.StateDir}, m.node)
			belongs(serviceUID, strings.Split(everything(t, m.opts.StateDir), "\n")...)
			before := everything(t, m.opts.StateDir)
			err := Install(t.Context(), m.opts, m.runner)
			if !errors.Is(err, ErrUnfitIdentity) || len(m.runner.calls) != 0 {
				t.Fatalf("Install = %v, and ran %q", err, m.runner.argv())
			}
			if want := strings.Replace(c.says, "%s", m.opts.StateDir, 1); !strings.HasPrefix(err.Error(), want) || !strings.HasSuffix(err.Error(), ". Nothing was written, and nothing was stopped. "+c.todo) {
				t.Errorf("it says\n%v\nwant\n%s…%s", err, want, c.todo)
			}
			if after := everything(t, m.opts.StateDir); after != before {
				t.Errorf("there is\n%s\nwas\n%s", after, before)
			}
			m.asItWas(t)
		})
		t.Run(name+", as the daemon stops", func(t *testing.T) {
			m := changes(t)
			in := func(name string) string { return filepath.Join(m.opts.StateDir, name) }
			m.runner.before = func(line string) error {
				if line == m.c.stop {
					c.how(t, in, &state.Store{Dir: m.opts.StateDir}, m.node)
					belongs(serviceUID, strings.Split(everything(t, m.opts.StateDir), "\n")...)
				}
				return nil
			}
			err := Install(t.Context(), m.opts, m.runner)
			if !errors.Is(err, ErrUnfitIdentity) || ranLast(m.runner) != m.c.resume {
				t.Fatalf("Install = %v, and ran %q", err, m.runner.argv())
			}
			says(t, err, strings.Replace(c.says, "%s", m.opts.StateDir, 1), "was started again by the unit it had.", c.todo)
			if strings.Contains(err.Error(), "nothing was stopped") {
				t.Errorf("it says that nothing was stopped: %v", err)
			}
			m.asItWas(t)
		})
	}
}

// Root's daemon takes what the control server says of the network for true, and
// the service user wrote which one that is. So the install is told which to expect,
// and is refused where it was not, or where another is named, with what a person
// has to be asked.
func TestAnInstallToRootIsToldWhichControlServerToExpect(t *testing.T) {
	for name, c := range map[string]struct {
		expects, names string
		refused        bool
	}{
		"the same":                     {"https://head.example", "https://head.example", false},
		"the same, written otherwise":  {"HTTPS://HEAD.example:443/", "https://head.example", false},
		"one on a private address":     {"http://10.0.0.1:8080", "http://10.0.0.1:8080/", false},
		"nobody said":                  {"", "https://head.example", true},
		"another":                      {"https://head.example", "https://other.example", true},
		"another port":                 {"https://head.example", "https://head.example:8443", true},
		"one a terminal would act on":  {"https://head.example", "https://head.example.\u202eelif", true},
		"another, and nobody had said": {"", "https://other.example", true},
	} {
		for _, late := range []bool{false, true} {
			t.Run(name+map[bool]string{true: ", changed as the daemon stops"}[late], func(t *testing.T) {
				m := changes(t)
				s, node := &state.Store{Dir: m.opts.StateDir}, m.node
				rename := func() {
					node.HeadURL = c.names
					must(t, s.SaveNode(node))
					belongs(serviceUID, filepath.Join(m.opts.StateDir, "node.json"))
				}
				if late && c.expects == "" {
					t.Skip("refused before the daemon is stopped")
				}
				m.opts.ExpectHeadURL = c.expects
				if late {
					node.HeadURL = c.expects
					must(t, s.SaveNode(node))
					belongs(serviceUID, filepath.Join(m.opts.StateDir, "node.json"))
					m.runner.before = func(line string) error {
						if line == m.c.stop {
							rename()
						}
						return nil
					}
				} else {
					rename()
				}
				err := Install(t.Context(), m.opts, m.runner)
				if !c.refused {
					must(t, err)
					m.finished(t)
					return
				}
				var head *UnconfirmedHeadError
				if !errors.As(err, &head) {
					t.Fatalf("Install = %v, want an UnconfirmedHeadError", err)
				}
				names := strings.ReplaceAll(c.names, "\u202e", "%E2%80%AE")
				if want := (UnconfirmedHeadError{StateDir: m.opts.StateDir, NodeID: "node_01", HeadURL: names, Expected: c.expects, Late: late, account: "6net"}); *head != want {
					t.Errorf("it carries\n%+v\nwant\n%+v", *head, want)
				}
				told := "this install was not told which to expect"
				if c.expects != "" {
					told = "this install was told to expect " + c.expects
				}
				want := "supervise: the daemon is to run as root on the identity of node node_01 in " + m.opts.StateDir + ", which the 6net account has kept until now. It names " + names + " as its control server, and " + told
				if late {
					says(t, err, want, "was started again by the unit it had.", "Run the install again with the address this machine's network uses, or enroll the machine again.")
					if ranLast(m.runner) != m.c.resume {
						t.Errorf("ran %q", m.runner.argv())
					}
				} else if err.Error() != want+". Nothing was written, and nothing was stopped. Run the install again with the address this machine's network uses, or enroll the machine again" || len(m.runner.calls) != 0 {
					t.Errorf("it says\n%v\nand ran %q", err, m.runner.argv())
				}
				m.asItWas(t)
			})
		}
	}
}

// What that account wrote is checked before anybody is asked about it. So what the
// error carries may be printed as it is, and one with a control in it, or a letter
// that looks like another, is refused by the name of its field alone.
func TestWhatAPersonIsAskedAboutMayBePrinted(t *testing.T) {
	type fields struct{ head, node string }
	good := fields{"https://head.example", "node_01"}
	for name, c := range map[string]struct {
		field string
		with  func(*fields)
	}{
		"a control in the address":              {"head_url", func(f *fields) { f.head += "/\x1b[2J" }},
		"a line in the address":                 {"head_url", func(f *fields) { f.head += "/\r\nx" }},
		"a letter of another script":            {"head_url", func(f *fields) { f.head = "https://he\u0430d.example/x" }},
		"a control in the node":                 {"node_id", func(f *fields) { f.node += "\x1b[2J" }},
		"one that turns the words, in the node": {"node_id", func(f *fields) { f.node += "\u202e" }},
	} {
		for _, enrollment := range []bool{false, true} {
			if enrollment && c.field == "node_id" {
				continue // It has none.
			}
			for _, late := range []bool{false, true} {
				t.Run(fmt.Sprintf("%s, enrollment %v, as the daemon stops %v", name, enrollment, late), func(t *testing.T) {
					m := changes(t)
					s := &state.Store{Dir: m.opts.StateDir}
					file := "node.json"
					if enrollment {
						file = "enrollment.json"
						must(t, os.Remove(filepath.Join(m.opts.StateDir, "node.json")))
						must(t, os.RemoveAll(filepath.Join(m.opts.StateDir, state.TSNetDir)))
					}
					names := func(f fields) {
						if enrollment {
							e := mintedEnrollment()
							e.HeadURL = f.head
							save(t, m.opts.StateDir, e)
						} else {
							node := m.node
							node.HeadURL, node.NodeID = f.head, f.node
							must(t, s.SaveNode(node))
						}
						belongs(serviceUID, filepath.Join(m.opts.StateDir, file))
					}
					bad := good
					c.with(&bad)
					m.opts.ExpectHeadURL = ""
					names(bad)
					if late {
						m.opts.ExpectHeadURL = good.head
						names(good)
						m.runner.before = func(line string) error {
							if line == m.c.stop {
								names(bad)
							}
							return nil
						}
					}
					err := Install(t.Context(), m.opts, m.runner)
					var head *UnconfirmedHeadError
					if errors.As(err, &head) || !errors.Is(err, ErrUnfitIdentity) {
						t.Fatalf("Install = %v, want ErrUnfitIdentity", err)
					}
					if !strings.Contains(err.Error(), "its "+c.field+" is not one an install takes over") {
						t.Errorf("it does not name %s: %v", c.field, err)
					}
					for _, value := range []string{bad.head, bad.node} {
						if value != good.head && value != good.node && strings.Contains(err.Error(), value) {
							t.Errorf("it repeats %q: %q", value, err)
						}
					}
					if strings.ContainsFunc(err.Error(), func(r rune) bool { return r != '\n' && !unicode.IsPrint(r) }) {
						t.Errorf("it has a control in it: %q", err)
					}
				})
			}
		}
	}
	// And what it says is clean whatever it is made of.
	const esc = "\x1b[2J"
	said := (&UnconfirmedHeadError{StateDir: "/s" + esc, NodeID: "n" + esc, HeadURL: "h" + esc, Expected: "e" + esc, account: "6net"}).Error()
	if strings.Contains(said, "\x1b") || strings.Count(said, "\uFFFD[2J") != 4 {
		t.Errorf("it says %q", said)
	}
}

// Only that install reads what is expected: not one whose files are root's
// already, and not one that gives the directory to the service user.
func TestWhatIsExpectedIsReadOnlyInAChangeToRoot(t *testing.T) {
	m := changes(t)
	belongs(0, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
	m.rootsUnit(t)
	back := changesBack(t)
	for name, m := range map[string]*changing{"root's already": m, "to the service user": back} {
		m.opts.ExpectHeadURL = "https://other.example"
		if err := Install(t.Context(), m.opts, m.runner); err != nil {
			t.Errorf("%s: Install = %v", name, err)
		}
	}
}

// An enrollment vouches for the address in it where it comes from the environment
// or from a directory that is not the service user's. One that account could have
// written is checked and asked about as an identity is, and then root writes it.
func TestAnEnrollmentOfTheServiceUsersIsAskedAbout(t *testing.T) {
	for name, c := range map[string]struct {
		// from puts the enrollment somewhere, and says where.
		from  func(t *testing.T, m *changing, e state.Enrollment)
		asked bool
	}{
		"out of the environment":      {func(t *testing.T, m *changing, _ state.Enrollment) { m.opts.LookupEnv = environment(minted(t)) }, false},
		"out of a person's directory": {func(t *testing.T, m *changing, e state.Enrollment) { save(t, m.opts.SourceStateDir, e) }, false},
		"out of a directory of the service user's": {func(t *testing.T, m *changing, e state.Enrollment) {
			save(t, m.opts.SourceStateDir, e)
			belongs(serviceUID, m.opts.SourceStateDir, filepath.Join(m.opts.SourceStateDir, "enrollment.json"))
		}, true},
		"out of the state directory": {func(t *testing.T, m *changing, e state.Enrollment) {
			save(t, m.opts.StateDir, e)
			belongs(serviceUID, filepath.Join(m.opts.StateDir, "enrollment.json"))
			m.opts.SourceStateDir = m.opts.StateDir
		}, true},
		"root's, in the service user's directory": {func(t *testing.T, m *changing, e state.Enrollment) {
			save(t, m.opts.StateDir, e)
			m.opts.SourceStateDir = m.opts.StateDir
		}, true},
		"the service user's, in root's directory": {func(t *testing.T, m *changing, e state.Enrollment) {
			save(t, m.opts.StateDir, e)
			belongs(0, m.opts.StateDir)
			belongs(serviceUID, filepath.Join(m.opts.StateDir, "enrollment.json"))
			m.opts.SourceStateDir = m.opts.StateDir
		}, true},
		"waiting in the state directory": {func(t *testing.T, m *changing, e state.Enrollment) {
			if m.opts.ReplaceIdentity {
				t.Skip("it is no offer in place of an identity")
			}
			save(t, m.opts.StateDir, e)
			belongs(serviceUID, filepath.Join(m.opts.StateDir, "enrollment.json"))
		}, true},
	} {
		for _, replaces := range []bool{false, true} {
			t.Run(name+map[bool]string{true: ", in place of an identity"}[replaces], func(t *testing.T) {
				m := changes(t)
				m.opts.ExpectHeadURL, m.opts.ReplaceIdentity = "", replaces
				if !replaces {
					must(t, os.Remove(filepath.Join(m.opts.StateDir, "node.json")))
					must(t, os.RemoveAll(filepath.Join(m.opts.StateDir, state.TSNetDir)))
				}
				was := mintedEnrollment()
				c.from(t, m, was)
				at := filepath.Join(m.opts.StateDir, "enrollment.json")
				keepInode(at)
				had, hadNone := os.Lstat(at)
				err := Install(t.Context(), m.opts, m.runner)
				if c.asked {
					var head *UnconfirmedHeadError
					if !errors.As(err, &head) || head.NodeID != "" || head.HeadURL != was.HeadURL || len(m.runner.calls) != 0 {
						t.Fatalf("Install = %v, and ran %q, want it asked", err, m.runner.argv())
					}
					says(t, err, "supervise: the daemon is to run as root on an enrollment in "+m.opts.StateDir+", which the 6net account has kept until now")
					m.opts.ExpectHeadURL = was.HeadURL
					err = Install(t.Context(), m.opts, m.runner)
				}
				must(t, err)
				m.finished(t)
				must(t, state.CheckRootsStart(m.opts.StateDir, ""))
				if got := loadEnrollment(t, m.opts.StateDir); got != was {
					t.Errorf("staged %+v\nwant %+v", got, was)
				}
				if has, err := os.Lstat(at); err != nil || hadNone == nil && os.SameFile(has, had) {
					t.Errorf("the enrollment is in the file that account had (%v)", err)
				}
				for _, name := range []string{"node.json", "mode.json", "claims.json", "status.json", state.TSNetDir} {
					if _, err := os.Lstat(filepath.Join(m.opts.StateDir, name)); !errors.Is(err, os.ErrNotExist) {
						t.Errorf("%s: %v, want it gone", name, err)
					}
				}
			})
		}
	}
	// One that account wrote, with a field this program does not write.
	m := changes(t)
	bad := mintedEnrollment()
	bad.Nonce = "a\nb"
	save(t, m.opts.SourceStateDir, bad)
	belongs(serviceUID, m.opts.SourceStateDir, filepath.Join(m.opts.SourceStateDir, "enrollment.json"))
	m.opts.ReplaceIdentity = true
	err := Install(t.Context(), m.opts, m.runner)
	if !errors.Is(err, ErrUnfitIdentity) || len(m.runner.calls) != 0 {
		t.Fatalf("Install = %v, and ran %q", err, m.runner.argv())
	}
	says(t, err, "supervise: the enrollment in "+m.opts.SourceStateDir+" cannot be kept: its nonce is not one an install takes over")
}

// An address that the client would fetch no release from is not kept, and nothing of
// the status is then.
func TestAnAddressOfNoReleaseIsNotKept(t *testing.T) {
	for _, address := range []string{"", "http://releases.example/manifest.json", "file:///etc/passwd", "https://releases.example/\nmanifest.json"} {
		m := changes(t)
		s := &state.Store{Dir: m.opts.StateDir}
		must(t, s.SaveStatus(state.Status{WrittenAt: now, Update: &state.UpdateStatus{ManifestURL: address}}))
		belongs(serviceUID, filepath.Join(m.opts.StateDir, "status.json"))
		must(t, Install(t.Context(), m.opts, m.runner))
		m.finished(t)
		if update, err := s.LoadUpdate(); !errors.Is(err, state.ErrNoStatus) {
			t.Errorf("%q: LoadUpdate = %+v, %v, want no file", address, update, err)
		}
	}
}

// How the node ran is not to be told from what the service user wrote: an install
// to root without the overlay's filter is one for a node that has not run behind it.
func TestTheServiceUsersWordIsNoneOnHowTheNodeRan(t *testing.T) {
	m := changes(t)
	m.lived(t)
	m.opts.CheckIngress = func(string) error { return errors.New("operation not permitted") }
	err := Install(t.Context(), m.opts, m.runner)
	if !errors.Is(err, ErrNoIngressFilter) || len(m.runner.calls) != 0 {
		t.Fatalf("Install = %v, and ran %q", err, m.runner.argv())
	}
	says(t, err, "last ran in interface mode: its state directory is the 6net account's, as a node in userspace mode has it. Nothing was installed")
	m.asItWas(t)
}

// What comes to be the service user's once the install has looked was not read, so
// nothing is kept of it, and the install ends there.
func TestWhatWasNotReadIsNotPassedOver(t *testing.T) {
	m := changes(t)
	belongs(0, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
	m.rootsUnit(t)
	owner, asked := m.opts.look.owner, false
	m.opts.look.owner = func(path string, uid uint32) uint32 {
		if asked && filepath.Base(path) == "claims.json" {
			asked = false
			return serviceUID
		}
		return owner(path, uid)
	}
	must(t, os.WriteFile(filepath.Join(m.opts.StateDir, "claims.json"), []byte("{}"), 0o600))
	m.opts.handing = func(context.Context, Runner, string, string) error { asked = true; return nil }
	err := Install(t.Context(), m.opts, m.runner)
	if err == nil || asked {
		t.Fatalf("Install = %v, and it was asked %t", err, !asked)
	}
	says(t, err, "something in it was another account's as it was looked at, and is root's now")
}

// A daemon that had begun to join has a key that the control server may know. Root's
// goes on with it where the install stages the same enrollment, and not with another.
func TestAJoinThatHadBegunGoesOnAsRoot(t *testing.T) {
	for _, same := range []bool{true, false} {
		m := changes(t)
		must(t, os.Remove(filepath.Join(m.opts.StateDir, "node.json")))
		waiting := mintedEnrollment()
		if !same {
			waiting.EnrollmentID = "enr_another"
		}
		save(t, m.opts.StateDir, waiting)
		belongs(serviceUID, filepath.Join(m.opts.StateDir, "enrollment.json"))
		m.opts.LookupEnv = environment(minted(t))
		must(t, Install(t.Context(), m.opts, m.runner))
		m.finished(t)
		if got := loadEnrollment(t, m.opts.StateDir); got != mintedEnrollment() {
			t.Errorf("the same %t: staged %+v", same, got)
		}
		if _, err := os.Lstat(filepath.Join(m.opts.StateDir, state.TSNetDir, "tailscaled.state")); (err == nil) != same {
			t.Errorf("the same %t: the key it joined with: %v", same, err)
		}
	}
}

// An enrollment that has run out is not kept, beside an identity or with none, and
// one line says that it was removed and no more of it.
func TestAnEnrollmentThatHasRunOutIsRemoved(t *testing.T) {
	for name, identity := range map[string]bool{"beside an identity": true, "on a machine with none": false} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			at := filepath.Join(m.opts.StateDir, "enrollment.json")
			old := mintedEnrollment()
			old.ExpiresAt = "2026-01-01T00:00:00Z"
			save(t, m.opts.StateDir, old)
			belongs(serviceUID, at)
			if !identity {
				must(t, os.Remove(filepath.Join(m.opts.StateDir, "node.json")))
				m.opts.AllowUnenrolled = true
				// Nothing is kept that names a control server, so none is asked about.
				m.opts.ExpectHeadURL = ""
			}
			must(t, Install(t.Context(), m.opts, m.runner))
			m.finished(t)
			if identity {
				whole(t, m.opts.StateDir, m.node)
			}
			if _, err := os.Lstat(at); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("the enrollment: %v, want it gone", err)
			}
			if want := "removed an enrollment that had run out from " + m.opts.StateDir + "\n"; strings.Count(m.said.String(), want) != 1 || strings.Contains(m.said.String(), "enrollment.json") {
				t.Errorf("it said\n%s\nwant once, and nothing else of the file\n%s", m.said, want)
			}
		})
	}
}

// An install that was killed once root had the directory leaves some of it root's
// and some of it the service user's. The next one finds that, whatever part it is,
// and ends as the first would have.
func TestAnInstallThatWasKilledIsFinishedByTheNext(t *testing.T) {
	// In the order they are written.
	order := []string{"", state.TSNetDir, "claims.json", "mode.json", "status.json", "ingress.json", ".watch.lock"}
	for i, last := range order {
		t.Run("after "+last, func(t *testing.T) {
			m := changes(t)
			m.lived(t)
			belongs(0, m.opts.StateDir, filepath.Join(m.opts.StateDir, state.LockFile))
			for _, name := range order[1 : i+1] {
				at := filepath.Join(m.opts.StateDir, name)
				belongs(0, at)
				if name == state.TSNetDir {
					belongs(0, strings.Split(everything(t, at), "\n")...)
				}
			}
			if m.notGiven(t) == "" {
				t.Fatal("it is all root's: the test set up something else")
			}
			expects := m.opts.ExpectHeadURL
			m.opts.ExpectHeadURL = ""
			var head *UnconfirmedHeadError
			if err := Install(t.Context(), m.opts, m.runner); !errors.As(err, &head) {
				t.Errorf("Install = %v, want it asked again", err)
			}
			m.opts.ExpectHeadURL = expects
			must(t, Install(t.Context(), m.opts, m.runner))
			m.finished(t)
			must(t, state.CheckRootsStart(m.opts.StateDir, ""))
			whole(t, m.opts.StateDir, m.node)
			if _, err := os.Lstat(filepath.Join(m.opts.StateDir, state.LoginDir)); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("the login: %v", err)
			}
		})
	}
}

// What an install keeps is no larger than what the next one reads. Certificates that
// were on one line each are written on many, and one that would not fit then is
// refused.
func TestWhatIsKeptFitsTheNextInstall(t *testing.T) {
	lines := strings.Split(strings.TrimSpace(gatewayCA), "\n")
	oneLine := lines[0] + "\n" + strings.Join(lines[1:len(lines)-1], "") + "\n" + lines[len(lines)-1] + "\n"
	const most = 1 << 20
	sized := func(size int) *changing {
		m := changes(t)
		node := m.node
		node.GatewayAddr, node.GatewayPort, node.CAPEM = "fd06:6e7:0:1::9", 443, ""
		bare, err := json.Marshal(node)
		must(t, err)
		each, err := json.Marshal(oneLine)
		must(t, err)
		node.CAPEM = strings.Repeat(oneLine, (size-len(bare)-len(`,"ca_pem":""`))/(len(each)-2))
		must(t, (&state.Store{Dir: m.opts.StateDir}).SaveNode(node))
		at := filepath.Join(m.opts.StateDir, "node.json")
		belongs(serviceUID, at)
		if len(read(t, at)) > most {
			t.Fatalf("node.json is %d bytes, which is no longer read", len(read(t, at)))
		}
		return m
	}

	m := sized(most)
	err := Install(t.Context(), m.opts, m.runner)
	if !errors.Is(err, ErrUnfitIdentity) || len(m.runner.calls) != 0 {
		t.Fatalf("Install = %v, and ran %q", err, m.runner.argv())
	}
	says(t, err, "its ca_pem is not one an install takes over")
	m.asItWas(t)

	m = sized(most * 95 / 100)
	must(t, Install(t.Context(), m.opts, m.runner))
	m.finished(t)
	first := read(t, filepath.Join(m.opts.StateDir, "node.json"))
	// The next one finds what the first wrote, in a directory the service user had.
	again := changes(t)
	must(t, os.WriteFile(filepath.Join(again.opts.StateDir, "node.json"), []byte(first), 0o600))
	belongs(serviceUID, filepath.Join(again.opts.StateDir, "node.json"))
	must(t, Install(t.Context(), again.opts, again.runner))
	again.finished(t)
	if second := read(t, filepath.Join(again.opts.StateDir, "node.json")); second != first {
		t.Errorf("the next install wrote %d bytes, and the first %d", len(second), len(first))
	}
}

// What the service user puts by a name that is removed or written anew goes, and
// stops nothing: a pipe, a link, a directory with more in it. What a link leads to
// is as it was.
func TestWhatIsNotReadMayBeAnything(t *testing.T) {
	for name := range treatments {
		if does := treatments[name]; does != replaced && does != removed {
			continue
		}
		for kind, put := range map[string]func(at, outside string) error{
			"a pipe": func(at, _ string) error { return unix.Mkfifo(at, 0o600) },
			"a link": func(at, outside string) error { return os.Symlink(outside, at) },
			"a directory": func(at, outside string) error {
				return errors.Join(os.MkdirAll(at, 0o700), os.Symlink(outside, filepath.Join(at, "link")))
			},
		} {
			m := changes(t)
			outside, at := t.TempDir(), filepath.Join(m.opts.StateDir, name)
			must(t, os.WriteFile(filepath.Join(outside, "file"), []byte("another's"), 0o600))
			must(t, os.RemoveAll(at))
			must(t, put(at, outside))
			belongs(serviceUID, at)
			if err := Install(t.Context(), m.opts, m.runner); err != nil {
				t.Errorf("%s for %s: Install = %v", kind, name, err)
				continue
			}
			m.finished(t)
			must(t, state.CheckRootsStart(m.opts.StateDir, ""))
			whole(t, m.opts.StateDir, m.node)
			if got := read(t, filepath.Join(outside, "file")); got != "another's" {
				t.Errorf("%s for %s: what it led to is %q", kind, name, got)
			}
		}
	}
}

// What the install reads is opened only where it is a plain file, and a pipe that
// comes in its place once the daemon is stopped holds nothing up.
func TestAPipeIsNotWaitedOn(t *testing.T) {
	for _, name := range []string{"node.json", "claims.json", state.TSNetDir + "/tailscaled.state"} {
		m := changes(t)
		m.opts.handing = func(context.Context, Runner, string, string) error {
			at := filepath.Join(m.opts.StateDir, name)
			os.Remove(at)
			must(t, unix.Mkfifo(at, 0o600))
			belongs(serviceUID, at)
			return nil
		}
		err := Install(t.Context(), m.opts, m.runner)
		if !errors.Is(err, ErrUntrustedDirectory) && !errors.Is(err, ErrUnfitIdentity) || ranLast(m.runner) != m.c.resume {
			t.Errorf("%s: Install = %v, and ran %q", name, err, m.runner.argv())
		}
		m.asItWas(t)
	}
}

// What the install found can be gone once the daemon is stopped: an enrollment that
// ran out, or has not the minute left that a daemon is given to join in, and an
// identity the daemon gave up. There is nothing to run on then, and the install is
// refused as one that found nothing is, with the directory as it was. What is so at the
// first look is refused before anything is stopped. A machine that may be unenrolled is
// installed.
func TestNothingLeftToKeepIsRefused(t *testing.T) {
	for _, unenrolled := range []bool{false, true} {
		for name, c := range map[string]struct {
			waiting bool
			// left is the life the enrollment has once the daemon is stopped.
			left time.Duration
			// early is one that has no more at the first look.
			early, kept bool
		}{
			"an enrollment that runs out":         {waiting: true},
			"one with less than a minute":         {waiting: true, left: offerMargin - time.Second},
			"one with a minute and no more":       {waiting: true, left: offerMargin},
			"one with a minute at the first look": {waiting: true, left: offerMargin, early: true},
			"one with more than that":             {waiting: true, left: offerMargin + time.Second, kept: true},
			"an identity that goes":               {},
		} {
			t.Run(fmt.Sprintf("%s, %t", name, unenrolled), func(t *testing.T) {
				m := changes(t)
				m.opts.SourceStateDir, m.opts.AllowUnenrolled = m.opts.StateDir, unenrolled
				node, at := filepath.Join(m.opts.StateDir, "node.json"), now
				runsOut, err := time.Parse(time.RFC3339, mintedEnrollment().ExpiresAt)
				must(t, err)
				if c.waiting {
					must(t, os.Remove(node))
					save(t, m.opts.StateDir, mintedEnrollment())
					belongs(serviceUID, filepath.Join(m.opts.StateDir, "enrollment.json"))
				}
				if c.early {
					at = runsOut.Add(-c.left)
				}
				before := everything(t, m.opts.StateDir)
				m.opts.Now = func() time.Time { return at }
				m.runner.before = func(line string) error {
					if line == m.c.stop {
						at = runsOut.Add(-c.left)
						os.Remove(node)
					}
					return nil
				}
				err = Install(t.Context(), m.opts, m.runner)
				if unenrolled || c.kept {
					must(t, err)
					m.finished(t)
					if _, err := (&state.Store{Dir: m.opts.StateDir}).LoadEnrollment(); (err == nil) != (c.left > 0) {
						t.Errorf("LoadEnrollment = %v", err)
					}
					return
				}
				if c.early {
					if !errors.Is(err, state.ErrNoEnrollment) || len(m.runner.calls) != 0 {
						t.Fatalf("Install = %v, and ran %q", err, m.runner.argv())
					}
					says(t, err, "supervise: no enrollment in "+m.opts.StateDir+", and no identity", "Nothing was written, and nothing was stopped. For a fresh enrollment, ")
					if after := everything(t, m.opts.StateDir); after != before {
						t.Errorf("there is\n%s\nwas\n%s", after, before)
					}
					m.asItWas(t)
					return
				}
				if !errors.Is(err, state.ErrNoEnrollment) || ranLast(m.runner) != m.c.resume {
					t.Fatalf("Install = %v, and ran %q", err, m.runner.argv())
				}
				says(t, err, "Nothing in "+m.opts.StateDir+" was changed.", "was started again by the unit it had.")
				m.asItWas(t)
				if _, err := os.Lstat(filepath.Join(m.opts.StateDir, state.TSNetDir, "tailscaled.state")); err != nil {
					t.Errorf("the key it had begun to join with: %v", err)
				}
			})
		}
	}
}

// Beside an identity an enrollment is not kept, whatever it is, and none stops the
// install: not one that is no file, and not one that others may write, which is no
// offer either. What a link leads to is as it was. An install that is told to replace
// the identity reads it, and refuses what it may not read.
func TestWhateverIsBesideAnIdentityForAnEnrollmentIsDropped(t *testing.T) {
	text, err := json.Marshal(mintedEnrollment())
	must(t, err)
	for kind, put := range map[string]func(at, outside string) error{
		"a pipe": func(at, _ string) error { return unix.Mkfifo(at, 0o600) },
		"a link": func(at, outside string) error { return os.Symlink(filepath.Join(outside, "file"), at) },
		"a directory": func(at, outside string) error {
			return errors.Join(os.MkdirAll(filepath.Join(at, "more"), 0o700), os.Symlink(outside, filepath.Join(at, "more/link")))
		},
		"one that others may write": func(at, _ string) error {
			return errors.Join(os.WriteFile(at, text, 0o600), os.Chmod(at, 0o666))
		},
	} {
		for _, replace := range []bool{false, true} {
			for _, inPlace := range []bool{false, true} {
				t.Run(fmt.Sprintf("%s, told to replace %t, in place %t", kind, replace, inPlace), func(t *testing.T) {
					m := changes(t)
					m.opts.ReplaceIdentity = replace
					if inPlace {
						m.opts.SourceStateDir = m.opts.StateDir
					}
					outside, at := t.TempDir(), filepath.Join(m.opts.StateDir, "enrollment.json")
					must(t, os.WriteFile(filepath.Join(outside, "file"), text, 0o600))
					must(t, put(at, outside))
					belongs(serviceUID, at)
					err := Install(t.Context(), m.opts, m.runner)
					if replace {
						if !errors.Is(err, ErrUntrustedDirectory) || len(m.runner.calls) != 0 {
							t.Errorf("Install = %v, and ran %q", err, m.runner.argv())
						}
						m.asItWas(t)
						return
					}
					must(t, err)
					m.finished(t)
					must(t, state.CheckRootsStart(m.opts.StateDir, ""))
					whole(t, m.opts.StateDir, m.node)
					if _, err := os.Lstat(at); !errors.Is(err, os.ErrNotExist) {
						t.Errorf("the enrollment: %v, want it gone", err)
					}
					if got := read(t, filepath.Join(outside, "file")); got != string(text) {
						t.Errorf("what it led to is %q", got)
					}
				})
			}
		}
	}
}

// Whatever text the service user's file holds for the origin is not read for keeping:
// it is not checked, not written, and not said. The daemon takes the one its first
// configuration names, whatever there was before.
func TestTheOriginIsTakenFromTheConfiguration(t *testing.T) {
	const names = "https://control.example"
	for kind, had := range map[string]string{"another": "https://elsewhere.example", "the same": names, "no address": "elsewhere", "a control": "https://elsewhere.example\x1b[2J", "none": ""} {
		t.Run(kind+", of an identity", func(t *testing.T) {
			m := changes(t)
			s, node := &state.Store{Dir: m.opts.StateDir}, m.node
			node.Origin = had
			must(t, s.SaveNode(node))
			belongs(serviceUID, filepath.Join(m.opts.StateDir, "node.json"))
			must(t, Install(t.Context(), m.opts, m.runner))
			m.finished(t)
			whole(t, m.opts.StateDir, m.node) // Which has none.
			if strings.Contains(m.said.String(), "elsewhere") {
				t.Errorf("it said\n%s", m.said)
			}
			must(t, s.RecordOrigin(names))
			node = m.node
			node.Origin = names
			whole(t, m.opts.StateDir, node)
		})
		for _, offered := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s, of an enrollment, out of the account's own directory %t", kind, offered), func(t *testing.T) {
				m := changes(t)
				must(t, os.Remove(filepath.Join(m.opts.StateDir, "node.json")))
				dir := m.opts.StateDir
				if offered {
					dir = t.TempDir()
					m.opts.SourceStateDir = dir
				}
				e := mintedEnrollment()
				e.Origin = had
				save(t, dir, e)
				belongs(serviceUID, dir, filepath.Join(dir, "enrollment.json"))
				must(t, Install(t.Context(), m.opts, m.runner))
				m.finished(t)
				if got := loadEnrollment(t, m.opts.StateDir); got != mintedEnrollment() {
					t.Errorf("the enrollment is %+v", got)
				}
			})
		}
	}
}

// An enrollment that is root's own, in root's directory, names the origin still: it is
// something else there that is the service user's.
func TestTheOriginOfRootsOwnEnrollmentIsKept(t *testing.T) {
	m := changes(t)
	must(t, os.Remove(filepath.Join(m.opts.StateDir, "node.json")))
	e := mintedEnrollment()
	e.Origin = "https://control.example"
	save(t, m.opts.StateDir, e)
	belongs(0, m.opts.StateDir, filepath.Join(m.opts.StateDir, "enrollment.json"))
	m.opts.ExpectHeadURL = ""
	must(t, Install(t.Context(), m.opts, m.runner))
	if got := loadEnrollment(t, m.opts.StateDir); got != e {
		t.Errorf("the enrollment is %v with the origin %q, want %v with %q", got, got.Origin, e, e.Origin)
	}
}

// What is by a removed name may be deeper than the install can go. It is stopped with
// the service then, and says what is left and to remove it by hand.
func TestWhatCannotBeRemovedIsLeftToAPerson(t *testing.T) {
	m := changes(t)
	at := filepath.Join(m.opts.StateDir, "net-check.json")
	must(t, os.MkdirAll(filepath.Join(at, strings.Repeat("d/", 400)), 0o700))
	belongs(serviceUID, at)
	var had unix.Rlimit
	must(t, unix.Getrlimit(unix.RLIMIT_NOFILE, &had))
	t.Cleanup(func() { unix.Setrlimit(unix.RLIMIT_NOFILE, &had) })
	m.opts.handing = func(context.Context, Runner, string, string) error {
		// Room for more than an install has open, and for less than the depth.
		next, err := os.Open(os.DevNull)
		if err != nil {
			return err
		}
		defer next.Close()
		few := had
		few.Cur = uint64(next.Fd()) + 200
		return unix.Setrlimit(unix.RLIMIT_NOFILE, &few)
	}
	err := Install(t.Context(), m.opts, m.runner)
	must(t, unix.Setrlimit(unix.RLIMIT_NOFILE, &had))
	if err == nil {
		t.Fatal("it was removed: the test set up something else")
	}
	says(t, err, "removing "+at+": ", "too many open files. Remove what is left of it by hand", m.opts.Label+" is left stopped", "run install again")
	if last := ranLast(m.runner); last != m.c.stop {
		t.Errorf("the last it ran is %q, want the stop", last)
	}
	m.opts.handing = nil
	must(t, os.RemoveAll(at))
	must(t, Install(t.Context(), m.opts, m.runner))
	m.finished(t)
	whole(t, m.opts.StateDir, m.node)
}

// An install that stages an enrollment of its own keeps no key of another join, and
// one that is ended once it has staged leaves none for the next to take for this one's.
func TestNoKeyOfAnotherJoinIsLeftBesideWhatIsStaged(t *testing.T) {
	m := changes(t)
	must(t, os.Remove(filepath.Join(m.opts.StateDir, "node.json")))
	m.opts.LookupEnv = environment(minted(t))
	afterStaging = func() { panic("ended here") }
	t.Cleanup(func() { afterStaging = nil })
	func() {
		defer func() {
			if recover() == nil {
				t.Error("it did not come to stage anything")
			}
		}()
		Install(t.Context(), m.opts, m.runner)
	}()
	afterStaging, m.opts.LookupEnv = nil, environment(nil)
	must(t, Install(t.Context(), m.opts, m.runner))
	m.finished(t)
	if got := loadEnrollment(t, m.opts.StateDir); got != mintedEnrollment() {
		t.Errorf("staged %+v", got)
	}
	if _, err := os.Lstat(filepath.Join(m.opts.StateDir, state.TSNetDir)); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the keys of before: %v, want them gone", err)
	}
}

// PrepareDirectories removes nothing: what an install removes of the service user's in
// a directory of root's is left to it, and said.
func TestPrepareDirectoriesRemovesNothing(t *testing.T) {
	m := changes(t)
	belongs(0, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
	login, unfinished := filepath.Join(m.opts.StateDir, state.LoginDir), filepath.Join(m.opts.StateDir, ".node.json.123")
	must(t, os.MkdirAll(login, 0o700))
	must(t, os.WriteFile(filepath.Join(login, "session"), []byte("{}"), 0o600))
	must(t, os.WriteFile(unfinished, nil, 0o600))
	belongs(serviceUID, login, filepath.Join(login, "session"), unfinished)
	was := everything(t, m.opts.StateDir)
	must(t, PrepareDirectories(t.Context(), m.opts, m.runner))
	if got := everything(t, m.opts.StateDir); got != was {
		t.Errorf("it holds\n%s\nand held\n%s", got, was)
	}
	want := "left " + unfinished + " to the install, which removes it: it is the 6net account's\nleft " + login + " to the install, which removes it: it is the 6net account's\n"
	if m.said.String() != want {
		t.Errorf("it said %q, want %q", m.said, want)
	}
	if whose(t, m.opts, login) != serviceUID {
		t.Error("the login was given")
	}
}

// Beside an identity an enrollment is not kept, and one that cannot be read does not
// stop the install.
func TestAnEnrollmentThatCannotBeReadBesideAnIdentityIsDropped(t *testing.T) {
	m := changes(t)
	m.opts.SourceStateDir = m.opts.StateDir
	at := filepath.Join(m.opts.StateDir, "enrollment.json")
	must(t, os.WriteFile(at, []byte("{"), 0o600))
	belongs(serviceUID, at)
	must(t, Install(t.Context(), m.opts, m.runner))
	m.finished(t)
	whole(t, m.opts.StateDir, m.node)
	if _, err := os.Lstat(at); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the enrollment: %v, want it gone", err)
	}
}

// What another account named, or wrote, is made fit to print in a refusal.
func TestARefusalShowsNoControls(t *testing.T) {
	m := changes(t)
	at := filepath.Join(m.opts.StateDir, state.TSNetDir, "a\x1b[2Jb")
	must(t, os.WriteFile(at, nil, 0o600))
	belongs(65534, at)
	err := Install(t.Context(), m.opts, m.runner)
	if !errors.Is(err, ErrUntrustedDirectory) || strings.Contains(err.Error(), "\x1b") {
		t.Errorf("Install = %q", err)
	}
	m = changes(t)
	must(t, os.Remove(filepath.Join(m.opts.StateDir, "node.json")))
	e := mintedEnrollment()
	e.ExpiresAt = "\x1b[2J"
	save(t, m.opts.StateDir, e)
	belongs(serviceUID, filepath.Join(m.opts.StateDir, "enrollment.json"))
	if err := Install(t.Context(), m.opts, m.runner); err == nil || strings.Contains(err.Error(), "\x1b") {
		t.Errorf("Install = %q", err)
	}
}

// What an install to root reads, or gives as it is, is the service user's alone to
// have written: a file that others may write is refused before anything is stopped.
func TestWhatOthersMayWriteIsNotRead(t *testing.T) {
	for _, name := range []string{"node.json", "claims.json", "enrollment.json", ".watch.lock"} {
		m := changes(t)
		at := filepath.Join(m.opts.StateDir, name)
		if name != "node.json" {
			must(t, os.WriteFile(at, []byte("{}"), 0o600))
			belongs(serviceUID, at)
		}
		if name == "enrollment.json" { // It is read where there is no identity.
			must(t, os.Remove(filepath.Join(m.opts.StateDir, "node.json")))
			m.opts.AllowUnenrolled = true
		}
		must(t, os.Chmod(at, 0o666))
		err := Install(t.Context(), m.opts, m.runner)
		if !errors.Is(err, ErrUntrustedDirectory) || len(m.runner.calls) != 0 {
			t.Errorf("%s: Install = %v, and ran %q", name, err, m.runner.argv())
			continue
		}
		says(t, err, at+": it is -rw-rw-rw-, writable by accounts other than root")
		m.asItWas(t)
	}
}

// How the node ran is root's to say where root's daemon wrote it, in a directory of
// root's: one file there that is the service user's does not make it a node that has
// run in userspace mode, which would not start again without the overlay's filter.
func TestHowRootsDaemonRanIsKept(t *testing.T) {
	for name, c := range map[string]struct {
		theirs []string // besides the one file
		ran    bool
	}{
		"root's record in root's directory":     {nil, true},
		"the service user's record":             {[]string{"mode.json"}, false},
		"root's record in the user's directory": {[]string{"."}, false},
		// As an install that was ended leaves it.
		"root's record beside the user's identity": {[]string{"node.json"}, false},
	} {
		for _, filter := range []bool{true, false} {
			m := changes(t)
			s := &state.Store{Dir: m.opts.StateDir}
			must(t, s.SaveMode(state.Mode{Interface: "6net0", NodeID: m.node.NodeID, At: now}))
			belongs(0, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
			m.rootsUnit(t)
			must(t, os.WriteFile(filepath.Join(m.opts.StateDir, "net-check.json"), []byte("{}"), 0o600))
			for _, theirs := range append(c.theirs, "net-check.json") {
				belongs(serviceUID, filepath.Join(m.opts.StateDir, theirs))
			}
			if !filter {
				m.opts.CheckIngress = func(string) error { return errors.New("operation not permitted") }
			}
			err := Install(t.Context(), m.opts, m.runner)
			if !filter && !c.ran {
				if !errors.Is(err, ErrNoIngressFilter) {
					t.Errorf("%s: with no filter Install = %v, want ErrNoIngressFilter", name, err)
				}
				continue
			}
			if err != nil {
				t.Errorf("%s, a filter %t: Install = %v", name, filter, err)
				continue
			}
			if ran, evidence := s.RanOnInterface(); ran != c.ran || ran && evidence != "it last came up on 6net0, on 2026-09-06T11:00:00Z" {
				t.Errorf("%s, a filter %t: RanOnInterface = %t, %s", name, filter, ran, evidence)
			}
		}
	}
}

// Whether a node has joined is read in the state directory itself, be it root's or
// one that root takes over. An install without IPv6 goes ahead for an identity there,
// and is refused as a first join where there is none. In a directory that is taken
// over, another name of the identity's file is no reason against it. What comes by
// the identity's name after the directory was looked at is not followed and not
// waited on. An identity that is there and cannot be read is itself the reason.
func TestWhetherANodeHasJoinedIsReadInPlace(t *testing.T) {
	link := func(path, other string) error { return errors.Join(os.Rename(path, other), os.Symlink(other, path)) }
	pipe := func(path, other string) error {
		return errors.Join(os.Rename(path, other), unix.Mkfifo(path, 0o600))
	}
	text := func(path, other string) error {
		return errors.Join(os.Rename(path, other), os.WriteFile(path, []byte("{"), 0o600))
	}
	for name, c := range map[string]struct {
		roots  bool                           // the directory is root's already
		has    func(path, other string) error // what there is from the start, besides the identity
		comes  func(path, other string) error // what comes once the directory was looked at
		joined bool
		unread bool
	}{
		"its identity":                   {joined: true},
		"its identity, with two names":   {has: os.Link, joined: true},
		"no identity":                    {has: os.Rename},
		"a link that comes late":         {comes: link, unread: true},
		"a pipe that comes late":         {comes: pipe, unread: true},
		"its identity, root's":           {roots: true, joined: true},
		"no identity, root's":            {roots: true, has: os.Rename},
		"a link that comes late, root's": {roots: true, comes: link, unread: true},
		"a pipe that comes late, root's": {roots: true, comes: pipe, unread: true},
		"not an identity, root's":        {roots: true, has: text, unread: true},
	} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			if c.roots {
				belongs(0, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
				m.rootsUnit(t)
				m.had, m.from = read(t, m.unit), 0
			}
			path, other := filepath.Join(m.opts.StateDir, "node.json"), filepath.Join(filepath.Dir(m.opts.StateDir), "another.json")
			if c.has != nil {
				must(t, c.has(path, other))
			}
			m.opts.CheckIPv6 = func() error {
				if c.comes != nil {
					if err := c.comes(path, other); err != nil {
						t.Error(err)
					}
					belongs(m.from, path)
				}
				return errors.New("disable_ipv6 is set")
			}
			answered := make(chan error, 1)
			go func() { answered <- Install(t.Context(), m.opts, m.runner) }()
			var err error
			select {
			case err = <-answered:
			case <-time.After(30 * time.Second):
				t.Fatal("Install did not answer: it waits on what is there")
			}
			if c.joined {
				if err != nil {
					t.Fatalf("Install = %v, want the node installed", err)
				}
				m.finished(t)
				if node, err := (&state.Store{Dir: m.opts.StateDir}).LoadNode(); err != nil || node != m.node {
					t.Errorf("the node is %v, %v, want %v", node, err, m.node)
				}
				return
			}
			if code, _ := exitcodes.Of(err); errors.Is(err, ErrNoIPv6) == c.unread || code != exitcodes.Usage {
				t.Errorf("Install = %v (exit %d), want ErrNoIPv6 for the reason: %t, and a usage error", err, code, !c.unread)
			}
			if c.unread && (!strings.Contains(err.Error(), "the identity in "+m.opts.StateDir+" cannot be read") || !strings.Contains(err.Error(), "Nothing was installed and the head was not asked")) {
				t.Errorf("the refusal does not say that the identity cannot be read, and what was not done: %v", err)
			}
			m.asItWas(t)
			m.ran(t)
		})
	}
}
