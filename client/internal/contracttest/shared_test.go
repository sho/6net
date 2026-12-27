package contracttest

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"
)

// The control plane's tests read their own copy of each of these files, under
// control/test/fixtures/connector. A copy that drifts is two contracts, so in
// a checkout that has both, they are the same bytes. The control plane's
// suite makes the same comparison from its side.
func TestSharedFixturesAreTheControlPlanesBytes(t *testing.T) {
	theirs := filepath.Join("..", "..", "..", "control", "test", "fixtures", "connector")
	if _, err := os.Stat(theirs); err != nil {
		t.Skip("this checkout has no control plane beside the client")
	}
	for _, name := range []string{"manifest_urls.json", "versions.json"} {
		mine, err := os.ReadFile(filepath.Join("testdata", "connector", name))
		if err != nil {
			t.Fatal(err)
		}
		other, err := os.ReadFile(filepath.Join(theirs, name))
		if os.IsNotExist(err) {
			t.Logf("the control plane has no %s yet", name)
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(mine, other) {
			t.Errorf("%s differs from control/test/fixtures/connector/%s", name, name)
		}
	}
}
