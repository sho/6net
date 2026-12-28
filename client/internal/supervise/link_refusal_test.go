package supervise

import (
	"errors"
	"strings"
	"syscall"
	"testing"
)

// The two refusals for a link in the state directory say which link, and
// what clears it. A link's name is somebody's to choose: it is printed
// quoted, and a line break or a terminal's escape in it reaches nobody's
// screen as one.
func TestARefusalForALinkNamesItQuotedAndSaysWhatClearsIt(t *testing.T) {
	const (
		dir  = "/var/lib/6net"
		evil = "node\n.json\x1b[2J"
	)
	plain := func(t *testing.T, err error) string {
		t.Helper()
		text := err.Error()
		if strings.ContainsAny(text, "\n\x1b") {
			t.Errorf("the link's name is printed as it is:\n%q", text)
		}
		return text
	}
	has := func(t *testing.T, text string, pieces ...string) {
		t.Helper()
		for _, piece := range pieces {
			if !strings.Contains(text, piece) {
				t.Errorf("the refusal has no %q:\n%s", piece, text)
			}
		}
	}

	t.Run("one that cannot be followed", func(t *testing.T) {
		err := unfollowedLink(&linkError{dir + "/" + evil, syscall.ELOOP}, 812, dir, "6net-connector")
		if !errors.Is(err, syscall.ELOOP) {
			t.Errorf("the refusal does not carry what stopped the walk: %v", err)
		}
		text := plain(t, err)
		has(t, text, "process 812", "the state directory "+dir+" has a link in it", `"/var/lib/6net/node\n.json\x1b[2J"`,
			"A restart does not change that", "in place of the link", "`systemctl stop 6net-connector`", "run this again")
		if strings.Contains(text, "systemctl restart") || strings.Contains(text, "was not restarted") {
			t.Errorf("the refusal blames a unit that was changed, or says to restart:\n%s", text)
		}
	})
	t.Run("one that leads the daemon elsewhere", func(t *testing.T) {
		text := plain(t, linkLeadsApart(difference{place: evil, link: evil}, 812, dir, "6net-connector"))
		has(t, text, "process 812", "the state directory "+dir+" has a link in it", `"/var/lib/6net/node\n.json\x1b[2J"`,
			"PrivateTmp", "A restart changes none of that", "in place of the link", "`systemctl stop 6net-connector`",
			"If the unit was changed and loaded", "`systemctl restart 6net-connector`")
		if strings.Contains(text, "what the daemon has at") {
			t.Errorf("a difference at the link itself names a place under it:\n%s", text)
		}
	})
	t.Run("one that leads to a directory with something else under it", func(t *testing.T) {
		text := plain(t, linkLeadsApart(difference{place: "certs/tmp/" + evil, link: "certs"}, 812, dir, "6net-connector"))
		has(t, text, `has a link in it, "/var/lib/6net/certs",`, `what the daemon has at "/var/lib/6net/certs/tmp/node\n.json\x1b[2J" is not what is found there here`)
	})
}
