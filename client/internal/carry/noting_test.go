package carry

import (
	"net"
	"sync/atomic"
	"testing"
	"time"
)

// The end of the peer's stream is noted once, though the program takes no more
// of it, and neither the peer's break nor the program's end is.
func TestThePeersEndIsNoted(t *testing.T) {
	for name, c := range map[string]struct {
		does func(t *testing.T, program, peer *net.TCPConn)
		want int32
	}{
		"the peer finishes": {func(t *testing.T, program, peer *net.TCPConn) {
			finishes(t, peer)
			isEnded(t, "the program", program, "")
			says(t, program, "an answer")
			_ = program.Close()
		}, 1},
		"the peer breaks": {func(t *testing.T, _, peer *net.TCPConn) { breaks(t, peer) }, 0},
		"the program finishes, and the peer breaks": {func(t *testing.T, program, peer *net.TCPConn) {
			finishes(t, program)
			isEnded(t, "the peer", peer, "")
			breaks(t, peer)
		}, 0},
	} {
		t.Run(name, func(t *testing.T) {
			program, here := pair(t)
			peer, there := pair(t)
			var noted atomic.Int32
			over := make(chan struct{})
			go func() {
				defer close(over)
				Noting(t.Context(), here, there, nil, Linger, func() { noted.Add(1) })
			}()
			c.does(t, program, peer)
			soon(t, over)
			if got := noted.Load(); got != c.want {
				t.Errorf("it was noted %d times, want %d", got, c.want)
			}
		})
	}
	t.Run("the program refuses, and the peer finishes", func(t *testing.T) {
		_, here := pair(t)
		peer, there := pair(t)
		var noted atomic.Int32
		over := make(chan struct{})
		go func() {
			defer close(over)
			Noting(t.Context(), refusing{here}, there, nil, Linger, func() { noted.Add(1) })
		}()
		says(t, peer, "a request")
		finishes(t, peer)
		for deadline := time.Now().Add(10 * time.Second); noted.Load() != 1; time.Sleep(time.Millisecond) {
			if time.Now().After(deadline) {
				t.Fatalf("it was noted %d times, want 1", noted.Load())
			}
		}
		_ = here.Close()
		_ = peer.Close()
		soon(t, over)
	})
}
