package main

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/gateway"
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
		time.Hour, listening, 10*time.Second, func(string, ...any) {},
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

	began := time.Now()
	drain(func() {}, func() int { return 0 }, time.Hour, listening, time.Hour, func(string, ...any) {})

	if took := time.Since(began); took > 5*time.Second {
		t.Errorf("a stop with no lease open and a door that had let go took %s", took.Round(time.Millisecond))
	}
}

// With a lease open the node stays up for the linger, though the door lets
// go at once; and no longer than the longer of the linger and the door.
func TestDrainKeepsTheNodeUpForTheLingerWhenALeaseWasOpen(t *testing.T) {
	const linger = 400 * time.Millisecond

	for name, lets := range map[string]time.Duration{
		"the door lets go at once":           0,
		"the door lets go inside the linger": linger / 2,
		"the door lets go after the linger":  2 * linger,
	} {
		t.Run(name, func(t *testing.T) {
			listening := make(chan struct{})
			began := time.Now()
			drain(
				func() { time.AfterFunc(lets, func() { close(listening) }) },
				func() int { return 3 },
				linger, listening, 10*time.Second, func(string, ...any) {},
			)
			took := time.Since(began)

			want := max(linger, lets)
			if took < want {
				t.Errorf("the node was closed %s after the stop began, want no sooner than %s", took.Round(time.Millisecond), want)
			}
			if took > want+3*time.Second {
				t.Errorf("the stop took %s, want about %s: the linger is not added to the wait for the door", took.Round(time.Millisecond), want)
			}
		})
	}
}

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

	os.Exit(underSignals(func(ctx context.Context) int {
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
	}))
}

// SIGTERM comes from something with a deadline, and what is impatient sends
// another, or SIGINT then SIGTERM. The second one must change nothing: the
// stop still ends at its bound, the node is still closed, and the exit code
// is still the gateway's own.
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
