package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/sixnet"
	"github.com/sho/6net/client/sixnet/supervise"
)

// An install that would replace the identity the machine holds is refused by
// the library, which says what it was not told to do. `6net install` cannot
// be told: it has no flag for it. So it says what its user can do, with
// commands this binary has, and does not send them to a flag.
func TestInstallSaysWhatA6netUserCanDoAboutAnIdentityInTheWay(t *testing.T) {
	refusal := &supervise.WouldReplaceError{
		StateDir:  "/var/lib/6net",
		NodeID:    "node_01",
		Offered:   "/var/lib/6net",
		ExpiresAt: "2026-09-06T12:00:00Z",
	}
	// As Service.Install hands it back, and wrapped once more for good measure.
	err := installSays(fmt.Errorf("install: %w", refusal))
	if err == nil {
		t.Fatal("installSays swallowed the refusal")
	}
	said := err.Error()
	for _, want := range []string{
		"/var/lib/6net", "node_01", "nothing was changed",
		"`sudo 6net leave`", "`6net logout`", "`sudo 6net install`",
		"2026-09-06T12:00:00Z",
	} {
		if !strings.Contains(said, want) {
			t.Errorf("the refusal does not say %q:\n%s", want, said)
		}
	}
	// Neither the flag, nor the library's own sentence beside this one.
	for _, not := range []string{"--replace", "supervise:", "told to replace"} {
		if strings.Contains(said, not) {
			t.Errorf("the refusal says %q, which is not this command's to say:\n%s", not, said)
		}
	}
	// It is still the refusal it was, for a caller that asks, and it has no
	// exit code of its own: nothing a restart or a retry mends.
	var would *supervise.WouldReplaceError
	if !errors.As(err, &would) || would != refusal {
		t.Errorf("the refusal is no longer a *supervise.WouldReplaceError: %T", err)
	}
	if code, coded := exitcodes.Of(err); coded {
		t.Errorf("the refusal carries exit code %d, want none", code)
	}

	// An enrollment that does not say when it runs out is still waited out.
	undated := *refusal
	undated.ExpiresAt = ""
	if said := installSays(&undated).Error(); !strings.Contains(said, "once that enrollment has run out") || strings.Contains(said, "after ,") {
		t.Errorf("with no expiry to name, the refusal says:\n%s", said)
	}

	// One made after the daemon was stopped is said as the library says it,
	// with what became of the service.
	late := *refusal
	late.Late = true
	wrapped := fmt.Errorf("%w. The service was started again", &late)
	if err := installSays(wrapped); err != wrapped {
		t.Errorf("installSays reworded a refusal made after the daemon was stopped: %v", err)
	}
}

// Where the daemon's record says the enrollment beside the identity is the
// one the identity was claimed with, there is nothing to wait for: the copy
// is deleted, and the install keeps the device. `6net install` says that
// with what its user has, and says no more than the record does of a claim
// whose answer was lost.
func TestInstallSaysWhatA6netUserCanDoAboutAUsedEnrollment(t *testing.T) {
	refusal := &supervise.UsedEnrollmentError{
		StateDir: "/var/lib/6net", NodeID: "node_01", EnrollmentID: "enr_01",
		Offered: "/var/lib/6net", Copy: "/var/lib/6net/enrollment.json",
	}
	err := installSays(fmt.Errorf("install: %w", refusal))
	if err == nil {
		t.Fatal("installSays swallowed the refusal")
	}
	said := err.Error()
	for _, want := range []string{
		"/var/lib/6net holds the identity of this device, node node_01", "(enr_01)", "which is used up", "nothing was changed",
		"delete /var/lib/6net/enrollment.json and run `sudo 6net install` again",
		"`sudo 6net leave`", "`6net logout`",
	} {
		if !strings.Contains(said, want) {
			t.Errorf("the refusal does not say %q:\n%s", want, said)
		}
	}
	for _, not := range []string{"--replace", "supervise:", "told to replace", "has run out", "may be", "mint"} {
		if strings.Contains(said, not) {
			t.Errorf("the refusal says %q, which is not this command's to say:\n%s", not, said)
		}
	}
	var used *supervise.UsedEnrollmentError
	if !errors.As(err, &used) || used != refusal {
		t.Errorf("the refusal is no longer a *supervise.UsedEnrollmentError: %T", err)
	}
	if code, coded := exitcodes.Of(err); coded {
		t.Errorf("the refusal carries exit code %d, want none", code)
	}

	unsure := *refusal
	unsure.Uncertain = true
	said = installSays(&unsure).Error()
	if !strings.Contains(said, "may have been presented for that identity, and may be used up: whether the control plane took it was not recorded") || strings.Contains(said, "which is used up") {
		t.Errorf("of a claim whose answer was lost, the refusal says:\n%s", said)
	}

	// What the refusal prints of the node and the enrollment was read from
	// the daemon's directory.
	hostile := *refusal
	hostile.NodeID, hostile.EnrollmentID = "node\x1b[2J", "enr\x1b]0;x\a"
	if said := installSays(&hostile).Error(); strings.ContainsAny(said, "\x1b\a") {
		t.Errorf("the refusal carries the terminal's controls: %q", said)
	}

	// One made after the daemon was stopped is said as the library says it,
	// with what became of the service.
	late := *refusal
	late.Late = true
	wrapped := fmt.Errorf("%w. The service was started again", &late)
	if err := installSays(wrapped); err != wrapped {
		t.Errorf("installSays reworded a refusal made after the daemon was stopped: %v", err)
	}

	// One from the environment is not this command's: it reads none there.
	env := *refusal
	env.Copy = ""
	if err := installSays(&env); err != error(&env) {
		t.Errorf("installSays reworded a refusal with no copy to delete: %v", err)
	}
}

// The same through the command as a person runs it: `6net install` on a
// machine whose install is refused that way prints this command's words and
// ends 1, and `6net install --replace` is a flag this command does not have,
// which is a usage error before anything is installed.
func TestTheInstallCommandNeverNamesAReplaceFlag(t *testing.T) {
	t.Setenv("SIXNET_STATE_DIR", t.TempDir())
	asked, was := 0, installService
	installService = func(_ context.Context, svc sixnet.Service, _ string) error {
		asked++
		return &supervise.WouldReplaceError{StateDir: svc.Product.StateDir, NodeID: "node_01", Offered: svc.Product.StateDir, ExpiresAt: "2026-09-06T12:00:00Z"}
	}
	defer func() { installService = was }()

	var out bytes.Buffer
	code := run(t.Context(), []string{"install"}, nil, &out, &out)
	said := out.String()
	if code != 1 || asked != 1 {
		t.Fatalf("`6net install` = exit %d after %d installs, want 1 after one:\n%s", code, asked, said)
	}
	for _, want := range []string{"6net: ", "node_01", "`sudo 6net leave`", "`6net logout`", "nothing was changed"} {
		if !strings.Contains(said, want) {
			t.Errorf("`6net install` does not say %q:\n%s", want, said)
		}
	}
	if strings.Contains(said, "--replace") || strings.Contains(said, "supervise:") {
		t.Errorf("`6net install` names a flag it does not have, or says the library's sentence:\n%s", said)
	}

	out.Reset()
	code = run(t.Context(), []string{"install", "--replace"}, nil, &out, &out)
	if code != exitcodes.Usage || asked != 1 {
		t.Fatalf("`6net install --replace` = exit %d after %d installs, want the usage code and nothing installed:\n%s", code, asked-1, out.String())
	}
}

// runsNothing is a supervisor that no command is to reach.
type runsNothing struct{ t *testing.T }

func (r runsNothing) Run(_ context.Context, name string, args ...string) error {
	r.t.Errorf("a refused install ran %s %v", name, args)
	return errors.New("nothing is run here")
}

// The library refuses a binary another account could replace, and names the one
// way round it that every program has. `6net install` has a second, `6net
// join`, and says so after the library's own words. It is the same refusal
// still, with the same exit code.
func TestInstallOnABinaryRootDoesNotOwnNamesJoinToo(t *testing.T) {
	binary := filepath.Join(t.TempDir(), "6net")
	if err := os.WriteFile(binary, []byte("a person's"), 0o777); err != nil {
		t.Fatal(err)
	}
	refusal := supervise.Install(t.Context(), supervise.Options{
		GOOS: "darwin", Root: t.TempDir(), StateDir: filepath.Join(t.TempDir(), "state"), LogDir: filepath.Join(t.TempDir(), "log"),
		BinaryPath: binary, Interface: true, Euid: func() int { return 0 }, Out: io.Discard,
	}, runsNothing{t})
	if !errors.Is(refusal, supervise.ErrUntrustedBinary) {
		t.Fatalf("Install = %v, want ErrUntrustedBinary", refusal)
	}
	err := installSays(refusal)
	if want := refusal.Error() + ", or use `6net join` instead"; err.Error() != want {
		t.Errorf("installSays = %q, want %q", err, want)
	}
	if !strings.HasSuffix(err.Error(), "pass --place-binary /usr/local/bin/6net to have it run a copy root owns, or use `6net join` instead") {
		t.Errorf("installSays = %q, want both ways round it", err)
	}
	if !errors.Is(err, supervise.ErrUntrustedBinary) {
		t.Errorf("installSays = %v, which is no longer the refusal it was", err)
	}
	was, had := exitcodes.Of(refusal)
	if code, coded := exitcodes.Of(err); code != was || coded != had {
		t.Errorf("the exit code is %d (%t), want %d (%t)", code, coded, was, had)
	}
}

// An install whose daemon is kept out of its state directory is done. It is said as
// the library says it, with an exit code of its own, also beside what else went wrong.
func TestInstallWhoseDaemonIsKeptOutEndsWithACodeOfItsOwn(t *testing.T) {
	kept := &supervise.KeptOutError{Label: "io.6net.connector", StateDir: "/var/lib/6net", Holders: []supervise.KeptOutHolder{{PID: 4321, UID: 998, Command: "other"}}}
	for _, answered := range []error{kept, fmt.Errorf("install: %w", kept), errors.Join(kept, exitcodes.Wrap(exitcodes.Temporary, errors.New("the copy")))} {
		was := installService
		t.Cleanup(func() { installService = was })
		asked := 0
		installService = func(context.Context, sixnet.Service, string) error { asked++; return answered }
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"install"}, strings.NewReader(""), &out, &stderr, sixnet.Service.CheckOwner, accountDeps{})
		if code != 6 || asked != 1 || stderr.String() != "6net: "+answered.Error()+"\n" || out.Len() != 0 {
			t.Errorf("exit %d after %d installs, and it said\n%s%s", code, asked, &out, &stderr)
		}
	}
}

// Whatever else an install ends with is this command's as it is: the same
// error, the same exit code, and no error where there was none.
func TestInstallSaysEverythingElseAsItWas(t *testing.T) {
	if err := installSays(nil); err != nil {
		t.Fatalf("installSays(nil) = %v", err)
	}
	plain := errors.New("install requires root")
	if err := installSays(plain); err != plain {
		t.Fatalf("installSays reworded %v as %v", plain, err)
	}
	busy := exitcodes.Wrap(exitcodes.Temporary, errors.New("held"))
	if err := installSays(busy); err != busy {
		t.Fatalf("installSays reworded %v as %v", busy, err)
	}
}

// No sentence this client can say names `--replace`. Nothing built from this
// module has such a flag: an install replaces an identity only for a program
// that calls supervise.Install with Options.ReplaceIdentity, and that program
// words its own advice. So no string in the module's own code, outside its
// tests, holds the flag's spelling, which is every word either binary can
// print that this repository wrote.
//
// It reads the sources, and is skipped where a test binary is run without
// them.
func TestNothingTheClientSaysNamesAReplaceFlag(t *testing.T) {
	root := filepath.Join("..", "..")
	if _, err := os.Stat(filepath.Join(root, "go.mod")); err != nil {
		t.Skipf("the client's sources are not beside this test: %v", err)
	}
	files := 0
	fset := token.NewFileSet()
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() || !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
			return nil
		}
		parsed, err := parser.ParseFile(fset, path, nil, parser.SkipObjectResolution)
		if err != nil {
			return err
		}
		files++
		ast.Inspect(parsed, func(n ast.Node) bool {
			lit, ok := n.(*ast.BasicLit)
			if !ok || lit.Kind != token.STRING {
				return true
			}
			text, err := strconv.Unquote(lit.Value)
			if err != nil {
				text = lit.Value
			}
			if strings.Contains(text, "--replace") {
				t.Errorf("%s names --replace in a string: %q", fset.Position(lit.Pos()), text)
			}
			return true
		})
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	// The usage text, at least, was among what was read.
	if files < 50 {
		t.Fatalf("read %d source files under %s, which is not the client", files, root)
	}
	if strings.Contains(usage, "--replace") || !strings.Contains(usage, "6net install [--place-binary") {
		t.Fatalf("the usage text names --replace, or is not the usage text:\n%s", usage)
	}
}

// An install whose own copy was not confirmed says so in the library's words,
// which are this command's too, and ends with status 1: it has no status of
// its own.
func TestInstallSaysThatItsCopyWasNotConfirmed(t *testing.T) {
	refusal := fmt.Errorf("supervise: %w; nothing was placed", supervise.ErrUnconfirmed)
	err := installSays(refusal)
	if !errors.Is(err, supervise.ErrUnconfirmed) || !strings.Contains(err.Error(), "the copy made of this program could not be confirmed as the build that is running; nothing was placed") {
		t.Errorf("installSays = %v", err)
	}
	if code, coded := exitcodes.Of(err); coded {
		t.Errorf("the refusal carries exit code %d, want none", code)
	}
}

// installs stands in for the library's install: it answers as the library does for
// a device the service user has kept, whose control server is head, and keeps what
// it was told to expect, each time.
func installs(t *testing.T, refused supervise.UnconfirmedHeadError) *[]string {
	t.Helper()
	var told []string
	was := installService
	t.Cleanup(func() { installService = was })
	installService = func(_ context.Context, svc sixnet.Service, place string) error {
		told = append(told, svc.ExpectHeadURL)
		if place != "/usr/local/bin/6net" || svc.Product.StateDir != "/var/lib/other" {
			t.Errorf("the install was given %q and %q", place, svc.Product.StateDir)
		}
		if svc.ExpectHeadURL == refused.HeadURL {
			return nil
		}
		refusal := refused
		refusal.Expected = svc.ExpectHeadURL
		return fmt.Errorf("install: %w", &refusal)
	}
	return &told
}

// A device that the service user has kept names its own control server. At a
// terminal the person is shown it and asked, and the install that follows is told
// to expect that one and no other. Anything but a yes changes nothing.
func TestInstallAsksWhichControlServerADeviceIsToUse(t *testing.T) {
	refused := supervise.UnconfirmedHeadError{StateDir: "/var/lib/other", NodeID: "node_01", HeadURL: "https://head.example"}
	const asks = "The device in /var/lib/other, node node_01, has been kept by the 6net account until now.\n" +
		"  control server  https://head.example\n" +
		"Your admin can confirm the address. It is also the `head` line of `sudo 6net status` on another device of the same network.\n" +
		"Run this device as root on that control server? [y/N] "
	args := []string{"install", "--state-dir", "/var/lib/other", "--place-binary", "/usr/local/bin/6net"}
	deps := accountDeps{IsTerminal: func(io.Reader) bool { return true }}
	for answer, want := range map[string]struct {
		code  int
		times int
		ends  string
	}{
		"y\n":   {0, 2, ""},
		"YES\n": {0, 2, ""},
		"n\n":   {1, 1, "6net: declined, and nothing was changed\n"},
		"\n":    {1, 1, "6net: declined, and nothing was changed\n"},
		"":      {1, 1, "6net: declined, and nothing was changed\n"},
	} {
		told := installs(t, refused)
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), args, strings.NewReader(answer), &out, &stderr, sixnet.Service.CheckOwner, deps)
		if code != want.code || stderr.String() != asks+want.ends || out.Len() != 0 {
			t.Errorf("%q: exit %d, and it said\n%s%s\nwant exit %d and\n%s%s", answer, code, &out, &stderr, want.code, asks, want.ends)
		}
		if got := strings.Join(*told, ", "); len(*told) != want.times || want.times == 2 && got != ", https://head.example" {
			t.Errorf("%q: the installs were told to expect %q", answer, *told)
		}
	}

	// An enrollment is asked about too, and what another account wrote is made fit
	// to print.
	refused.NodeID, refused.HeadURL = "", "https://head.example/\x1b[2J"
	installs(t, refused)
	var stderr bytes.Buffer
	runWithDeps(t.Context(), args, strings.NewReader("n\n"), io.Discard, &stderr, sixnet.Service.CheckOwner, deps)
	if said := stderr.String(); !strings.HasPrefix(said, "The enrollment in /var/lib/other has been kept by the 6net account until now.\n  control server  https://head.example/") ||
		strings.Contains(said, "\x1b") {
		t.Errorf("it said\n%q", said)
	}
}

// Off a terminal nobody is asked: the address is given with --expect-head, and
// without it, or with another, the install is refused as a usage error.
func TestInstallIsToldWhichControlServerToExpect(t *testing.T) {
	refused := supervise.UnconfirmedHeadError{StateDir: "/var/lib/other", NodeID: "node_01", HeadURL: "https://head.example"}
	args := []string{"install", "--state-dir", "/var/lib/other", "--place-binary", "/usr/local/bin/6net"}
	for name, c := range map[string]struct {
		with     []string
		terminal bool
		code     int
		says     string
	}{
		"no terminal":                {code: exitcodes.Usage, says: "run `sudo 6net install` again with --expect-head and that address"},
		"the address":                {with: []string{"--expect-head", "https://head.example"}},
		"another address":            {with: []string{"--expect-head", "https://other.example"}, code: exitcodes.Usage, says: "this install was told to expect https://other.example"},
		"another, and at a terminal": {with: []string{"--expect-head", "https://other.example"}, terminal: true, code: exitcodes.Usage, says: "this install was told to expect https://other.example"},
	} {
		told := installs(t, refused)
		var stderr bytes.Buffer
		code := runWithDeps(t.Context(), append(slices.Clone(args), c.with...), strings.NewReader("y\n"), io.Discard, &stderr, sixnet.Service.CheckOwner,
			accountDeps{IsTerminal: func(io.Reader) bool { return c.terminal }})
		if code != c.code || !strings.Contains(stderr.String(), c.says) || strings.Contains(stderr.String(), "[y/N]") || len(*told) != 1 {
			t.Errorf("%s: exit %d after %d installs, and it said\n%s", name, code, len(*told), &stderr)
		}
	}

	// One made with the daemon stopped is said as the library says it, with what
	// became of the service, and is not asked about.
	refused.Late = true
	installs(t, refused)
	var stderr bytes.Buffer
	code := runWithDeps(t.Context(), args, strings.NewReader("y\n"), io.Discard, &stderr, sixnet.Service.CheckOwner, accountDeps{IsTerminal: func(io.Reader) bool { return true }})
	if code != 1 || strings.Contains(stderr.String(), "[y/N]") || !strings.Contains(stderr.String(), "install: supervise:") {
		t.Errorf("a late one: exit %d, and it said\n%s", code, &stderr)
	}
}
