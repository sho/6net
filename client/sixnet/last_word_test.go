package sixnet

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/serve"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// aDevice is a state directory with an identity in it, as a daemon that
// joined left it.
func aDevice(t *testing.T) Client {
	t.Helper()
	e := fixture(t)
	c := Client{Dir: t.TempDir(), Hostname: "box"}
	if err := c.store().SaveNode(state.Node{
		NodeID: "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6", NodeCredential: "the-nodes-own-credential",
		Origin: "https://control.example", HeadURL: "https://head.example", Hostname: "box",
		GatewayAddr: "fd06:6e7:0:9::1", GatewayPort: 443, CAPEM: e.GatewayCA, LastRevision: 3,
	}); err != nil {
		t.Fatal(err)
	}
	return c
}

// aSnapshot is what a daemon with a place writes.
func aSnapshot(at time.Time) state.Status {
	return state.Status{
		WrittenAt: at, Revision: 5, Connector: version.Connector, Name: "box.acme.6net.io",
		Addresses: []string{"fd06:6e7:0:1::a"},
		Organizations: []state.OrgStatus{
			{Org: "acme", Address: "fd06:6e7:0:1::a", Label: "box"},
			{Org: "widgets", Address: "fd06:6e7:0:2::a", Label: "box"},
		},
		PeerPaths: []state.PeerPath{{Address: "fd06:6e7:0:1::b", Path: "direct"}},
	}
}

// attending is a daemon's dependencies with the overlay taken out: the join
// gives it a place, and attend is the long-lived half.
func attending(t *testing.T, attend func(context.Context, *state.Store) error) serve.Deps {
	return serve.Deps{
		Join: func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
			return serve.Session{}, nil
		},
		Exchange: func(context.Context, enroll.Env, *state.Store, serve.Session) (state.Node, error) {
			t.Error("a device with its identity exchanged")
			return state.Node{}, errors.New("exchanged")
		},
		Attend: func(ctx context.Context, _ serve.Options, a serve.Attendance) error {
			return attend(ctx, a.Store)
		},
	}
}

// said is a daemon's last word without its instant, which is checked to be
// the present.
func said(t *testing.T, word *state.Stopped) state.Stopped {
	t.Helper()
	if word == nil {
		t.Fatal("there is no last word")
	}
	if since := time.Since(word.At); since < 0 || since > time.Minute {
		t.Errorf("the last word is dated %s, want now and not ahead of it", word.At)
	}
	if word.At.Location() != time.UTC || word.At.Nanosecond() != 0 {
		t.Errorf("the last word is dated %s, want UTC to the second", word.At.Format(time.RFC3339Nano))
	}
	without := *word
	without.At = time.Time{}
	return without
}

func statusBytes(t *testing.T, c Client) []byte {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(c.Dir, "status.json"))
	if err != nil {
		t.Fatal(err)
	}
	return data
}

// A daemon that is told to stop says so as the last thing it does with the
// state directory: while it runs its status is live and carries no word, and
// from the moment anything else can take the directory the word is there.
func TestADaemonToldToStopSaysSoBeforeItLetsTheDirectoryGo(t *testing.T) {
	for name, ends := range map[string]func(context.Context) error{
		"attend returns the context's error": func(ctx context.Context) error { return ctx.Err() },
		"attend returns nothing":             func(context.Context) error { return nil },
	} {
		t.Run(name, func(t *testing.T) {
			c := aDevice(t)
			up := make(chan struct{})
			ctx, stop := context.WithCancel(t.Context())
			defer stop()
			ended := make(chan error, 1)
			go func() {
				ended <- c.run(ctx, attending(t, func(ctx context.Context, store *state.Store) error {
					if err := store.SaveStatus(aSnapshot(time.Now())); err != nil {
						t.Error(err)
					}
					close(up)
					<-ctx.Done()
					return ends(ctx)
				}))
			}()
			<-up

			running, err := c.Status()
			if err != nil || running.State != StateLive || running.Stopped != nil {
				t.Fatalf("while the daemon runs, status = %+v, %v; want live and no last word", running, err)
			}

			// Whoever takes the directory next finds the word already there.
			first := make(chan *state.Stopped, 1)
			go func() {
				for {
					var word *state.Stopped
					err := state.Exclusive(c.Dir, func(store *state.Store) error {
						if last, err := store.LoadStatus(); err == nil {
							word = last.Stopped
						}
						return nil
					})
					if err == nil {
						first <- word
						return
					}
				}
			}()
			time.Sleep(20 * time.Millisecond)
			select {
			case word := <-first:
				t.Fatalf("the directory of a running daemon was taken (it held %+v)", word)
			default:
			}

			stop()
			if err := <-ended; err != nil {
				t.Fatalf("run = %v, want a clean stop", err)
			}
			if word := <-first; word == nil || said(t, word) != (state.Stopped{Reason: state.StoppedAsked}) {
				t.Fatalf("the first to take the directory after the daemon found the word %+v; want asked, exit 0", word)
			}

			got, err := c.Status()
			if err != nil || got.State != StateStopped || got.Stale || got.Stopped == nil ||
				said(t, got.Stopped) != (state.Stopped{Reason: state.StoppedAsked}) {
				t.Fatalf("status = %+v, %v; want stopped, asked", got, err)
			}
			if len(got.Organizations) != 2 || got.Name != "box.acme.6net.io" || got.Revision != 5 {
				t.Fatalf("status = %+v, want what the device is in as the daemon last wrote it", got)
			}
			if !strings.Contains(RenderStatus(got), "asked to stop") {
				t.Fatalf("status reads:\n%s", RenderStatus(got))
			}
			last, err := c.store().LoadStatus()
			if err != nil || last.Connector != version.Connector || time.Since(last.WrittenAt) > time.Minute || last.State != "" {
				t.Fatalf("status.json = %+v, %v", last, err)
			}
			// The instant as it is on disk: UTC, to the second, and not
			// after the file that carries it was written.
			var disk struct {
				Stopped struct {
					At string `json:"at"`
				} `json:"stopped"`
			}
			if err := json.Unmarshal(statusBytes(t, c), &disk); err != nil {
				t.Fatal(err)
			}
			at, err := time.Parse("2006-01-02T15:04:05Z", disk.Stopped.At)
			if err != nil {
				t.Fatalf("the word's instant on disk is %q, want UTC to the second: %v", disk.Stopped.At, err)
			}
			info, err := os.Stat(filepath.Join(c.Dir, "status.json"))
			if err != nil || at.After(info.ModTime()) {
				t.Fatalf("the word is dated %s and the file was written at %s (%v)", at, info.ModTime(), err)
			}
		})
	}
}

// A daemon told to stop while it is still joining was asked to stop, as one
// that serves is: run returns nil, which `6net serve` exits 0 on, and the
// word is `asked` with code 0. A join that failed for a reason of its own
// as the stop came is still `failed`.
func TestADaemonToldToStopWhileItJoinsWasAskedToStop(t *testing.T) {
	down := errors.New("tsnode: joining https://head.example: the head went away")
	for name, tc := range map[string]struct {
		join func(context.Context) error
		want state.Stopped
	}{
		"the join ends with the context's error": {
			func(ctx context.Context) error {
				return fmt.Errorf("tsnode: joining https://head.example: %w", ctx.Err())
			},
			state.Stopped{Reason: state.StoppedAsked},
		},
		"the join failed by itself as the stop came": {
			func(context.Context) error { return down },
			state.Stopped{Reason: state.StoppedFailed, ExitCode: exitcodes.Failure},
		},
	} {
		t.Run(name, func(t *testing.T) {
			c := aDevice(t)
			joining := make(chan struct{})
			ctx, stop := context.WithCancel(t.Context())
			defer stop()
			deps := attending(t, func(context.Context, *state.Store) error {
				t.Error("a daemon that was stopped while it joined went on to serve")
				return nil
			})
			deps.Join = func(ctx context.Context, _ enroll.Env, _ func(context.Context) bool) (serve.Session, error) {
				close(joining)
				<-ctx.Done()
				return serve.Session{}, tc.join(ctx)
			}
			ended := make(chan error, 1)
			go func() { ended <- c.run(ctx, deps) }()
			<-joining
			stop()

			err := <-ended
			if asked := tc.want.Reason == state.StoppedAsked; asked && err != nil {
				t.Fatalf("run = %v, want nil: the daemon was asked to stop", err)
			} else if !asked && !errors.Is(err, down) {
				t.Fatalf("run = %v, want the join's own error", err)
			}
			got, err := c.Status()
			if err != nil || got.State != StateStopped || got.Stopped == nil || said(t, got.Stopped) != tc.want {
				t.Fatalf("status = %+v, %v; want stopped, %+v", got, err, tc.want)
			}
		})
	}
}

// A daemon that ends with an error says that, with the code `6net serve`
// ends with: the one its error calls for, and 1 where it names none. The
// error's own words are not written.
func TestADaemonThatFailsSaysSoWithItsExitCode(t *testing.T) {
	secret := "dial fd06:6e7:0:9::1 at https://head.example/key?token=hunter2"
	for name, c := range map[string]struct {
		err    error
		code   int
		reason string
	}{
		"an error with no code":         {errors.New(secret), exitcodes.Failure, state.StoppedFailed},
		"a connector too old":           {exitcodes.Wrap(exitcodes.CapverTooOld, errors.New(secret)), exitcodes.CapverTooOld, state.StoppedFailed},
		"a temporary failure":           {exitcodes.Wrap(exitcodes.Temporary, errors.New(secret)), exitcodes.Temporary, state.StoppedFailed},
		"a usage error from the daemon": {exitcodes.Wrap(exitcodes.Usage, errors.New(secret)), exitcodes.Usage, state.StoppedFailed},
		"a lost ingress filter":         {fmt.Errorf("%w: %s", ErrIngressFilterLost, secret), exitcodes.Failure, state.StoppedFilterLost},
		"no address on the interface":   {fmt.Errorf("%w %s", ErrNoOverlayAddress, secret), exitcodes.Failure, state.StoppedNoOverlayAddress},
	} {
		for _, where := range []string{"attend", "join"} {
			t.Run(name+" from "+where, func(t *testing.T) {
				client := aDevice(t)
				deps := attending(t, func(_ context.Context, store *state.Store) error {
					if err := store.SaveStatus(aSnapshot(time.Now())); err != nil {
						t.Error(err)
					}
					return c.err
				})
				if where == "join" {
					deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
						return serve.Session{}, c.err
					}
				}
				if err := client.run(t.Context(), deps); !errors.Is(err, c.err) {
					t.Fatalf("run = %v, want %v", err, c.err)
				}
				want := state.Stopped{Reason: c.reason, ExitCode: c.code}
				got, err := client.Status()
				if err != nil || got.State != StateStopped || got.Stopped == nil || said(t, got.Stopped) != want {
					t.Fatalf("status = %+v (%+v), %v; want stopped, %+v", got, got.Stopped, err, want)
				}
				data := statusBytes(t, client)
				for _, word := range []string{"hunter2", "token", "dial", "head.example/key"} {
					if bytes.Contains(data, []byte(word)) {
						t.Fatalf("status.json, which anyone may read, carries the error's own words (%q):\n%s", word, data)
					}
				}
				if !strings.Contains(RenderStatus(got), "failed with exit code "+itoa(c.code)) {
					t.Fatalf("status reads:\n%s", RenderStatus(got))
				}
			})
		}
	}
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	digits := ""
	for ; n > 0; n /= 10 {
		digits = string(rune('0'+n%10)) + digits
	}
	return digits
}

// A device that is revoked keeps that word, from the head and from the
// config channel alike: the last word does not replace it.
func TestADaemonThatIsRevokedKeepsThatWord(t *testing.T) {
	for name, deps := range map[string]func(*testing.T) serve.Deps{
		"the head says so at the join": func(t *testing.T) serve.Deps {
			d := attending(t, func(context.Context, *state.Store) error { return nil })
			d.Join = func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
				return serve.Session{}, tsnode.ErrNodeRevoked
			}
			return d
		},
		"it is said while it attends": func(t *testing.T) serve.Deps {
			return attending(t, func(_ context.Context, store *state.Store) error {
				if err := store.SaveStatus(aSnapshot(time.Now())); err != nil {
					t.Error(err)
				}
				return tsnode.ErrNodeRevoked
			})
		},
	} {
		t.Run(name, func(t *testing.T) {
			c := aDevice(t)
			err := c.run(t.Context(), deps(t))
			if !errors.Is(err, ErrNodeRevoked) {
				t.Fatalf("run = %v, want %v", err, ErrNodeRevoked)
			}
			got, err := c.Status()
			if err != nil || got.State != StateRevoked || got.Stopped != nil {
				t.Fatalf("status = %+v, %v; want revoked", got, err)
			}
			if bytes.Contains(statusBytes(t, c), []byte("stopped")) {
				t.Fatalf("status.json = %s", statusBytes(t, c))
			}
		})
	}
}

// A daemon that starts takes the last one's word out before it does anything
// else, and changes nothing else in the file: by the time it joins, the
// status reads as the daemon before it last wrote it.
func TestADaemonThatStartsTakesTheLastWordOutFirst(t *testing.T) {
	reached := errors.New("far enough")
	for name, word := range map[string]state.Stopped{
		"asked":  {Reason: state.StoppedAsked},
		"failed": {Reason: state.StoppedFailed, ExitCode: 75},
	} {
		t.Run(name, func(t *testing.T) {
			c := aDevice(t)
			wrote := time.Now().Add(-time.Hour).UTC().Truncate(time.Second)
			if err := c.store().SaveStatus(aSnapshot(wrote)); err != nil {
				t.Fatal(err)
			}
			ran := statusBytes(t, c)
			word.At = wrote.Add(time.Minute)
			if err := c.store().MarkStopped(version.Connector, word); err != nil {
				t.Fatal(err)
			}
			if got, err := c.Status(); err != nil || got.State != StateStopped {
				t.Fatalf("status = %+v, %v", got, err)
			}

			joined := false
			err := c.run(t.Context(), serve.Deps{
				Join: func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
					joined = true
					last, err := c.store().LoadStatus()
					if err != nil || last.Stopped != nil {
						t.Errorf("at the join, status.json = %+v, %v; want the word gone", last, err)
					}
					if now := statusBytes(t, c); !bytes.Equal(now, ran) {
						t.Errorf("at the join, status.json = %s\nwant the snapshot as the daemon before wrote it: %s", now, ran)
					}
					if got, err := c.Status(); err != nil || got.State != StateLive || !got.Stale {
						t.Errorf("at the join, status = %+v, %v; want the last snapshot, stale, as after any restart", got, err)
					}
					return serve.Session{}, reached
				},
			})
			if !errors.Is(err, reached) || !joined {
				t.Fatalf("run = %v, joined %t", err, joined)
			}
			// And that start ended too.
			got, err := c.Status()
			if err != nil || got.State != StateStopped || said(t, got.Stopped) != (state.Stopped{Reason: state.StoppedFailed, ExitCode: 1}) {
				t.Fatalf("status = %+v, %v; want stopped, failed with 1", got, err)
			}
		})
	}

	t.Run("the word was all there was", func(t *testing.T) {
		c := aDevice(t)
		if err := c.store().MarkStopped(version.Connector, state.Stopped{At: time.Now(), Reason: state.StoppedFailed, ExitCode: 2}); err != nil {
			t.Fatal(err)
		}
		err := c.run(t.Context(), serve.Deps{
			Join: func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
				if got, err := c.Status(); err != nil || got.State != StateJoined {
					t.Errorf("at the join, status = %+v, %v; want joined, as before any daemon wrote", got, err)
				}
				return serve.Session{}, reached
			},
		})
		if !errors.Is(err, reached) {
			t.Fatalf("run = %v", err)
		}
	})
}

// A daemon refused the state directory because another program holds it
// writes nothing: not then, and not after that program has let it go. The
// file is the holder's.
func TestADaemonRefusedAHeldDirectoryWritesNothing(t *testing.T) {
	for name, second := range map[string]Client{
		"a daemon as the unit starts it":          {},
		"a daemon whose flags do not go together": {ForwardShares: true, EgressPort: DefaultEgressPort},
	} {
		t.Run(name, func(t *testing.T) {
			c := aDevice(t)
			if err := c.store().SaveStatus(aSnapshot(time.Now())); err != nil {
				t.Fatal(err)
			}
			before := statusBytes(t, c)
			second.Dir = c.Dir

			var refused error
			err := state.Exclusive(c.Dir, func(*state.Store) error {
				refused = second.run(t.Context(), serve.Deps{
					Join: func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
						t.Error("a second daemon joined from a held directory")
						return serve.Session{}, nil
					},
				})
				if after := statusBytes(t, c); !bytes.Equal(before, after) {
					t.Errorf("status.json was written under the program that holds it:\n%s", after)
				}
				return nil
			})
			if err != nil {
				t.Fatal(err)
			}
			if refused == nil {
				t.Fatal("the second daemon ran")
			}
			if after := statusBytes(t, c); !bytes.Equal(before, after) {
				t.Fatalf("status.json = %s", after)
			}
		})
	}

	// The refusal itself is never a last word, with the directory free again
	// by the time it could be written, whoever held it.
	for want, hold := range map[error]func(t *testing.T, dir string, fn func()){
		state.ErrHeldHere: func(t *testing.T, dir string, fn func()) {
			if err := state.Exclusive(dir, func(*state.Store) error { fn(); return nil }); err != nil {
				t.Fatal(err)
			}
		},
		state.ErrBusy: func(t *testing.T, dir string, fn func()) { defer heldByAnother(t, dir)(); fn() },
	} {
		refusedStartSaysNothing(t, want, hold)
	}
}

// refusedStartSaysNothing has a daemon start while hold has its directory, for which it
// is refused with want.
func refusedStartSaysNothing(t *testing.T, want error, hold func(t *testing.T, dir string, fn func())) {
	t.Helper()
	c := aDevice(t)
	if err := c.store().SaveStatus(aSnapshot(time.Now())); err != nil {
		t.Fatal(err)
	}
	if err := c.store().MarkStopped(version.Connector, state.Stopped{At: time.Now(), Reason: state.StoppedAsked}); err != nil {
		t.Fatal(err)
	}
	before := statusBytes(t, c)
	var busy error
	hold(t, c.Dir, func() { busy = Client{Dir: c.Dir}.run(t.Context(), serve.Deps{}) })
	if code, _ := exitcodes.Of(busy); !errors.Is(busy, want) || code != exitcodes.Temporary {
		t.Fatalf("a daemon on a held directory = %v (exit %d), want %v as exit %d", busy, code, want, exitcodes.Temporary)
	}
	c.failedStart(busy)
	if after := statusBytes(t, c); !bytes.Equal(before, after) {
		t.Fatalf("the refusal of a held directory replaced the holder's last word:\n%s", after)
	}
}

// usageError is a daemon that ends before it has the state directory: its
// flags do not go together.
func usageError(dir string) Client {
	return Client{Dir: dir, ForwardShares: true, EgressPort: DefaultEgressPort}
}

func neverJoins(t *testing.T) serve.Deps {
	return serve.Deps{
		Join: func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
			t.Error("the node was joined")
			return serve.Session{}, errors.New("joined")
		},
	}
}

// A start that ends before it has the directory is the last start all the
// same, and takes the directory to say so: a daemon that was told to stop,
// and then a `6net serve` that could not start, is a daemon that failed.
func TestAStartThatEndsBeforeItHasTheDirectoryIsTheLastStart(t *testing.T) {
	c := aDevice(t)
	if err := c.store().SaveStatus(aSnapshot(time.Now().Add(-time.Hour))); err != nil {
		t.Fatal(err)
	}
	if err := c.store().MarkStopped(version.Connector, state.Stopped{At: time.Now().Add(-time.Hour), Reason: state.StoppedAsked}); err != nil {
		t.Fatal(err)
	}
	err := usageError(c.Dir).run(t.Context(), neverJoins(t))
	if code, _ := exitcodes.Of(err); code != exitcodes.Usage {
		t.Fatalf("run = %v, want a usage error", err)
	}
	got, err := c.Status()
	if err != nil || got.State != StateStopped || said(t, got.Stopped) != (state.Stopped{Reason: state.StoppedFailed, ExitCode: exitcodes.Usage}) {
		t.Fatalf("status = %+v (%+v), %v; want stopped, failed with %d", got, got.Stopped, err, exitcodes.Usage)
	}
	if got.Age > time.Minute/2 || len(got.Organizations) != 2 {
		t.Fatalf("status = %+v, want the word dated now and the device's organizations kept", got)
	}
	// The directory is free again: the word was all it was taken for.
	if err := state.Exclusive(c.Dir, func(*state.Store) error { return nil }); err != nil {
		t.Fatalf("the directory after the failed start: %v", err)
	}
}

// It writes nothing where it may not: over a device that was revoked, in a
// directory with no identity, in one that is not there (which it does not
// make), and in one this account would not be given.
func TestAStartThatEndsBeforeItHasTheDirectoryWritesNothingWhereItMayNot(t *testing.T) {
	t.Run("a device that was revoked", func(t *testing.T) {
		c := aDevice(t)
		if err := c.store().SaveStatus(aSnapshot(time.Now().Add(-time.Hour))); err != nil {
			t.Fatal(err)
		}
		if err := c.store().MarkRevoked(time.Now().Add(-time.Minute), version.Connector); err != nil {
			t.Fatal(err)
		}
		before := statusBytes(t, c)
		if err := usageError(c.Dir).run(t.Context(), neverJoins(t)); err == nil {
			t.Fatal("the daemon ran")
		}
		if after := statusBytes(t, c); !bytes.Equal(before, after) {
			t.Fatalf("status.json = %s, want revoked left as it was", after)
		}
		if got, err := c.Status(); err != nil || got.State != StateRevoked {
			t.Fatalf("status = %+v, %v", got, err)
		}
	})

	t.Run("no identity", func(t *testing.T) {
		dir := t.TempDir()
		if err := usageError(dir).run(t.Context(), neverJoins(t)); err == nil {
			t.Fatal("the daemon ran")
		}
		if entries, err := os.ReadDir(dir); err != nil || len(entries) != 0 {
			t.Fatalf("the directory holds %v, %v", entries, err)
		}
	})

	t.Run("no directory", func(t *testing.T) {
		dir := filepath.Join(t.TempDir(), "absent")
		if err := usageError(dir).run(t.Context(), neverJoins(t)); err == nil {
			t.Fatal("the daemon ran")
		}
		if _, err := os.Lstat(dir); !os.IsNotExist(err) {
			t.Fatalf("the directory was made for a start that failed: %v", err)
		}
	})

	t.Run("a staged enrollment and no identity", func(t *testing.T) {
		c := Client{Dir: t.TempDir()}
		if err := c.Stage(func() Enrollment { e := fixture(t); e.Origin = "https://control.example"; return e }()); err != nil {
			t.Fatal(err)
		}
		failed := errors.New("the head could not be reached")
		err := c.run(t.Context(), serve.Deps{
			Join: func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
				return serve.Session{}, failed
			},
		})
		if !errors.Is(err, failed) {
			t.Fatalf("run = %v", err)
		}
		if _, err := os.Lstat(filepath.Join(c.Dir, "status.json")); !os.IsNotExist(err) {
			t.Fatalf("status.json: %v; want none for a device that has no identity yet", err)
		}
		if got, err := c.Status(); err != nil || got.State != StateEnrolled {
			t.Fatalf("status = %+v, %v; want enrolled", got, err)
		}
	})

	t.Run("a directory its group may write in", func(t *testing.T) {
		c := aDevice(t)
		if err := c.store().SaveStatus(aSnapshot(time.Now())); err != nil {
			t.Fatal(err)
		}
		before := statusBytes(t, c)
		if err := os.Chmod(c.Dir, 0o770); err != nil {
			t.Fatal(err)
		}
		if err := state.Exclusive(c.Dir, func(*state.Store) error { return nil }); !errors.Is(err, state.ErrOpenDir) {
			t.Fatalf("taking the directory = %v, want %v", err, state.ErrOpenDir)
		}
		if err := usageError(c.Dir).run(t.Context(), neverJoins(t)); err == nil {
			t.Fatal("the daemon ran")
		}
		if after := statusBytes(t, c); !bytes.Equal(before, after) {
			t.Fatalf("status.json = %s", after)
		}
		if info, err := os.Stat(c.Dir); err != nil || info.Mode().Perm() != 0o770 {
			t.Fatalf("the directory is %v, %v; want it left as it was", info.Mode(), err)
		}
	})

	t.Run("another account's directory", func(t *testing.T) {
		if os.Geteuid() != 0 {
			t.Skip("needs root, to give the directory to another account and still read it")
		}
		c := aDevice(t)
		if err := c.store().SaveStatus(aSnapshot(time.Now())); err != nil {
			t.Fatal(err)
		}
		before := statusBytes(t, c)
		if err := os.Chown(c.Dir, 12345, 12345); err != nil {
			t.Fatal(err)
		}
		if _, err := c.store().LoadNode(); err != nil {
			t.Fatalf("root cannot read the identity it is about to be refused over: %v", err)
		}
		var other *state.OtherOwnerError
		if err := state.Exclusive(c.Dir, func(*state.Store) error { return nil }); !errors.As(err, &other) {
			t.Fatalf("taking the directory = %v, want the refusal of another account's", err)
		}
		if err := usageError(c.Dir).run(t.Context(), neverJoins(t)); err == nil {
			t.Fatal("the daemon ran")
		}
		if after := statusBytes(t, c); !bytes.Equal(before, after) {
			t.Fatalf("status.json = %s", after)
		}
	})
}

// A daemon that panics has not stopped by its own account, and writes
// nothing: its last snapshot stays, live and then stale. The directory is
// let go all the same.
func TestADaemonThatPanicsWritesNoLastWord(t *testing.T) {
	c := aDevice(t)
	func() {
		defer func() {
			if recover() == nil {
				t.Fatal("the daemon did not panic")
			}
		}()
		c.run(t.Context(), attending(t, func(_ context.Context, store *state.Store) error {
			if err := store.SaveStatus(aSnapshot(time.Now())); err != nil {
				t.Error(err)
			}
			panic("the daemon crashed")
		}))
	}()
	got, err := c.Status()
	if err != nil || got.State != StateLive || got.Stopped != nil || got.Stale {
		t.Fatalf("status = %+v, %v; want the last snapshot, live", got, err)
	}
	if late, err := LoadStatus(c.Dir, time.Now().Add(StaleAfter)); err != nil || late.State != StateLive || !late.Stale {
		t.Fatalf("status %s on = %+v, %v; want it stale", StaleAfter, late, err)
	}
	if err := state.Exclusive(c.Dir, func(*state.Store) error { return nil }); err != nil {
		t.Fatalf("the directory after the panic: %v", err)
	}
}

// What cannot be written is said in the log, and changes nothing about how
// the daemon ends.
func TestADaemonThatCannotWriteItsLastWordSaysSoInTheLog(t *testing.T) {
	c := aDevice(t)
	var said atomic.Int32
	c.Log = func(format string, args ...any) {
		if strings.Contains(format, "could not write down that the daemon stopped") {
			said.Add(1)
		}
	}
	failed := errors.New("ended")
	err := c.run(t.Context(), attending(t, func(_ context.Context, store *state.Store) error {
		// A directory by the file's name, with something in it: no file can
		// take that name.
		if err := os.MkdirAll(filepath.Join(store.Dir, "status.json", "in the way"), 0o700); err != nil {
			t.Error(err)
		}
		return failed
	}))
	if !errors.Is(err, failed) {
		t.Fatalf("run = %v, want the daemon's own error", err)
	}
	// Once: a daemon that held the directory has had its turn, and does not
	// take the directory a second time to try again.
	if n := said.Load(); n != 1 {
		t.Fatalf("the log says %d times that the last word was not written, want once", n)
	}
	if info, err := os.Stat(filepath.Join(c.Dir, "status.json")); err != nil || !info.IsDir() {
		t.Fatalf("status.json: %v, %v", info, err)
	}
	if err := state.Exclusive(c.Dir, func(*state.Store) error { return nil }); err != nil {
		t.Fatalf("the directory after the daemon: %v", err)
	}
}
