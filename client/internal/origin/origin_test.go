package origin

import (
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/version"
)

func TestTrustRules(t *testing.T) {
	for _, s := range []string{"https://control.example", "http://localhost:5000", "http://127.0.0.1", "http://[::1]"} {
		if got, err := Normalize(s); err != nil || got != s {
			t.Errorf("invalid result %q %v", got, err)
		}
	}
	for _, s := range []string{"http://remote.example", "http://dev.localhost", "http://localhost.example", "https://a:secret@example", "https://example/?secret", "https://example/path", "https://:443", "secret"} {
		if _, err := Normalize(s); err == nil || strings.Contains(err.Error(), "secret") {
			t.Errorf("bad refusal %v", err)
		}
	}
	old := version.Connector
	defer func() { version.Connector = old }()
	version.Connector = "dev"
	if _, err := Normalize("http://dev.localhost"); err != nil {
		t.Error(err)
	}
}
