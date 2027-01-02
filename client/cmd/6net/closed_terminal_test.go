package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/accountscli"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/sixnet"
	"github.com/sho/6net/client/sixnet/supervise"
	"golang.org/x/sys/unix"
)

// mute is a terminal, or a pipe, that nothing arrives on.
type mute struct {
	asked chan struct{}
	once  *sync.Once
	over  <-chan struct{}
}

func (s mute) Read([]byte) (int, error) {
	s.once.Do(func() { close(s.asked) })
	<-s.over
	return 0, io.EOF
}
func (mute) Write(p []byte) (int, error) { return len(p), nil }
func (mute) Close() error                { return nil }

// A command that waits for an answer, or for a token or an enrolment on its
// standard input, ends when it is called off, with nothing agreed to.
func TestNothingACommandReadsOutlivesIt(t *testing.T) {
	enrolment := func(t *testing.T) string { return enrollmentFile(t) }
	for name, tc := range map[string]struct {
		args func(t *testing.T, origin string) []string
		// stdin is what is on standard input, where that is not what is waited on.
		stdin func(t *testing.T) string
		says  string
		// asked is what the accounts service was asked for.
		asked string
	}{
		"leave": {says: "nothing was removed",
			args: func(*testing.T, string) []string { return []string{"leave"} }},
		"a join, asked on standard input": {says: "was not added",
			args: func(t *testing.T, _ string) []string {
				return []string{"join", "--origin", "https://control.example", enrolment(t)}
			}},
		"a join, asked on the terminal it was typed at": {says: "was not added",
			stdin: func(t *testing.T) string {
				raw, err := os.ReadFile(enrolment(t))
				mustDo(t, err)
				return string(raw)
			},
			args: func(*testing.T, string) []string {
				return []string{"join", "--origin", "https://control.example", "-"}
			}},
		"the enrolment of a join": {says: "cannot read enrollment",
			args: func(*testing.T, string) []string {
				return []string{"join", "--yes", "--origin", "https://control.example", "-"}
			}},
		"accept": {says: "failed to read invite link or token",
			args: func(_ *testing.T, origin string) []string { return []string{"accept", "--accounts-origin", origin} }},
		"link accept": {says: "failed to read link token",
			args: func(_ *testing.T, origin string) []string {
				return []string{"link", "accept", "--org", "acme", "--accounts-origin", origin}
			}},
		"policy set": {says: "context canceled",
			args: func(_ *testing.T, origin string) []string {
				return []string{"policy", "set", "--org", "acme", "--accounts-origin", origin, "-"}
			}},
	} {
		t.Run(name, func(t *testing.T) {
			seen := &events{}
			server := (&account{seen: seen, removes: joinedNode}).server(t)
			dir, store, was := onSixnet(t)
			addClaim(t, store, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"})
			mustDo(t, (&accountscli.AuthStore{Dir: dir}).Save(accountscli.Credentials{Origin: server.URL, Token: "6nc_token", NodeID: joinedNode}))

			spy := &attachSpy{}
			code, says := calledOffWhileItReads(t, tc.stdin, loginDeps(t, spy, false), withStateDir(tc.args(t, server.URL), dir))
			if code == 0 || !strings.Contains(says, tc.says) {
				t.Errorf("exit %d, want a failure that says %q: %s", code, tc.says, says)
			}
			if spy.count() != 0 || seen.all() != "" {
				t.Errorf("%d attach(es), and the account was asked %q", spy.count(), seen.all())
			}
			untouched(t, store, was)
		})
	}

	t.Run("the enrolment of a first join", func(t *testing.T) {
		dir := filepath.Join(t.TempDir(), "6net")
		code, says := calledOffWhileItReads(t, nil, accountDeps{},
			[]string{"join", "--userspace", "--origin", "https://control.example", "--state-dir", dir, "-"})
		if _, err := os.Lstat(dir); code == 0 || !errors.Is(err, os.ErrNotExist) {
			t.Errorf("exit %d, and the state directory: %v: %s", code, err, says)
		}
	})

	// The new login is nobody's then, and is ended although the command has been
	// called off.
	t.Run("login", func(t *testing.T) {
		a := newAccounts(t)
		dir, store, was := onSixnet(t)
		spy := &attachSpy{}
		code, says := calledOffWhileItReads(t, nil, loginDeps(t, spy, true),
			[]string{"login", "--no-browser", "--state-dir", dir, "--accounts-origin", a.URL})
		if code == 0 || !strings.Contains(says, "was not added to") || !strings.Contains(says, "the new login was ended") {
			t.Errorf("exit %d: %s", code, says)
		}
		if !a.called("DELETE /cli/v1/token") || spy.asked() != 0 {
			t.Errorf("the account was asked %v, and there were %d attach(es)", a.calls, spy.asked())
		}
		untouched(t, store, was)
	})

	// The install that was refused is not run again.
	t.Run("install", func(t *testing.T) {
		told := installs(t, supervise.UnconfirmedHeadError{StateDir: "/var/lib/other", NodeID: "node_01", HeadURL: "https://head.example"})
		code, says := calledOffWhileItReads(t, nil, accountDeps{}, []string{"install", "--state-dir", "/var/lib/other", "--place-binary", "/usr/local/bin/6net"})
		if code != 1 || !strings.HasSuffix(says, "[y/N] 6net: declined, and nothing was changed\n") || len(*told) != 1 {
			t.Errorf("exit %d after %d installs: %s", code, len(*told), says)
		}
	})
}

// withStateDir gives a command its state directory, before what it reads.
func withStateDir(args []string, dir string) []string {
	last := len(args) - 1
	if last == 0 || args[last-1] == "--accounts-origin" {
		return append(args, "--state-dir", dir)
	}
	return append(append(append([]string{}, args[:last]...), "--state-dir", dir), args[last])
}

// What was typed on a terminal before it was gone is not taken for all that was
// to be typed. Ctrl-D on one that is there is.
func TestWhatWasTypedOnATerminalThatIsGoneIsNotAnAnswer(t *testing.T) {
	for name, is := range map[string]struct{ gone, named bool }{
		"gone": {gone: true}, "there": {}, "gone, and given by name": {gone: true, named: true}, "there, and given by name": {named: true},
	} {
		t.Run(name, func(t *testing.T) {
			gone, named := is.gone, is.named
			window, program := openTerminal(t)
			defer program.Close()
			_, err := window.WriteString("half of it\n")
			mustDo(t, err)
			in := until(t.Context(), program)
			if named {
				in = until(t.Context(), &namedReader{path: program.Name()})
			}
			line := make([]byte, 64)
			if n, err := in.Read(line); err != nil || string(line[:n]) != "half of it\n" {
				t.Fatalf("read %q, %v", line[:n], err)
			}
			if gone {
				mustDo(t, window.Close())
			} else {
				_, err := window.WriteString("\x04")
				mustDo(t, err)
			}
			if _, err := in.Read(line); err == nil || (err == io.EOF) == gone {
				t.Errorf("the read after it: %v", err)
			}
		})
	}
}

// A terminal that is given by name does not become the terminal of a program that
// leads a session and has none: the read says that it is gone, and the program goes on.
func TestATerminalGivenByNameIsNotTheProgramsOwn(t *testing.T) {
	program := exec.Command(os.Args[0], "-test.run=^TestWhatWasTypedOnATerminalThatIsGoneIsNotAnAnswer$", "-test.v", "-test.timeout=30s")
	program.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	out := &said{}
	program.Stdout, program.Stderr = out, out
	mustDo(t, startToldOfHangups(program))
	if err := program.Wait(); err != nil || !strings.Contains(out.String(), "--- PASS: TestWhatWasTypedOnATerminalThatIsGoneIsNotAnAnswer") {
		t.Errorf("in a session of its own: %v\n%s", err, out)
	}
}

// justCalledOff is a command called off at the moment a read of its ends, which
// saw the read first.
type justCalledOff struct{ context.Context }

func (justCalledOff) Err() error { return context.Canceled }

// It does not go on with what was read then: Ctrl-C ends the program that was
// writing to it as well, wherever that had got to.
func TestWhatIsReadAsACommandIsCalledOffIsNotUsed(t *testing.T) {
	n, err := until(justCalledOff{t.Context()}, strings.NewReader("half")).Read(make([]byte, 8))
	if n != 0 || !errors.Is(err, context.Canceled) {
		t.Fatalf("read %d, %v", n, err)
	}
}

// What calls a command off in a terminal ends the program that pipes to it too,
// and the end of the pipe may be seen first.
func TestAPipeThatEndsAsTheCommandIsCalledOffIsNotItsInput(t *testing.T) {
	r, w, err := os.Pipe()
	mustDo(t, err)
	defer r.Close()
	_, err = w.WriteString("half")
	mustDo(t, err)
	ctx, callOff := context.WithCancel(t.Context())
	defer callOff()
	mustDo(t, w.Close())
	time.AfterFunc(settles/10, callOff)
	if got, err := io.ReadAll(until(ctx, r)); !errors.Is(err, context.Canceled) {
		t.Fatalf("read %q, %v, as if it were all there was", got, err)
	}
}

// A pipe whose writer has finished is not a terminal that is gone: what came by
// it is all of it.
func TestAPipeWhoseWriterHasFinishedIsReadToItsEnd(t *testing.T) {
	r, w, err := os.Pipe()
	mustDo(t, err)
	defer r.Close()
	_, err = w.WriteString("all of it")
	mustDo(t, err)
	mustDo(t, w.Close())
	if got, err := io.ReadAll(until(t.Context(), r)); err != nil || string(got) != "all of it" {
		t.Fatalf("read %q, %v", got, err)
	}
}

// deadlines is the accounts service as login asks it, and how long each request
// to end a login was given.
type deadlines struct{ ends chan time.Duration }

func (d deadlines) RoundTrip(r *http.Request) (*http.Response, error) {
	if r.Method == http.MethodDelete {
		at, limited := r.Context().Deadline()
		if !limited {
			at = time.Now().Add(time.Hour)
		}
		d.ends <- time.Until(at)
	}
	return http.DefaultTransport.RoundTrip(r)
}

// A "y" that was given without Enter (Ctrl-D sends one on) is not an answer when
// the command is then called off.
func TestAnAnswerThatWasNotEnteredIsNone(t *testing.T) {
	over := make(chan struct{})
	t.Cleanup(func() { close(over) })
	waits := mute{asked: make(chan struct{}), once: new(sync.Once), over: over}
	ctx, callOff := context.WithCancel(t.Context())
	defer callOff()
	go func() { <-waits.asked; callOff() }()
	deps := accountDeps{IsTerminal: func(io.Reader) bool { return true }}
	if err := deps.consent(ctx, io.MultiReader(strings.NewReader("y"), waits), io.Discard, false, "?"); !errors.Is(err, errDeclined) {
		t.Fatalf("consent = %v", err)
	}
}

// An account that does not answer does not hold a command that was called off.
func TestACalledOffLoginDoesNotWaitLongForTheAccount(t *testing.T) {
	a := newAccounts(t)
	dir, _, _ := onSixnet(t)
	deps := loginDeps(t, &attachSpy{}, true)
	ends := make(chan time.Duration, 1)
	deps.HTTPClient = &http.Client{Transport: deadlines{ends}}
	calledOffWhileItReads(t, nil, deps, []string{"login", "--no-browser", "--state-dir", dir, "--accounts-origin", a.URL})
	select {
	case given := <-ends:
		if given > 10*time.Second {
			t.Errorf("the account was given %v to end the login", given)
		}
	default:
		t.Error("the account was not asked to end the login")
	}
}

// callsOffAt calls a command off at its first request for path: before it is sent,
// or as it is answered. What is asked after that has to be given a limit.
type callsOffAt struct {
	t        *testing.T
	path     string
	answered bool
	callOff  context.CancelFunc
	off      *atomic.Bool
	// sent is for a request that is on its way as the command is called off.
	sent bool
}

func (c callsOffAt) RoundTrip(r *http.Request) (*http.Response, error) {
	if c.off.Load() {
		// One that is asked for a caller that gave up is not sent.
		if err := r.Context().Err(); err != nil {
			return nil, err
		}
		if at, limited := r.Context().Deadline(); !limited || time.Until(at) > 10*time.Second-accountscli.PollSettles {
			c.t.Errorf("%s %s was asked after the command was called off, and may take until %v", r.Method, r.URL.Path, at)
		}
		return http.DefaultTransport.RoundTrip(r)
	}
	if r.URL.Path != c.path {
		return http.DefaultTransport.RoundTrip(r)
	}
	c.off.Store(true)
	if !c.answered {
		c.callOff()
		if c.sent && r.Context().Err() == nil {
			return http.DefaultTransport.RoundTrip(r)
		}
		return nil, r.Context().Err()
	}
	answer, err := http.DefaultTransport.RoundTrip(r)
	if err != nil {
		return nil, err
	}
	raw, err := io.ReadAll(answer.Body)
	answer.Body.Close()
	answer.Body = callsOffAtItsEnd{bytes.NewReader(raw), c.callOff}
	return answer, err
}

// callsOffAtItsEnd is an answer that has been read whole as the command is called
// off.
type callsOffAtItsEnd struct {
	io.Reader
	callOff context.CancelFunc
}

func (c callsOffAtItsEnd) Close() error { c.callOff(); return nil }

// A login that is called off after it was approved is ended, and the one that was
// saved stays. Where the account has this machine the approval ended the saved one,
// and the new one is saved.
func TestALoginCalledOffAfterItsApprovalLeavesALoginThatWorks(t *testing.T) {
	const me, token = "/cli/v1/me", "/oauth/token"
	for name, tc := range map[string]struct {
		at                    string
		answered, fresh, mute bool
		sent                  bool
		bound                 string
		none                  bool // with no login saved before
		saved, says           string
		ends                  bool
	}{
		"asked whose the machine is":               {at: me, saved: "6nc_before", says: "the new login was ended", ends: true},
		"told whose it is":                         {at: me, answered: true, saved: "6nc_before", says: "the new login was ended", ends: true},
		"asked, and the account has it":            {at: me, bound: joinedNode, saved: "6nc_tok", says: "Logged in as"},
		"told, and the account has it":             {at: me, answered: true, bound: joinedNode, saved: "6nc_tok", says: "Logged in as"},
		"the account does not end it":              {at: me, mute: true, saved: "6nc_before", says: "end it from the account's page", ends: true},
		"nor is there another":                     {at: me, mute: true, none: true, saved: "6nc_tok", says: "run `6net logout` to end it", ends: true},
		"as its approval is on its way":            {at: token, sent: true, saved: "6nc_before", says: "the new login was ended", ends: true},
		"and the account has the machine":          {at: token, sent: true, bound: joinedNode, saved: "6nc_tok", says: "Logged in as"},
		"on its way, and not on 6net":              {at: token, sent: true, fresh: true, saved: "6nc_before", says: "the new login was ended", ends: true},
		"on a machine that is not on 6net":         {at: token, answered: true, fresh: true, saved: "6nc_before", says: "the new login was ended", ends: true},
		"on one that is not, with no login before": {at: token, answered: true, fresh: true, none: true, says: "the new login was ended", ends: true},
	} {
		t.Run(name, func(t *testing.T) {
			a := newAccounts(t)
			a.bound, a.refuseEnd, a.fresh = tc.bound, tc.mute, tc.fresh
			dir := t.TempDir()
			if !tc.fresh {
				dir, _, _ = onSixnet(t)
			}
			store := &accountscli.AuthStore{Dir: dir}
			if !tc.none {
				mustDo(t, store.Save(accountscli.Credentials{Origin: a.URL, Token: "6nc_before", NodeID: tc.bound}))
			}
			ctx, callOff := context.WithCancel(t.Context())
			defer callOff()
			spy := &attachSpy{}
			deps := loginDeps(t, spy, true)
			deps.HTTPClient = &http.Client{Transport: callsOffAt{t, tc.at, tc.answered, callOff, new(atomic.Bool), tc.sent}}
			var out bytes.Buffer
			code := runWithDeps(ctx, []string{"login", "--no-browser", "--yes", "--state-dir", dir, "--accounts-origin", a.URL}, strings.NewReader(""), &out, &out,
				func(sixnet.Service) error { return nil }, deps)
			if (code == 0) != (tc.bound != "") || !strings.Contains(out.String(), tc.says) {
				t.Errorf("exit %d, want it to say %q: %s", code, tc.says, &out)
			}
			creds, err := store.Load()
			if creds.Token != tc.saved || (err != nil) != (tc.saved == "") {
				t.Errorf("the saved login is %q (%v), want %q", creds.Token, err, tc.saved)
			}
			if got := a.called("DELETE /cli/v1/token"); got != tc.ends {
				t.Errorf("the account was asked to end the new login: %t", got)
			}
			if spy.count() != 0 || a.called("POST /cli/v1/devices") {
				t.Error("the machine was added")
			}
		})
	}
}

// mutePart is callsOffAt for the first ask whose the machine is, and an account
// that answers no such ask after it.
type mutePart struct{ callsOffAt }

func (m mutePart) RoundTrip(r *http.Request) (*http.Response, error) {
	if m.off.Load() && r.URL.Path == m.path {
		return &http.Response{StatusCode: http.StatusServiceUnavailable, Header: http.Header{}, Body: http.NoBody, Request: r}, nil
	}
	return m.callsOffAt.RoundTrip(r)
}

// What a login that is called off cannot know it says, and it does not replace a
// saved login that its approval did not end, nor advise a logout that may remove
// the machine.
func TestALoginCalledOffSaysWhatItDoesNotKnow(t *testing.T) {
	const again = "run `6net login` again"
	for name, tc := range map[string]struct {
		origin          string // of the login saved before: empty for this account's
		none, mute, end bool
		saved, says     string
	}{
		"the saved one is another service's": {origin: "https://accounts.other.example", end: true, saved: "6nc_before", says: "the new login was ended"},
		"whose the machine is":               {mute: true, end: true, saved: "6nc_before", says: again},
		"and the new one is not ended":       {mute: true, saved: "6nc_before", says: again},
		"nor is there another":               {mute: true, none: true, saved: "6nc_tok", says: again},
	} {
		t.Run(name, func(t *testing.T) {
			a := newAccounts(t)
			a.bound, a.refuseEnd = joinedNode, !tc.end
			dir, _, _ := onSixnet(t)
			store := &accountscli.AuthStore{Dir: dir}
			if !tc.none {
				origin := tc.origin
				if origin == "" {
					origin = a.URL
				}
				mustDo(t, store.Save(accountscli.Credentials{Origin: origin, Token: "6nc_before", NodeID: joinedNode}))
			}
			ctx, callOff := context.WithCancel(t.Context())
			defer callOff()
			deps := loginDeps(t, &attachSpy{}, true)
			at := callsOffAt{t, "/cli/v1/me", false, callOff, new(atomic.Bool), false}
			deps.HTTPClient = &http.Client{Transport: at}
			if tc.mute {
				deps.HTTPClient.Transport = mutePart{at}
			}
			var out bytes.Buffer
			code := runWithDeps(ctx, []string{"login", "--no-browser", "--state-dir", dir, "--accounts-origin", a.URL}, strings.NewReader(""), &out, &out,
				func(sixnet.Service) error { return nil }, deps)
			if code == 0 || !strings.Contains(out.String(), tc.says) || strings.Contains(out.String(), "logout") {
				t.Errorf("exit %d, want it to say %q: %s", code, tc.says, &out)
			}
			if creds, err := store.Load(); err != nil || creds.Token != tc.saved {
				t.Errorf("the saved login is %q (%v), want %q", creds.Token, err, tc.saved)
			}
			if (a.ended != "") != tc.end {
				t.Errorf("the new login was ended: %q", a.ended)
			}
		})
	}
}

// unanswered calls a command off at its first poll, whose answer never comes.
type unanswered struct{ callOff context.CancelFunc }

func (u unanswered) RoundTrip(r *http.Request) (*http.Response, error) {
	if r.URL.Path != "/oauth/token" {
		return http.DefaultTransport.RoundTrip(r)
	}
	u.callOff()
	return nil, io.ErrUnexpectedEOF
}

// A poll that got no answer may have given a token, and ended the login saved here:
// the command says so. One that was not sent gave none, and there is nothing to say.
func TestALoginCalledOffSaysThatItsPollGotNoAnswer(t *testing.T) {
	for name, sent := range map[string]bool{"sent": true, "not sent": false} {
		t.Run(name, func(t *testing.T) {
			a := newAccounts(t)
			dir, _, _ := onSixnet(t)
			ctx, callOff := context.WithCancel(t.Context())
			defer callOff()
			deps := loginDeps(t, &attachSpy{}, true)
			deps.HTTPClient = &http.Client{Transport: unanswered{callOff}}
			if !sent {
				deps.Sleep = func(ctx context.Context, _ time.Duration) error { callOff(); return ctx.Err() }
			}
			var out bytes.Buffer
			code := runWithDeps(ctx, []string{"login", "--no-browser", "--state-dir", dir, "--accounts-origin", a.URL}, strings.NewReader(""), &out, &out,
				func(sixnet.Service) error { return nil }, deps)
			if code == 0 || strings.Contains(out.String(), "run `6net login` again") != sent {
				t.Errorf("exit %d, want it to say that it got no answer: %t: %s", code, sent, &out)
			}
		})
	}
}

// A pipe given by name that its writer has finished with is no terminal that is
// gone, though the kernel says of both that the other end is.
func TestAPolicyFromANamedPipeIsReadToItsEnd(t *testing.T) {
	pipe := filepath.Join(t.TempDir(), "policy")
	mustDo(t, syscall.Mkfifo(pipe, 0o600))
	go func() { _ = os.WriteFile(pipe, []byte("all of it"), 0o600) }()
	if got, err := readPolicySource(t.Context(), pipe, nil); err != nil || got != "all of it" {
		t.Fatalf("read %q, %v", got, err)
	}
}

// A policy may be given by the name of a pipe, as a shell's <(command) is. To
// wait for its writer, and then for what it writes, ends with the command too.
func TestAPolicyFromANamedPipeEndsWithTheCommand(t *testing.T) {
	for name, writer := range map[string]bool{"nobody has opened it to write": false, "nothing is written": true} {
		t.Run(name, func(t *testing.T) {
			pipe := filepath.Join(t.TempDir(), "policy")
			mustDo(t, unix.Mkfifo(pipe, 0o600))
			// Open at both ends, which waits for nobody; by the end of the test, so
			// that the read left behind ends.
			open := func() *os.File {
				f, err := os.OpenFile(pipe, os.O_RDWR, 0)
				mustDo(t, err)
				return f
			}
			if writer {
				defer open().Close()
			} else {
				defer func() { open().Close() }()
			}
			ctx, callOff := context.WithCancel(t.Context())
			defer callOff()
			ended := make(chan error, 1)
			go func() {
				_, err := readPolicySource(ctx, pipe, nil)
				ended <- err
			}()
			time.Sleep(50 * time.Millisecond)
			callOff()
			select {
			case err := <-ended:
				if !errors.Is(err, context.Canceled) {
					t.Errorf("it ended with %v", err)
				}
			case <-time.After(5 * time.Second):
				t.Error("still waiting 5 seconds after it was called off")
			}
		})
	}
}

// calledOffWhileItReads runs a command and calls it off once it reads what
// nothing arrives on: its standard input, or the terminal where stdin says what
// is on that.
func calledOffWhileItReads(t *testing.T, stdin func(*testing.T) string, deps accountDeps, args []string) (code int, says string) {
	t.Helper()
	over := make(chan struct{})
	t.Cleanup(func() { close(over) })
	waits := mute{asked: make(chan struct{}), once: new(sync.Once), over: over}
	deps.IsTerminal = func(r io.Reader) bool { return r == io.Reader(waits) }
	deps.OpenTTY = func() (io.ReadWriteCloser, error) { return nil, errors.New("no terminal") }
	in := io.Reader(waits)
	if stdin != nil {
		in = strings.NewReader(stdin(t))
		deps.OpenTTY = func() (io.ReadWriteCloser, error) { return waits, nil }
	}

	ctx, callOff := context.WithCancel(t.Context())
	defer callOff()
	var out bytes.Buffer
	ended := make(chan int, 1)
	go func() {
		ended <- runWithDeps(ctx, args, in, &out, &out, func(sixnet.Service) error { return nil }, deps)
	}()
	select {
	case <-waits.asked:
	case code := <-ended:
		t.Fatalf("ended with %d before it read anything: %s", code, &out)
	case <-time.After(20 * time.Second):
		t.Fatal("read nothing in 20 seconds")
	}
	callOff()
	select {
	case code := <-ended:
		return code, out.String()
	case <-time.After(20 * time.Second):
		t.Fatal("still reading 20 seconds after it was called off")
		return 0, ""
	}
}

// program is this test's own program as the command a person runs: main, with
// its signals, on a machine that has no service.
type program struct {
	*exec.Cmd
	says  *said
	ended chan struct{}
}

// said is what a program has printed so far.
type said struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *said) Write(p []byte) (int, error) { s.mu.Lock(); defer s.mu.Unlock(); return s.b.Write(p) }
func (s *said) String() string              { s.mu.Lock(); defer s.mu.Unlock(); return s.b.String() }

const (
	programArgs = "SIXNET_TEST_PROGRAM_ARGS"
	// daemonEnds is where a daemon says that it runs, and that it came to its
	// end: two files with this name and ".runs" or ".closed" after it.
	daemonEnds = "SIXNET_TEST_DAEMON_ENDS"
	// installAsks is the file that an install writes a line to, with the control
	// server it was told to expect. Told of none it is refused, so that it asks.
	installAsks = "SIXNET_TEST_INSTALL_ASKS"
	// signalAtEnd is the number of a signal that comes once the command has ended
	// and before the program has.
	signalAtEnd = "SIXNET_TEST_SIGNAL_AT_END"
)

// TestTheProgramItself is main, for startProgram. By itself it is nothing.
func TestTheProgramItself(t *testing.T) {
	args := os.Getenv(programArgs)
	if args == "" {
		t.Skip("run by the tests that need the program in a process of its own")
	}
	runClient = func(ctx context.Context, _ sixnet.Client) error {
		mark := os.Getenv(daemonEnds)
		if err := os.WriteFile(mark+".runs", nil, 0o600); err != nil {
			return err
		}
		<-ctx.Done()
		return os.WriteFile(mark+".closed", nil, 0o600)
	}
	if mark := os.Getenv(installAsks); mark != "" {
		installService = func(_ context.Context, svc sixnet.Service, _ string) error {
			f, err := os.OpenFile(mark, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
			if err != nil {
				return err
			}
			defer f.Close()
			if _, err := f.WriteString("expects " + svc.ExpectHeadURL + "\n"); err != nil || svc.ExpectHeadURL != "" {
				return err
			}
			return &supervise.UnconfirmedHeadError{StateDir: svc.Product.StateDir, NodeID: joinedNode, HeadURL: "https://head.example"}
		}
	}
	if number, err := strconv.Atoi(os.Getenv(signalAtEnd)); err == nil {
		exit = func(code int) {
			if err := syscall.Kill(os.Getpid(), syscall.Signal(number)); err != nil {
				code = 99
			}
			time.Sleep(100 * time.Millisecond)
			os.Exit(code)
		}
	}
	os.Args = append([]string{"6net"}, strings.Split(args, "\n")...)
	main()
}

// startToldOfHangups starts a program that a hangup ends, unless it says otherwise.
// A program ignores what the one that starts it ignores, and this one may: a
// removal ignores a hangup from there on, and other tests here run one. A signal
// that is waited for is not ignored.
func startToldOfHangups(c *exec.Cmd) error {
	signal.Notify(make(chan os.Signal, 1), syscall.SIGHUP)
	defer signal.Reset(syscall.SIGHUP)
	return c.Start()
}

func startProgram(t *testing.T, under []string, set func(*exec.Cmd), args ...string) *program {
	t.Helper()
	command := append(append([]string{}, under...), os.Args[0], "-test.run=^TestTheProgramItself$", "-test.timeout=60s")
	p := &program{Cmd: exec.Command(command[0], command[1:]...), says: &said{}, ended: make(chan struct{})}
	p.Env = append(os.Environ(), programArgs+"="+strings.Join(args, "\n"))
	p.Stdout, p.Stderr = p.says, p.says
	if set != nil {
		set(p.Cmd)
	}
	mustDo(t, startToldOfHangups(p.Cmd))
	go func() { _ = p.Wait(); close(p.ended) }()
	t.Cleanup(func() { _ = p.Process.Kill(); <-p.ended })
	return p
}

func (p *program) within(t *testing.T, what string, done func() bool) {
	t.Helper()
	for deadline := time.Now().Add(20 * time.Second); !done(); time.Sleep(10 * time.Millisecond) {
		select {
		case <-p.ended:
			t.Fatalf("%s: it ended first: %s", what, p.says)
		default:
		}
		if time.Now().After(deadline) {
			t.Fatalf("%s: not in 20 seconds: %s", what, p.says)
		}
	}
}

func (p *program) ends(t *testing.T) int {
	t.Helper()
	select {
	case <-p.ended:
		return p.ProcessState.ExitCode()
	case <-time.After(20 * time.Second):
		t.Fatalf("still running 20 seconds on: %s", p.says)
		return 0
	}
}

func there(path string) bool { _, err := os.Lstat(path); return err == nil }

// A hangup calls a command off as Ctrl-C does, and it takes back the enrolment
// it left for the daemon.
func TestAHangupTakesTheEnrolmentBack(t *testing.T) {
	dir, _, _ := onSixnet(t)
	mustDo(t, state.Exclusive(dir, func(held *state.Store) error {
		release, err := held.LockWatch()
		if err != nil {
			return err
		}
		defer release()
		left := filepath.Join(dir, "attach.json")
		p := startProgram(t, nil, nil, "join", "--yes", "--origin", "https://control.example", "--state-dir", dir, enrollmentFile(t))
		p.within(t, "the enrolment left for the daemon", func() bool { return there(left) })
		mustDo(t, p.Process.Signal(syscall.SIGHUP))
		if code := p.ends(t); code != 1 || !strings.Contains(p.says.String(), "it was not spent") {
			t.Errorf("exit %d: %s", code, p.says)
		}
		if there(left) {
			t.Error("the enrolment is still there for a daemon to take")
		}
		return nil
	}))
}

// A hangup closes a daemon as a SIGTERM does, and not one that was started to
// outlast its terminal.
func TestAHangupClosesADaemonThatNohupDidNotStart(t *testing.T) {
	for name, under := range map[string][]string{"in a terminal": nil, "under nohup": {"nohup"}} {
		t.Run(name, func(t *testing.T) {
			mark := filepath.Join(t.TempDir(), "daemon")
			p := startProgram(t, under, func(c *exec.Cmd) { c.Env = append(c.Env, daemonEnds+"="+mark) },
				"serve", "--userspace", "--state-dir", filepath.Join(t.TempDir(), "state"))
			p.within(t, "the daemon", func() bool { return there(mark + ".runs") })
			mustDo(t, p.Process.Signal(syscall.SIGHUP))
			if under != nil {
				select {
				case <-p.ended:
					t.Fatalf("a hangup ended it: %v: %s", p.ProcessState, p.says)
				case <-time.After(500 * time.Millisecond):
				}
				if there(mark + ".closed") {
					t.Fatal("a hangup closed it")
				}
				mustDo(t, p.Process.Signal(syscall.SIGTERM))
			}
			if code := p.ends(t); code != 0 || !there(mark+".closed") {
				t.Errorf("exit %d, and it came to its end: %v: %s", code, there(mark+".closed"), p.says)
			}
		})
	}
}

// A command that has ended gives the program its exit code, whichever signal that
// calls a command off comes before the program is gone.
func TestASignalAsACommandEndsLeavesItsExitCode(t *testing.T) {
	for _, comes := range []syscall.Signal{syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP} {
		for command, want := range map[string]int{"version": 0, "no-such-command": 2} {
			t.Run(command+", "+comes.String(), func(t *testing.T) {
				p := startProgram(t, nil, func(c *exec.Cmd) { c.Env = append(c.Env, signalAtEnd+"="+strconv.Itoa(int(comes))) }, command)
				if code := p.ends(t); code != want {
					t.Errorf("exit %d, want the command's own %d: %v: %s", code, want, p.ProcessState, p.says)
				}
			})
		}
	}
}

// A question ends when the terminal it was asked on is gone, whether or not the
// command is told of that by a hangup, and that is no agreement. An install is
// never told.
func TestAQuestionEndsWithItsTerminal(t *testing.T) {
	unheard := []string{"sh", "-c", `trap "" HUP; exec "$@"`, "sh"}
	for name, is := range map[string]struct {
		under         []string
		command, says string
	}{
		"told":                                  {nil, "leave", "nothing was removed"},
		"not told":                              {unheard, "leave", "nothing was removed"},
		"install":                               {nil, "install", "declined, and nothing was changed"},
		"install, started with hangups ignored": {unheard, "install", "declined, and nothing was changed"},
	} {
		t.Run(name, func(t *testing.T) {
			installed := filepath.Join(t.TempDir(), "installs")
			dir, store, was := onSixnet(t)
			addClaim(t, store, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"})
			ours, theirs := openTerminal(t)
			p := startProgram(t, is.under, func(c *exec.Cmd) {
				c.Env = append(c.Env, installAsks+"="+installed)
				c.Stdin = theirs
				c.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true}
			}, is.command, "--state-dir", dir)
			mustDo(t, theirs.Close())
			p.within(t, "the question", func() bool { return strings.Contains(p.says.String(), "[y/N]") })
			// Typed and not entered: it is not an answer.
			_, err := ours.WriteString("y")
			mustDo(t, err)
			mustDo(t, ours.Close())
			if code := p.ends(t); code != 1 || !strings.Contains(p.says.String(), is.says) {
				t.Errorf("exit %d: %s", code, p.says)
			}
			if got, err := os.ReadFile(installed); is.command == "install" && (err != nil || string(got) != "expects \n") {
				t.Errorf("the installs: %q, %v", got, err)
			}
			untouched(t, store, was)
		})
	}
}
