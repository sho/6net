package exitcodes_test

import (
	"errors"
	"fmt"
	"testing"

	"github.com/sho/6net/client/sixnet/exitcodes"
)

func TestExitCodesWrapAndOf(t *testing.T) {
	base := errors.New("bad input")
	wrapped := exitcodes.Wrap(exitcodes.Usage, base)
	if !errors.Is(wrapped, base) {
		t.Fatal("wrapped error does not unwrap to base")
	}
	code, fatal := exitcodes.Of(fmt.Errorf("outer: %w", wrapped))
	if !fatal || code != exitcodes.Usage {
		t.Fatalf("Of = (%d, %v), want (%d, true)", code, fatal, exitcodes.Usage)
	}
	if code, fatal := exitcodes.Of(base); fatal || code != 0 {
		t.Fatalf("plain error Of = (%d, %v), want (0, false)", code, fatal)
	}
	// Verify exported constants stay stable.
	if exitcodes.OK != 0 || exitcodes.Failure != 1 || exitcodes.Usage != 2 ||
		exitcodes.EnrollRefused != 3 || exitcodes.MaterialExpired != 4 ||
		exitcodes.CapverTooOld != 5 || exitcodes.Restart != 70 || exitcodes.Temporary != 75 {
		t.Fatal("unexpected exit code constant value")
	}
}
