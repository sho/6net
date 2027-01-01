package tsnode

import (
	"fmt"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/sysenv"
)

// A program that embeds the node and has not set its PATH is told, and one that
// has is told nothing.
func TestAPathWithOtherDirectoriesIsSaid(t *testing.T) {
	t.Setenv("PATH", "/somebody/elses:/usr/bin")
	var said []string
	say := func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }
	sayPath(say)
	if len(said) != 1 || !strings.Contains(said[0], `["/somebody/elses"]`) || !strings.Contains(said[0], "sixnet.SettleEnvironment") {
		t.Fatalf("with another directory in PATH it said %q", said)
	}
	said = nil
	sysenv.FixPath()
	if sayPath(say); len(said) != 0 {
		t.Fatalf("with the system's PATH it said %q", said)
	}
}
