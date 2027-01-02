package enroll

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/status"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/internal/version"
)

func at(s string) netip.Addr { return netip.MustParseAddr(s) }

// given is what a start has been given for the gateway, with a directory to say in
// that it waits.
func given(t *testing.T) (Env, *state.Store) {
	t.Helper()
	dir := t.TempDir()
	return Env{StateDir: dir, GatewayAddr: netip.MustParseAddrPort("[fd06:6e7:0:1::b]:443")}, &state.Store{Dir: dir}
}

// unproven is an identity that has applied no document.
var unprovenNode = state.Node{NodeID: "device", NodeCredential: "credential", LastRevision: state.NoRevision}

func none(context.Context) ([]netip.Addr, error) { return nil, nil }

func TestTheGatewayIsOneTheNetworkNames(t *testing.T) {
	const kept = "fd06:6e7:0:2::1"
	for _, c := range []struct {
		name  string
		named []string
		want  string
	}{
		{"the one given", []string{"fd06:6e7:0:1::1", kept}, kept},
		{"another in the organization of the one given", []string{"fd06:6e7:0:1::1", "fd06:6e7:0:2::9", "fd06:6e7:0:2::7"}, "fd06:6e7:0:2::7"},
		{"one in another organization", []string{"fd06:6e7:0:3::1", "fd06:6e7:0:1::1"}, "fd06:6e7:0:1::1"},
		{"none", nil, ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			var named []netip.Addr
			for _, a := range c.named {
				named = append(named, at(a))
			}
			got, ok := among(named, at(kept))
			if ok != (c.want != "") || ok && got != at(c.want) {
				t.Errorf("among(%v) = %v, %t, want %q", c.named, got, ok, c.want)
			}
		})
	}
}

// While a program waits, the status is written again at least every 30 seconds, and
// a reader takes it for stale once it is 90 seconds old. Programs that do not have
// this client in them go by both numbers.
func TestAWaitIsWrittenDownAtLeastEveryThirtySeconds(t *testing.T) {
	if status.StaleAfter != 90*time.Second {
		t.Errorf("a status is stale after %s, and 90 seconds is what is promised", status.StaleAfter)
	}
	env, store := given(t)
	synctest.Test(t, func(t *testing.T) {
		var said []string
		enrollments := &state.EnrollmentsStatus{Reason: state.EnrollmentsLeftOver}
		ctx := WithGatewayWait(t.Context(), GatewayWait{Enrollments: enrollments, Say: func(format string, args ...any) {
			said = append(said, fmt.Sprintf(format, args...))
		}})
		named := make(chan struct{})
		done := make(chan error, 1)
		var got netip.AddrPort
		go func() {
			var err error
			got, err = confirm(ctx, env, state.Node{}, func(context.Context) ([]netip.Addr, error) {
				select {
				case <-named:
					return []netip.Addr{at("fd06:6e7:0:1::1")}, nil
				default:
					return nil, nil
				}
			})
			done <- err
		}()
		for range 600 {
			synctest.Wait()
			last, err := store.LoadStatus()
			if err != nil {
				t.Fatal(err)
			}
			if old := time.Since(last.WrittenAt); old > 30*time.Second {
				t.Fatalf("the status was not written for %s", old)
			}
			if last.State != state.StateGatewayUnconfirmed || last.GatewayReason != "" || last.Revision != state.NoRevision ||
				last.Connector != version.Connector || last.Enrollments == nil || *last.Enrollments != *enrollments {
				t.Fatalf("the status of a wait = %+v", last)
			}
			time.Sleep(time.Second)
		}
		close(named)
		if err := <-done; err != nil || got != netip.MustParseAddrPort("[fd06:6e7:0:1::1]:443") {
			t.Errorf("confirm = %v, %v, want the one named, at the port given", got, err)
		}
		if len(said) != 2 || said[0] != overlayhttp.WaitingForGateway || !strings.Contains(said[1], "fd06:6e7:0:1::1") {
			t.Errorf("it said %q, want the wait once and the other address once", said)
		}
		if _, err := store.LoadStatus(); !state.IsNoStatus(err) {
			t.Errorf("the status after the wait: %v, want none as before", err)
		}
	})
}

// Every end of a wait leaves the status file as it was before, byte for byte.
func TestAWaitThatEndsPutsTheStatusBack(t *testing.T) {
	stopped := errors.New("stopped for a reason")
	for _, before := range []string{"", `{"written_at":"2027-01-01T00:00:00Z", "revision":7, "later":{"a":1} }` + "\n", "not json"} {
		for _, c := range []struct {
			name string
			end  func(cancel context.CancelCauseFunc, name func())
			want []error
		}{
			{"named", func(_ context.CancelCauseFunc, name func()) { name() }, nil},
			{"stopped", func(cancel context.CancelCauseFunc, _ func()) { cancel(nil) }, []error{ErrGatewayUnconfirmed, context.Canceled}},
			{"stopped with a cause", func(cancel context.CancelCauseFunc, _ func()) { cancel(stopped) }, []error{ErrGatewayUnconfirmed, context.Canceled, stopped}},
			{"revoked", func(cancel context.CancelCauseFunc, _ func()) { cancel(tsnode.ErrNodeRevoked) }, []error{ErrGatewayUnconfirmed, tsnode.ErrNodeRevoked}},
		} {
			t.Run(fmt.Sprintf("%s over %q", c.name, before), func(t *testing.T) {
				env, store := given(t)
				file := filepath.Join(store.Dir, "status.json")
				if before != "" {
					if err := os.WriteFile(file, []byte(before), 0o644); err != nil {
						t.Fatal(err)
					}
				}
				synctest.Test(t, func(t *testing.T) {
					ctx, cancel := context.WithCancelCause(t.Context())
					defer cancel(nil)
					var named atomic.Bool
					done := make(chan error, 1)
					go func() {
						_, err := confirm(ctx, env, unprovenNode, func(context.Context) ([]netip.Addr, error) {
							if named.Load() {
								return []netip.Addr{env.GatewayAddr.Addr()}, nil
							}
							return nil, nil
						})
						done <- err
					}()
					time.Sleep(time.Minute)
					synctest.Wait()
					if last, err := store.LoadStatus(); err != nil || last.State != state.StateGatewayUnconfirmed {
						t.Errorf("the status of a wait = %+v, %v", last, err)
					}
					c.end(cancel, func() { named.Store(true) })
					err := <-done
					if (err != nil) != (len(c.want) > 0) {
						t.Errorf("confirm = %v", err)
					}
					for _, want := range c.want {
						if !errors.Is(err, want) {
							t.Errorf("confirm = %v, which is not %v", err, want)
						}
					}
				})
				after, err := os.ReadFile(file)
				if before == "" && !errors.Is(err, os.ErrNotExist) || before != "" && string(after) != before {
					t.Errorf("the status after the wait = %q, %v, want %q", after, err, before)
				}
			})
		}
	}
}

// What a machine was given to enroll with is not waited on past its time, where
// that is known. The map is asked first, and a node that has its identity hands
// nothing over that runs out.
func TestAWaitEndsWhenWhatIsHandedOverRunsOut(t *testing.T) {
	name := func(a string) func(context.Context) ([]netip.Addr, error) {
		return func(context.Context) ([]netip.Addr, error) { return []netip.Addr{at(a)}, nil }
	}
	for _, c := range []struct {
		name     string
		identity state.Node
		env      time.Duration // from now to Env.ExpiresAt, and nothing is unset
		wait     time.Duration // and to GatewayWait.ExpiresAt
		named    func(context.Context) ([]netip.Addr, error)
		ends     time.Duration // and nothing is that it goes on
		code     int
	}{
		{"an enrollment", state.Node{}, 7 * time.Minute, 0, none, 7 * time.Minute, exitcodes.MaterialExpired},
		{"an enrollment that is about to run out", state.Node{}, time.Second, 0, none, 5 * time.Second, exitcodes.MaterialExpired},
		{"an enrollment that has run out", state.Node{}, -time.Minute, 0, none, 5 * time.Second, exitcodes.MaterialExpired},
		{"an enrollment that has run out, and a gateway that is named", state.Node{}, -time.Minute, 0, name("fd06:6e7:0:1::b"), 0, 0},
		{"an identity and an enrollment that has run out", unprovenNode, 0, -time.Minute, none, 5 * time.Second, exitcodes.MaterialExpired},
		{"an identity, with the time left set", unprovenNode, -time.Minute, 0, none, time.Hour, 0},
		{"an identity that presents an enrollment", unprovenNode, -time.Minute, 3 * time.Minute, none, 3 * time.Minute, exitcodes.MaterialExpired},
		{"an identity and an enrollment that has run out, and a gateway that is named", unprovenNode, 0, -time.Minute, name("fd06:6e7:0:1::b"), 0, 0},
		{"an enrollment whose time is not known", state.Node{}, 0, 0, none, time.Hour, 0},
	} {
		t.Run(c.name, func(t *testing.T) {
			env, _ := given(t)
			synctest.Test(t, func(t *testing.T) {
				began := time.Now()
				if c.env != 0 {
					env.ExpiresAt = began.Add(c.env)
				}
				var wait GatewayWait
				if c.wait != 0 {
					wait.ExpiresAt = began.Add(c.wait)
				}
				ctx, cancel := context.WithTimeout(WithGatewayWait(t.Context(), wait), time.Hour)
				defer cancel()
				got, err := confirm(ctx, env, c.identity, c.named)
				if took := time.Since(began); took != c.ends {
					t.Errorf("it ended after %s, want %s", took, c.ends)
				}
				code, _ := exitcodes.Of(err)
				switch {
				case code != c.code:
					t.Errorf("confirm = %v, exit code %d, want %d", err, code, c.code)
				case c.code != 0 && !errors.Is(err, ErrGatewayUnconfirmed):
					t.Errorf("confirm = %v, want ErrGatewayUnconfirmed in it", err)
				case c.code == 0 && c.ends != 0 && !errors.Is(err, context.DeadlineExceeded):
					t.Errorf("confirm = %v, want the context's end", err)
				case c.code == 0 && c.ends == 0 && (err != nil || got != env.GatewayAddr):
					t.Errorf("confirm = %v, %v, want the address given", got, err)
				}
			})
		})
	}
}

// A clock that is ahead does not end a wait as it begins: a gateway that is named
// within its first seconds is used.
func TestAGatewayThatIsNamedSoonIsUsedWhateverTheClockSays(t *testing.T) {
	for _, after := range []time.Duration{time.Millisecond, 4 * time.Second} {
		env, _ := given(t)
		synctest.Test(t, func(t *testing.T) {
			began := time.Now()
			env.ExpiresAt = began.Add(-time.Hour)
			got, err := confirm(t.Context(), env, state.Node{}, func(context.Context) ([]netip.Addr, error) {
				if time.Since(began) < after {
					return nil, nil
				}
				return []netip.Addr{env.GatewayAddr.Addr()}, nil
			})
			if err != nil || got != env.GatewayAddr {
				t.Errorf("confirm = %v, %v with a gateway that is named after %s, want the address given", got, err, after)
			}
		})
	}
}

// A device that the head removes while it waits stops waiting.
func TestTheWaitEndsWhenTheHeadRemovesTheDevice(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()
	head := tsnodetest.NewHead(t)
	node := head.Up(t, ctx, t.TempDir(), nil)
	env, store := given(t)
	env.GatewayInsecure = true
	done := make(chan error, 1)
	go func() {
		_, err := ConfirmGateway(ctx, env, unprovenNode, node)
		done <- err
	}()
	for {
		if last, err := store.LoadStatus(); err == nil && last.State == state.StateGatewayUnconfirmed {
			break
		}
		select {
		case err := <-done:
			t.Fatalf("ConfirmGateway = %v with no gateway named", err)
		case <-time.After(10 * time.Millisecond):
		}
	}
	head.Answer(tsnodetest.NodeNotFound)
	err := <-done
	if code, _ := exitcodes.Of(err); code != exitcodes.EnrollRefused || !errors.Is(err, tsnode.ErrNodeRevoked) || ctx.Err() != nil {
		t.Errorf("ConfirmGateway = %v (exit code %d), want ErrNodeRevoked as %d", err, code, exitcodes.EnrollRefused)
	}
}

// A device that loses its place while it waits is said to have none, and the wait
// again once it has one. A machine with no identity has no such word.
func TestAWaitWithNoAddressIsSaidToHaveNoPlace(t *testing.T) {
	for _, identity := range []state.Node{unprovenNode, {}} {
		t.Run("identity "+identity.NodeID, func(t *testing.T) {
			env, store := given(t)
			want := state.StateGatewayUnconfirmed
			if identity.NodeID != "" {
				want = state.StateNoPlace
				if err := store.SaveNode(identity); err != nil {
					t.Fatal(err)
				}
			}
			synctest.Test(t, func(t *testing.T) {
				ctx, cancel := context.WithCancel(t.Context())
				var placeless atomic.Bool
				done := make(chan error, 1)
				go func() {
					_, err := confirm(ctx, env, identity, func(context.Context) ([]netip.Addr, error) {
						if placeless.Load() {
							return nil, tsnode.ErrNoAddress
						}
						return nil, nil
					})
					done <- err
				}()
				says := func(want string) {
					t.Helper()
					time.Sleep(time.Minute)
					synctest.Wait()
					last, err := store.LoadStatus()
					if err != nil || last.State != want || time.Since(last.WrittenAt) > 30*time.Second {
						t.Errorf("the status = %+v, %v, want %s", last, err, want)
					}
				}
				says(state.StateGatewayUnconfirmed)
				placeless.Store(true)
				says(want)
				placeless.Store(false)
				says(state.StateGatewayUnconfirmed)
				cancel()
				<-done
			})
			if _, err := store.LoadStatus(); !state.IsNoStatus(err) {
				t.Errorf("the status after the wait: %v, want none as before", err)
			}
		})
	}
}

// A directory that is another program's by the time the wait ends is left alone.
func TestAWaitWritesNothingInADirectoryThatIsAnothers(t *testing.T) {
	env, store := given(t)
	synctest.Test(t, func(t *testing.T) {
		var passed atomic.Bool
		ctx, cancel := context.WithCancel(WithGatewayWait(t.Context(), GatewayWait{Passed: passed.Load}))
		done := make(chan error, 1)
		go func() {
			_, err := confirm(ctx, env, unprovenNode, none)
			done <- err
		}()
		time.Sleep(time.Second)
		synctest.Wait()
		passed.Store(true)
		if err := store.SaveStatus(state.Status{WrittenAt: time.Now(), Revision: 9}); err != nil {
			t.Fatal(err)
		}
		time.Sleep(5 * time.Minute)
		cancel()
		<-done
		if last, err := store.LoadStatus(); err != nil || last.Revision != 9 {
			t.Errorf("the other program's status = %+v, %v", last, err)
		}
	})
}

// A mark that is in the directory as this starts is taken away, and the file with it
// where the mark was all it held. Where the directory is another program's by then the
// mark is that one's, and stays.
func TestOnlyAMarkInItsOwnDirectoryIsTakenAway(t *testing.T) {
	for _, passed := range []bool{false, true} {
		env, store := given(t)
		aside, err := store.SetStatusAside()
		if err != nil {
			t.Fatal(err)
		}
		if err := aside.Mark(time.Now(), version.Connector, "", nil); err != nil {
			t.Fatal(err)
		}
		ctx := WithGatewayWait(t.Context(), GatewayWait{Passed: func() bool { return passed }})
		applied := state.Node{NodeID: "device", NodeCredential: "credential"}
		if got, err := ConfirmGateway(ctx, env, applied, nil); err != nil || got != env.GatewayAddr {
			t.Errorf("ConfirmGateway = %v, %v", got, err)
		}
		last, err := store.LoadStatus()
		if there := err == nil && last.State == state.StateGatewayUnconfirmed; there != passed || !passed && !state.IsNoStatus(err) {
			t.Errorf("another program's directory %t: the status is %+v, %v", passed, last, err)
		}
	}
}

// A device that is revoked while it waits ends with the code of one that is, whoever
// waits.
func TestAWaitOfARevokedDeviceEndsWithItsExitCode(t *testing.T) {
	env, _ := given(t)
	ctx, cancel := context.WithCancelCause(t.Context())
	cancel(tsnode.ErrNodeRevoked)
	_, err := confirm(ctx, env, unprovenNode, none)
	if code, _ := exitcodes.Of(err); code != exitcodes.EnrollRefused || !errors.Is(err, ErrGatewayUnconfirmed) {
		t.Errorf("confirm = %v (exit code %d), want %d", err, code, exitcodes.EnrollRefused)
	}
}

// A program that is killed while it waits puts nothing back: what it wrote stays,
// and goes stale. The next start takes it away.
func TestAWaitThatIsKilledLeavesAMarkThatGoesStale(t *testing.T) {
	const variable = "SIXNET_TEST_WAIT_IN"
	if dir := os.Getenv(variable); dir != "" {
		_, _ = confirm(context.Background(), Env{StateDir: dir, GatewayAddr: netip.MustParseAddrPort("[fd06:6e7:0:1::b]:443")}, state.Node{}, none)
		return
	}
	env, store := given(t)
	if err := store.SaveStatus(state.Status{WrittenAt: time.Now().Add(-time.Hour), Revision: 7, Update: &state.UpdateStatus{LatestVersion: "9.9.9"}}); err != nil {
		t.Fatal(err)
	}
	if err := store.SaveEnrollment(state.Enrollment{EnrollmentID: "enr-1", PreauthKey: "key", Nonce: "nonce", HeadURL: "https://head.example"}); err != nil {
		t.Fatal(err)
	}
	waits := exec.Command(os.Args[0], "-test.run=^"+t.Name()+"$")
	waits.Env = append(os.Environ(), variable+"="+store.Dir)
	if err := waits.Start(); err != nil {
		t.Fatal(err)
	}
	defer waits.Wait()
	defer waits.Process.Kill()
	for end := time.Now().Add(20 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		if last, err := store.LoadStatus(); err == nil && last.State == state.StateGatewayUnconfirmed {
			break
		}
		if time.Now().After(end) {
			t.Fatal("the program never said that it waits")
		}
	}
	if err := waits.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = waits.Wait()

	for after, stale := range map[time.Duration]bool{0: false, 2 * time.Minute: true} {
		got, err := status.Load(store, time.Now().Add(after))
		if err != nil || got.State != status.GatewayUnconfirmed || got.Stale != stale {
			t.Errorf("%s after the kill: %s, stale %t, %v", after, got.State, got.Stale, err)
		}
	}
	if update, err := store.LoadUpdate(); err != nil || update == nil || update.LatestVersion != "9.9.9" {
		t.Errorf("what the file said of a release is gone: %+v, %v", update, err)
	}
	env.GatewayInsecure = true
	node, _ := reached(t)
	node = tsnode.SeamedNaming(node, []netip.Addr{at("fd06:6e7:0:1::a")}, func() []netip.Addr { return []netip.Addr{env.GatewayAddr.Addr()} })
	if got, err := ConfirmGateway(t.Context(), env, state.Node{}, node); err != nil || got != env.GatewayAddr {
		t.Errorf("ConfirmGateway = %v, %v", got, err)
	}
	if last, err := store.LoadStatus(); !state.IsNoStatus(err) {
		t.Errorf("the killed program's mark is still there: %+v, %v", last, err)
	}
	if update, err := store.LoadUpdate(); err != nil || update == nil || update.LatestVersion != "9.9.9" {
		t.Errorf("what the file said of a release went with the mark: %+v, %v", update, err)
	}
}

// Only a node that has applied a document, and a connector built for development
// that is given a loopback address, go by the address they were given.
func TestWhoIsNotAskedToConfirmTheGateway(t *testing.T) {
	// A node whose network names nothing: whoever asks it waits.
	node, _ := reached(t)
	node = tsnode.SeamedNaming(node, []netip.Addr{at("fd06:6e7:0:1::a")}, func() []netip.Addr { return nil })
	overlay, loopback := netip.MustParseAddrPort("[fd06:6e7:0:1::b]:443"), netip.MustParseAddrPort("127.0.0.1:4006")
	for _, c := range []struct {
		name     string
		dev      bool
		identity state.Node
		gateway  netip.AddrPort
		want     error // nil is that the address given is answered
		code     int
	}{
		{"a document has been applied", false, state.Node{NodeID: "d", NodeCredential: "c", LastRevision: 0}, overlay, nil, 0},
		{"an identity and no document", false, unprovenNode, overlay, ErrGatewayUnconfirmed, 0},
		{"no identity", false, state.Node{}, overlay, ErrGatewayUnconfirmed, 0},
		{"a development build on loopback", true, state.Node{}, loopback, nil, 0},
		{"a development build on the overlay", true, state.Node{}, overlay, ErrGatewayUnconfirmed, 0},
		{"a release on loopback", false, state.Node{}, loopback, nil, exitcodes.Usage},
	} {
		t.Run(c.name, func(t *testing.T) {
			if c.dev {
				developmentBuild(t)
			}
			ctx, cancel := context.WithTimeout(t.Context(), 50*time.Millisecond)
			defer cancel()
			got, err := ConfirmGateway(ctx, Env{StateDir: t.TempDir(), GatewayAddr: c.gateway, GatewayInsecure: true}, c.identity, node)
			code, _ := exitcodes.Of(err)
			if code != c.code || !errors.Is(err, c.want) && code == 0 || err == nil && got != c.gateway {
				t.Errorf("ConfirmGateway = %v, %v (exit code %d), want %v and %d", got, err, code, c.want, c.code)
			}
		})
	}
}

// Two real nodes: the one given is another machine, which the network knows by a
// link's name. It hears nothing, and the exchange goes to the one the network
// names, which is what is then written down.
func TestMothershipGivesNoHopToAMachineTheNetworkDoesNotNameAsItsGateway(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()
	g := tsnodetest.GivenAnother(t, ctx)
	env := Env{StateDir: t.TempDir(), GatewayAddr: g.At, GatewayInsecure: true}

	short, stop := context.WithTimeout(ctx, time.Second)
	defer stop()
	if _, hop, err := Mothership(short, &env, state.Node{}, g.Node, g.Own); hop != nil || !errors.Is(err, ErrGatewayUnconfirmed) || !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("Mothership = %v, %v, want no hop and ErrGatewayUnconfirmed", hop, err)
	}
	g.Name("fd06:6e7:0:1::1")
	base, hop, err := Mothership(ctx, &env, state.Node{}, g.Node, g.Own)
	if err != nil {
		t.Fatal(err)
	}
	hop.CloseIdleConnections()
	if want := "http://[fd06:6e7:0:1::1]:443"; base != want || env.GatewayAddr != netip.MustParseAddrPort("[fd06:6e7:0:1::1]:443") {
		t.Errorf("Mothership = %s, with %s in the environment, want %s in both", base, env.GatewayAddr, want)
	}
	g.Silent()
}

func TestWhatAnEnrollmentRunsOutAtIsReadWhereItIsKnown(t *testing.T) {
	vars := map[string]string{
		VarHeadURL: "https://head.example", VarPreauthKey: "key", VarEnrollmentID: "enr", VarNonce: "nonce",
		VarGatewayAddr: "[fd06:6e7:0:1::1]:443", VarStateDir: t.TempDir(), VarHostname: "box",
	}
	lookup := func(name string) (string, bool) { value, ok := vars[name]; return value, ok }
	want := time.Date(2027, 1, 2, 10, 30, 0, 0, time.UTC)
	for value, want := range map[string]time.Time{"": {}, "2027-01-02T12:30:00+02:00": want, "in ten minutes": {}} {
		vars[VarExpiresAt] = value
		if env, err := ReadEnvOrRejoin(lookup); err != nil || env.ExpiresAt != want {
			t.Errorf("%s=%q: %v, %v, want %v", VarExpiresAt, value, env.ExpiresAt, err, want)
		}
		env, err := EnvFromEnrollment(state.Enrollment{HeadURL: "h", PreauthKey: "k", EnrollmentID: "e", Nonce: "n", ExpiresAt: value},
			EnrollmentOptions{StateDir: vars[VarStateDir], Hostname: "box"})
		if err != nil || env.ExpiresAt != want {
			t.Errorf("an enrollment that expires at %q: %v, %v, want %v", value, env.ExpiresAt, err, want)
		}
	}
	// Not by a node that comes back from its own state.
	vars[VarExpiresAt] = "2027-01-02T10:30:00Z"
	if err := (&state.Store{Dir: vars[VarStateDir]}).SaveNode(unprovenNode); err != nil {
		t.Fatal(err)
	}
	if env, err := ReadEnvOrRejoin(lookup); err != nil || !env.ExpiresAt.IsZero() {
		t.Errorf("a node with an identity: %v, %v, want none", env.ExpiresAt, err)
	}
}
