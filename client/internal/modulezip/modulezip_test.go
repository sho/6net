package modulezip

import (
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/mod/zip"
)

// Every file of the module is one Go will put in the module's zip, or one it
// leaves out by its own rules (a nested module, a vendor directory).
func TestTheModuleCanBePackaged(t *testing.T) {
	root, err := filepath.Abs(filepath.Join("..", ".."))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(root, "go.mod")); err != nil {
		t.Fatalf("%s is not the module's root: %v", root, err)
	}
	checked, err := zip.CheckDir(root)
	if err != nil {
		t.Fatalf("Go will not package this module: %v", err)
	}
	for _, refused := range checked.Invalid {
		t.Errorf("Go refuses %s in a module: %v", refused.Path, refused.Err)
	}
	if checked.SizeError != nil {
		t.Errorf("Go refuses a module of this size: %v", checked.SizeError)
	}
	if len(checked.Valid) == 0 {
		t.Error("no file of the module was checked")
	}
}
