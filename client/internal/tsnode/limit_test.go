package tsnode

import (
	"fmt"
	"slices"
	"sync"
	"testing"
	"time"
)

// What is held back is counted, and the count is said when lines of that kind
// are written again. The proxy and the shares rely on it: a client or a peer
// decides how many lines there would be, and the log still says how many
// there were.
func TestRateLimitSaysHowManyLinesItHeldBack(t *testing.T) {
	var mu sync.Mutex
	var lines []string
	limited := RateLimit(func(format string, args ...any) {
		mu.Lock()
		defer mu.Unlock()
		lines = append(lines, fmt.Sprintf(format, args...))
	}, 200*time.Millisecond, 5, 10)

	for i := range 40 {
		limited("refused %d", i)
	}
	mu.Lock()
	first := slices.Clone(lines)
	mu.Unlock()
	want := []string{"refused 0", "refused 1", "refused 2", "refused 3", "refused 4", `[RATELIMIT] format("refused %d")`}
	if !slices.Equal(first, want) {
		t.Fatalf("forty lines of a kind were written as %q, want %q", first, want)
	}

	// Two more may be written once there is room for two.
	time.Sleep(600 * time.Millisecond)
	limited("refused %d", 40)
	mu.Lock()
	defer mu.Unlock()
	want = append(want, `[RATELIMIT] format("refused %d") (35 dropped)`, "refused 40")
	if !slices.Equal(lines, want) {
		t.Fatalf("the next line of that kind was written as %q, want %q", lines[len(first):], want[len(first):])
	}
}
