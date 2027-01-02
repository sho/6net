package tsnode

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A first join in interface mode is refused where there is no IPv6 to join with,
// and says what is wrong, that nothing was spent, and what to do. Any other start
// goes on, and where there is IPv6 so does that one.
func TestAFirstJoinIsRefusedWithoutIPv6(t *testing.T) {
	off := errors.New("turned off by the test")
	was := checkIPv6
	t.Cleanup(func() { checkIPv6 = was })
	checkIPv6 = func() error { return off }

	joined, unfinished := t.TempDir(), t.TempDir()
	if err := errors.Join(
		os.WriteFile(filepath.Join(joined, stateFile), []byte("{}"), 0o600),
		// What a join that ended before the engine had anything to write leaves.
		os.WriteFile(filepath.Join(unfinished, stateFile), nil, 0o600),
	); err != nil {
		t.Fatal(err)
	}
	for what, tc := range map[string]struct {
		opts    Options
		refused bool
	}{
		"a first join": {Options{AuthKey: "secret-key", Dir: filepath.Join(joined, "none")}, true},
		"one again, of which nothing was written": {Options{AuthKey: "secret-key", Dir: unfinished}, true},
		"one again, with the engine's state":      {Options{AuthKey: "secret-key", Dir: joined}, false},
		"a key at every start":                    {Options{AuthKey: "secret-key", Dir: unfinished, RanOnInterface: true}, false},
		"a rejoin":                                {Options{Dir: joined}, false},
	} {
		err := needIPv6(tc.opts)
		if errors.Is(err, ErrNoIPv6) != tc.refused || (err != nil) != tc.refused {
			t.Errorf("%s: %v, want it refused: %t", what, err, tc.refused)
		}
		if err == nil {
			continue
		}
		if !errors.Is(err, off) || strings.Contains(err.Error(), "secret") {
			t.Errorf("%s: %v, want the reason in it and no key", what, err)
		}
		for _, want := range []string{"interface mode is refused", "IPv6 cannot be used", "Nothing was asked of the head", "the enrollment is unspent", "Make this system's IPv6 usable and join again", "join with --userspace", "`6net serve --userspace` every time after"} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("%s: the refusal does not say %q: %v", what, want, err)
			}
		}
	}
	checkIPv6 = func() error { return nil }
	if err := needIPv6(Options{AuthKey: "secret-key", Dir: unfinished}); err != nil {
		t.Errorf("a first join where there is IPv6 = %v", err)
	}
}
