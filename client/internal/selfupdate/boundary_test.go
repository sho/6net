package selfupdate

import (
	"bytes"
	"os/exec"
	"strings"
	"testing"
)

// The library exports no updater. A product that embeds the client — the
// Gentility Connector is one — ships and updates its own binary, and must not
// gain a way to replace it by taking a newer client. So nothing under
// client/sixnet may import this package, directly or through anything else.
func TestTheLibraryDoesNotImportTheUpdater(t *testing.T) {
	const module = "github.com/sho/6net/client"
	const updater = module + "/internal/selfupdate"

	var stderr bytes.Buffer
	cmd := exec.Command("go", "list", "-deps", module+"/sixnet/...")
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("go list: %v\n%s", err, &stderr)
	}
	deps := strings.Fields(string(out))
	if len(deps) < 10 {
		t.Fatalf("go list named %d packages; it cannot have listed the library", len(deps))
	}
	listed := false
	for _, dep := range deps {
		if dep == updater {
			t.Fatalf("%s/sixnet/... imports %s", module, updater)
		}
		if dep == module+"/sixnet" {
			listed = true
		}
	}
	if !listed {
		t.Fatalf("go list did not name %s/sixnet", module)
	}

	// And the check can fail: the command that owns the updater does import it.
	out, err = exec.Command("go", "list", "-deps", module+"/cmd/6net").Output()
	if err != nil {
		t.Fatalf("go list: %v", err)
	}
	if !strings.Contains("\n"+string(out), "\n"+updater+"\n") {
		t.Fatalf("%s/cmd/6net does not import %s, so this test proves nothing", module, updater)
	}

	// The command a release ships has no way to be pointed at a test server:
	// the package that does that is compiled into tests alone.
	for _, testOnly := range []string{updater + "/sitetest", "net/http/httptest"} {
		if strings.Contains("\n"+string(out), "\n"+testOnly+"\n") {
			t.Fatalf("%s/cmd/6net links %s", module, testOnly)
		}
	}
}
