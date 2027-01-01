package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/pbkdf2"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"os/exec"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/tsnode"
)

// What the gateway does last: it waits for the inbound door, and then its
// node is closed. The door itself is internal/gateway's to prove (Listen).

func TestDrainEndsTheContextAndThenWaitsForTheDoor(t *testing.T) {
	const lets = 150 * time.Millisecond

	var stopped atomic.Bool
	listening := make(chan struct{})

	// The door lets go only after it has been told to, as Listen does.
	stop := func() {
		if stopped.CompareAndSwap(false, true) {
			time.AfterFunc(lets, func() { close(listening) })
		}
	}

	var said []string
	began := time.Now()
	drain(stop, nil, 0, listening, 10*time.Second, func(format string, args ...any) {
		said = append(said, fmt.Sprintf(format, args...))
	})
	took := time.Since(began)

	if !stopped.Load() {
		t.Error("drain did not end the gateway's context")
	}
	if took < lets {
		t.Errorf("drain returned after %s, before the door had let go (%s)", took.Round(time.Millisecond), lets)
	}
	if took > 5*time.Second {
		t.Errorf("drain took %s with a door that let go after %s", took.Round(time.Millisecond), lets)
	}
	if len(said) != 0 {
		t.Errorf("drain said %q of a door that let go in time", said)
	}
}

func TestDrainLeavesADoorThatWillNotLetGoAtItsBound(t *testing.T) {
	const bound = 200 * time.Millisecond

	var said []string
	began := time.Now()
	drain(func() {}, nil, 0, make(chan struct{}), bound, func(format string, args ...any) {
		said = append(said, fmt.Sprintf(format, args...))
	})
	took := time.Since(began)

	if took < bound {
		t.Errorf("drain gave up after %s, before its bound of %s", took.Round(time.Millisecond), bound)
	}
	if took > bound+1500*time.Millisecond {
		t.Errorf("drain took %s with a bound of %s", took.Round(time.Millisecond), bound)
	}
	if len(said) != 1 || !strings.Contains(said[0], "inbound door still held connections") {
		t.Errorf("drain said %q of a door it gave up on, want one line that says so", said)
	}
}

// The leases are closed as soon as the gateway begins to stop, before the
// wait for the door: their close is a packet the node has to send, and the
// wait is what it has to send it in.
func TestDrainClosesTheLeasesBeforeItWaitsForTheDoor(t *testing.T) {
	var (
		stopped atomic.Bool
		order   []string
	)
	listening := make(chan struct{})

	drain(
		func() { stopped.Store(true); order = append(order, "context ended") },
		func() int {
			if !stopped.Load() {
				t.Error("the leases were closed before the gateway's context was ended")
			}
			order = append(order, "leases closed")
			time.AfterFunc(100*time.Millisecond, func() { close(listening) })
			return 0
		},
		0, listening, 10*time.Second, func(string, ...any) {},
	)

	select {
	case <-listening:
	default:
		t.Error("drain returned before the door had let go")
	}
	if got := strings.Join(order, ", "); got != "context ended, leases closed" {
		t.Errorf("drain did %q, want the context ended and then the leases closed", got)
	}
}

// With no lease open a stop is not slowed at all: the linger is for the
// close of a lease to leave the node, and there is none.
func TestDrainAddsNothingToAStopWithNoLeaseOpen(t *testing.T) {
	listening := make(chan struct{})
	close(listening)

	done := make(chan struct{})
	go func() {
		defer close(done)
		drain(func() {}, func() int { return 0 }, time.Hour, listening, time.Hour, func(string, ...any) {})
	}()

	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("a stop with no lease open and a door that had let go was still waiting 5 s on: the linger, or the door's bound, was added to it")
	}
}

// With a lease open the node stays up for the linger, though the door lets
// go at once; and no longer than the longer of the linger and the door: the
// linger runs from when the leases were closed, and is not added to the wait
// for the door.
func TestDrainKeepsTheNodeUpForTheLingerWhenALeaseWasOpen(t *testing.T) {
	const linger = 2 * time.Second

	for name, lets := range map[string]time.Duration{
		"the door lets go at once":           0,
		"the door lets go inside the linger": 3 * linger / 4,
		"the door lets go after the linger":  3 * linger / 2,
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			listening := make(chan struct{})
			began := time.Now()
			drain(
				func() { time.AfterFunc(lets, func() { close(listening) }) },
				func() int { return 3 },
				linger, listening, 10*time.Second, func(string, ...any) {},
			)
			took := time.Since(began)

			// Were the linger added to the wait for the door, the two cases
			// in which the door takes its time would be 3/4 of a linger and
			// a whole one over.
			want := max(linger, lets)
			if took < want {
				t.Errorf("the node was closed %s after the stop began, want no sooner than %s", took.Round(time.Millisecond), want)
			}
			if took > want+linger/2 {
				t.Errorf("the stop took %s, want about %s: the linger is not added to the wait for the door", took.Round(time.Millisecond), want)
			}
		})
	}
}

// aLease is a door with a lease open through it: its two ends, what asks the
// door for another, and what the gateway said.
type aLease struct {
	leases      *gateway.Lease
	caller, far net.Conn
	ask         func() *http.Response
	said        func() string
}

func openALease(t *testing.T) aLease {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	accepted := make(chan net.Conn, 1)
	go func() {
		conn, err := listener.Accept()
		if err == nil {
			accepted <- conn
		}
	}()

	const service = "0198f3c1-6f2a-7b3c-9d4e-5f6a7b8c9d0e"
	secret := []byte("a secret that is long enough to sign with")
	directory := &gateway.Services{}
	grants, err := tsnode.ParseGrants([]tsnode.ConfigGrant{{Org: "acme", Address: "fd06:6e7:0:1::1", Label: "gateway"}})
	if err != nil {
		t.Fatal(err)
	}
	directory.Apply(&config.Document{Leasable: []config.Service{
		{ID: service, Kind: "api", Org: "acme", Port: 4444, State: "approved", Address: "fd06:6e7:0:1::9"},
	}}, grants)

	var (
		mu   sync.Mutex
		said []string
	)
	cfg := gateway.Config{Secret: secret}
	leases := leaseDoor(cfg, directory, func(ctx context.Context, _ netip.Addr, _ netip.AddrPort) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "tcp", listener.Addr().String())
	}, func(format string, args ...any) {
		mu.Lock()
		defer mu.Unlock()
		said = append(said, fmt.Sprintf(format, args...))
	})
	api := httptest.NewServer(leases)
	t.Cleanup(api.Close)

	ask := func() *http.Response {
		t.Helper()
		request, err := http.NewRequest(http.MethodPost, api.URL+gateway.LeasePath, strings.NewReader(fmt.Sprintf(`{"node_service_id":%q}`, service)))
		if err != nil {
			t.Fatal(err)
		}
		// A bearer as the app makes one (gateway.VerifyLeaseBearer says how).
		key, err := pbkdf2.Key(sha256.New, string(secret), []byte("overlay gateway lease v1"), 1000, 32)
		if err != nil {
			t.Fatal(err)
		}
		payload := "lease:" + strconv.FormatInt(time.Now().Unix(), 10) + ":" + service
		mac := hmac.New(sha256.New, key)
		mac.Write([]byte(payload))
		request.Header.Set("Authorization", "Bearer "+base64.RawURLEncoding.EncodeToString([]byte(payload))+
			"."+base64.RawURLEncoding.EncodeToString(mac.Sum(nil)))
		response, err := http.DefaultClient.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		return response
	}

	response := ask()
	var answer struct {
		Host string `json:"host"`
		Port int    `json:"port"`
	}
	if err := json.NewDecoder(response.Body).Decode(&answer); err != nil || response.StatusCode != http.StatusOK {
		t.Fatalf("asking for a lease: %d, %v", response.StatusCode, err)
	}
	response.Body.Close()
	caller, err := net.DialTimeout("tcp", net.JoinHostPort(answer.Host, strconv.Itoa(answer.Port)), 2*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { caller.Close() })
	far := <-accepted
	t.Cleanup(func() { far.Close() })

	return aLease{leases: leases, caller: caller, far: far, ask: ask, said: func() string {
		mu.Lock()
		defer mu.Unlock()
		return strings.Join(said, "\n")
	}}
}

// What the gateway runs as it leaves is drain over its own leases: a lease
// that is open is closed at both ends, a lease asked for afterwards is
// refused, and the stop takes the linger and no more than the door's bound.
func TestLeaveClosesTheGatewaysOwnLeases(t *testing.T) {
	l := openALease(t)

	listening := make(chan struct{})
	close(listening)
	stopped := false
	began := time.Now()
	leave(func() { stopped = true }, l.leases, listening, func(string, ...any) {})
	took := time.Since(began)

	if !stopped {
		t.Error("the gateway's context was not ended")
	}
	if took < gateway.LeaseLinger || took > gateway.InboundGrace+time.Second {
		t.Errorf("leaving with a lease open took %s, want the linger of %s and no more than the door's bound of %s",
			took.Round(time.Millisecond), gateway.LeaseLinger, gateway.InboundGrace+time.Second)
	}
	for name, end := range map[string]net.Conn{"the caller's": l.caller, "the service's": l.far} {
		_ = end.SetReadDeadline(time.Now().Add(5 * time.Second))
		if _, err := end.Read(make([]byte, 1)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
			t.Errorf("%s end of the lease was still open after the gateway left: %v", name, err)
		}
	}
	if again := l.ask(); again.StatusCode != http.StatusServiceUnavailable {
		t.Errorf("a lease asked for after the gateway left was answered %d, want 503", again.StatusCode)
	}
	if said := l.said(); !strings.Contains(said, "1 lease(s) were open when this gateway began to stop") {
		t.Errorf("the gateway did not say that it closed its lease: %q", said)
	}
}

// A stop waits, inside its bound, for a caller whose answer had ended and that
// has not taken all of it, though it is still sending. It waits no longer than
// the bound for one that never does.
func TestLeaveWaitsForACallerToHaveAnAnswerThatEnded(t *testing.T) {
	const bound = gateway.InboundGrace + time.Second
	for name, reads := range map[string]bool{"one that takes it": true, "one that never does": false} {
		t.Run(name, func(t *testing.T) {
			l := openALease(t)
			_ = l.caller.(*net.TCPConn).SetReadBuffer(32 << 10)
			// macOS keeps a window of some hundreds of kilobytes whatever read
			// buffer it is asked for.
			long := 256 << 10
			if runtime.GOOS == "darwin" {
				long = 640 << 10
			}
			answer := bytes.Repeat([]byte("answer. "), long/8)
			if _, err := l.far.Write(answer); err != nil {
				t.Fatal(err)
			}
			_ = l.far.(*net.TCPConn).CloseWrite()
			time.Sleep(200 * time.Millisecond) // the gateway has taken all of it
			go func() { _, _ = io.Copy(l.caller, neverEnds{}) }()

			listening := make(chan struct{})
			close(listening)
			const later = 700 * time.Millisecond
			got := make(chan []byte, 1)
			if reads {
				time.AfterFunc(later, func() {
					_ = l.caller.SetReadDeadline(time.Now().Add(10 * time.Second))
					all, err := io.ReadAll(l.caller)
					// The caller is still sending, so it is reset once its
					// system has all of the answer and its end. macOS may tell
					// a read that comes after that of the reset.
					if runtime.GOOS == "darwin" && errors.Is(err, syscall.ECONNRESET) {
						t.Logf("the caller read %d bytes of %d and then a reset", len(all), len(answer))
						err = nil
					}
					if err != nil {
						t.Errorf("the caller's reading ended with %v, want the end of the stream", err)
					}
					got <- all
				})
			}
			began := time.Now()
			leave(func() {}, l.leases, listening, func(string, ...any) {})
			took := time.Since(began)

			if !reads {
				if took < bound*9/10 || took > bound+500*time.Millisecond {
					t.Errorf("leaving took %s with a caller that takes nothing, want the bound of %s", took.Round(time.Millisecond), bound)
				}
				return
			}
			if took < later || took > bound {
				t.Errorf("leaving took %s, want until the caller had its answer, which it began to read after %s", took.Round(time.Millisecond), later)
			}
			if all := <-got; !bytes.Equal(all, answer) {
				t.Errorf("the caller read %d bytes, want all %d", len(all), len(answer))
			}
		})
	}
}

type neverEnds struct{}

func (neverEnds) Read(b []byte) (int, error) { return len(b), nil }

// The linger the gateway uses is inside what the stop already allows the
// inbound door, so a stop with leases open is no longer than one whose door
// is slow to let go.
func TestTheLingerIsInsideTheStopsBound(t *testing.T) {
	if bound := gateway.InboundGrace + time.Second; gateway.LeaseLinger >= bound {
		t.Errorf("the linger is %s and the stop's bound is %s", gateway.LeaseLinger, bound)
	}
	if gateway.LeaseLinger <= 0 {
		t.Error("there is no linger: a lease's close is given no time to leave the node")
	}
}

// A gateway told to leave withdrawn connections open is told the same of
// its leases, and one that was not is not.
func TestTheOutboundDoorIsToldWhetherToLeaveWithdrawnLeasesOpen(t *testing.T) {
	for _, leave := range []bool{false, true} {
		cfg := gateway.Config{Secret: []byte("a secret")}
		cfg.Join.LeaveWithdrawnOpen = leave

		door := leaseDoor(cfg, &gateway.Services{}, nil, func(string, ...any) {})
		if door.LeaveWithdrawnOpen != leave {
			t.Errorf("told to leave withdrawn connections open: %t, and the outbound door was told %t", leave, door.LeaveWithdrawnOpen)
		}
	}
}

// The outbound door holds to the two settings the gateway was given, and
// says each one that was set. Given neither it holds to its own, and says
// nothing.
func TestTheOutboundDoorIsGivenTheSettingsTheGatewayWasGiven(t *testing.T) {
	var said []string
	say := func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }

	own := leaseDoor(gateway.Config{Secret: []byte("a secret")}, &gateway.Services{}, nil, say)
	if own.OrgSlots != 32 || own.Silence != 10*time.Minute {
		t.Errorf("a gateway given no setting holds one organization to %d slots and a lease to %s of going nowhere, want 32 and 10m",
			own.OrgSlots, own.Silence)
	}
	if len(said) != 0 {
		t.Errorf("a gateway given no setting said: %q", said)
	}

	cfg := gateway.Config{Secret: []byte("a secret"), LeaseOrgSlots: 48, LeaseSilence: 90 * time.Second}
	door := leaseDoor(cfg, &gateway.Services{}, nil, say)
	if door.OrgSlots != 48 || door.Silence != 90*time.Second {
		t.Errorf("a gateway given 48 slots and 90s holds its door to %d and %s", door.OrgSlots, door.Silence)
	}
	for _, want := range []string{
		"OVERLAY_LEASE_ORG_SLOTS is set: the leases to one organization's services may hold 48 of this gateway's lease slots",
		"OVERLAY_LEASE_SILENCE is set: a lease that goes nowhere for 1m30s is closed",
	} {
		if !slices.Contains(said, want) {
			t.Errorf("the gateway did not say %q. It said: %q", want, said)
		}
	}
}

// stoppingBound is the bound the stand-in gateway below waits for its door.
const stoppingBound = 700 * time.Millisecond

// TestAStandInGatewayThatStops is not a test. Started by the test below with
// GATEWAY_STOPS set, it is a process that takes signals as the gateway does
// (underSignals), holds what the gateway holds when it stops, in the order
// the gateway lets go of it (a node, and an inbound door that never lets go,
// which is the worst there is), and says what it does.
func TestAStandInGatewayThatStops(t *testing.T) {
	if os.Getenv("GATEWAY_STOPS") == "" {
		t.Skip("run by TestASecondSignalNeitherCutsTheStopShortNorSkipsTheNode")
	}

	say := func(format string, args ...any) { fmt.Printf(format+"\n", args...) }

	code := underSignals(func(ctx context.Context) int {
		defer say("node closed")

		ctx, stop := context.WithCancel(ctx)
		if os.Getenv("GATEWAY_STOPS") == "with a lease open" {
			// The other thing a stop waits for: a door that lets go at once,
			// and a lease whose close is given stoppingBound to leave.
			let := make(chan struct{})
			close(let)
			defer drain(stop, func() int { say("leases closed"); return 1 }, stoppingBound, let, time.Hour, say)
		} else {
			defer drain(stop, nil, 0, make(chan struct{}), stoppingBound, say)
		}

		say("running")
		<-ctx.Done()
		say("stopping")

		return 0
	})

	// One more, as the gateway's process ends.
	if err := syscall.Kill(os.Getpid(), syscall.SIGTERM); err != nil {
		say("sending SIGTERM: %v", err)
	}
	time.Sleep(100 * time.Millisecond)
	os.Exit(code)
}

// SIGTERM comes from something with a deadline, and what is impatient sends
// another, or SIGINT then SIGTERM. The second one must change nothing: the
// stop still ends at its bound, the node is still closed, and the exit code
// is still the gateway's own, also where another comes once the node is closed.
func TestASecondSignalNeitherCutsTheStopShortNorSkipsTheNode(t *testing.T) {
	type stopping struct {
		signals [2]syscall.Signal
		holds   string
	}
	var cases []stopping
	for _, holds := range []string{"a door that never lets go", "with a lease open"} {
		for _, signals := range [][2]syscall.Signal{
			{syscall.SIGTERM, syscall.SIGTERM},
			{syscall.SIGINT, syscall.SIGTERM},
			{syscall.SIGTERM, syscall.SIGINT},
		} {
			cases = append(cases, stopping{signals, holds})
		}
	}
	for _, c := range cases {
		signals := c.signals
		t.Run(fmt.Sprintf("%s then %s, %s", signals[0], signals[1], c.holds), func(t *testing.T) {
			command := exec.Command(os.Args[0], "-test.run=^TestAStandInGatewayThatStops$")
			command.Env = append(os.Environ(), "GATEWAY_STOPS="+c.holds)

			stdout, err := command.StdoutPipe()
			if err != nil {
				t.Fatalf("the stand-in's output: %v", err)
			}
			if err := command.Start(); err != nil {
				t.Fatalf("starting the stand-in: %v", err)
			}
			t.Cleanup(func() { command.Process.Kill() })

			lines := make(chan string, 16)
			go func() {
				defer close(lines)
				scanner := bufio.NewScanner(stdout)
				for scanner.Scan() {
					lines <- scanner.Text()
				}
			}()

			await := func(want string) {
				t.Helper()
				deadline := time.After(20 * time.Second)
				for {
					select {
					case line, open := <-lines:
						if !open {
							t.Fatalf("the stand-in ended without saying %q", want)
						}
						if line == want {
							return
						}
					case <-deadline:
						t.Fatalf("the stand-in did not say %q", want)
					}
				}
			}

			await("running")
			if err := command.Process.Signal(signals[0]); err != nil {
				t.Fatalf("sending %s: %v", signals[0], err)
			}
			began := time.Now()
			await("stopping")

			// Part-way through the wait for the door.
			time.Sleep(stoppingBound / 4)
			if err := command.Process.Signal(signals[1]); err != nil {
				t.Fatalf("sending %s: %v", signals[1], err)
			}

			await("node closed")
			took := time.Since(began)

			err = command.Wait()
			if err != nil {
				t.Errorf("the stand-in ended with %v, want exit code 0", err)
			}
			if took < stoppingBound {
				t.Errorf("the stop took %s: the second signal cut short a wait of %s", took.Round(time.Millisecond), stoppingBound)
			}
			if took > stoppingBound+10*time.Second {
				t.Errorf("the stop took %s with a bound of %s", took.Round(time.Millisecond), stoppingBound)
			}
		})
	}
}
