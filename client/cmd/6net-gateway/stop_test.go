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
	drain(stop, listening, 10*time.Second, func(format string, args ...any) {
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
	drain(func() {}, make(chan struct{}), bound, func(format string, args ...any) {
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
		defer drain(stop, make(chan struct{}), stoppingBound, say)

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
	for _, signals := range [][2]syscall.Signal{
		{syscall.SIGTERM, syscall.SIGTERM},
		{syscall.SIGINT, syscall.SIGTERM},
		{syscall.SIGTERM, syscall.SIGINT},
	} {
		t.Run(fmt.Sprintf("%s then %s", signals[0], signals[1]), func(t *testing.T) {
			command := exec.Command(os.Args[0], "-test.run=^TestAStandInGatewayThatStops$")
			command.Env = append(os.Environ(), "GATEWAY_STOPS=1")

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
