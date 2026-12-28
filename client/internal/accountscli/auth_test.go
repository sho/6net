package accountscli

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestAuthStoreSaveLoadClearAndPermissions(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	store := &AuthStore{Dir: dir}

	if _, err := store.Load(); !errors.Is(err, ErrNotLoggedIn) {
		t.Fatalf("empty Load() = %v, want ErrNotLoggedIn", err)
	}

	creds := Credentials{
		Origin:      "https://login.6net.io/",
		Token:       "6nc_supersecret_token_value",
		DeviceLabel: "laptop",
		NodeID:      "01950000-0000-7000-8000-000000000001",
	}
	if err := store.Save(creds); err != nil {
		t.Fatalf("Save: %v", err)
	}

	dirInfo, err := os.Stat(store.DirPath())
	if err != nil {
		t.Fatalf("stat accounts dir: %v", err)
	}
	if got := dirInfo.Mode().Perm(); got != 0o700 {
		t.Fatalf("accounts dir mode = %o, want 700", got)
	}

	fileInfo, err := os.Stat(store.Path())
	if err != nil {
		t.Fatalf("stat auth file: %v", err)
	}
	if got := fileInfo.Mode().Perm(); got != 0o600 {
		t.Fatalf("auth file mode = %o, want 600", got)
	}

	got, err := store.Load()
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if got.Origin != "https://login.6net.io" || got.Token != creds.Token || got.DeviceLabel != "laptop" || got.NodeID != creds.NodeID {
		t.Fatalf("loaded mismatch: %+v", got)
	}

	if err := store.Clear(); err != nil {
		t.Fatalf("Clear: %v", err)
	}
	if _, err := store.Load(); !errors.Is(err, ErrNotLoggedIn) {
		t.Fatalf("post-Clear Load() = %v, want ErrNotLoggedIn", err)
	}
	// Idempotent clear.
	if err := store.Clear(); err != nil {
		t.Fatalf("second Clear: %v", err)
	}
}

func TestAuthStoreTightensPreExistingLooseDir(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	store := &AuthStore{Dir: dir}
	if err := os.MkdirAll(store.DirPath(), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(store.DirPath(), 0o755); err != nil {
		t.Fatal(err)
	}

	if err := store.Save(Credentials{Origin: "https://login.6net.io", Token: "6nc_secret"}); err != nil {
		t.Fatalf("Save: %v", err)
	}
	di, err := os.Stat(store.DirPath())
	if err != nil {
		t.Fatal(err)
	}
	if got := di.Mode().Perm(); got != 0o700 {
		t.Fatalf("dir mode = %o, want 700", got)
	}
}

func TestAuthStoreRefusesLoosePermissionsAndSymlink(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	store := &AuthStore{Dir: dir}
	if err := store.Save(Credentials{Origin: "https://login.6net.io", Token: "6nc_secret_perm_check"}); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(store.Path(), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := store.Load(); err == nil {
		t.Fatal("accepted world-readable auth file")
	}

	// Symlink check.
	target := filepath.Join(t.TempDir(), "real.json")
	if err := os.WriteFile(target, []byte(`{"origin":"https://login.6net.io","token":"6nc_sym"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(store.Path()); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, store.Path()); err != nil {
		t.Fatal(err)
	}
	if _, err := store.Load(); err == nil {
		t.Fatal("accepted symlinked auth file")
	}
}

func TestAuthStoreRefusesSymlinkedAccountsDir(t *testing.T) {
	realTargetDir := t.TempDir()
	if err := os.Chmod(realTargetDir, 0o700); err != nil {
		t.Fatal(err)
	}
	targetAuth := filepath.Join(realTargetDir, authFileName)
	if err := os.WriteFile(targetAuth, []byte(`{"origin":"https://login.6net.io","token":"6nc_symdir"}`), 0o600); err != nil {
		t.Fatal(err)
	}

	stateDir := t.TempDir()
	store := &AuthStore{Dir: stateDir}
	if err := os.Symlink(realTargetDir, store.DirPath()); err != nil {
		t.Fatal(err)
	}

	if _, err := store.Load(); err == nil {
		t.Fatal("Load() accepted symlinked accounts/ directory")
	}
	if err := store.Save(Credentials{Origin: "https://login.6net.io", Token: "6nc_new_tok"}); err == nil {
		t.Fatal("Save() accepted symlinked accounts/ directory")
	}
	// Verify Save() did not overwrite the target file through the symlink.
	raw, err := os.ReadFile(targetAuth)
	if err != nil {
		t.Fatalf("target auth file missing: %v", err)
	}
	if strings.Contains(string(raw), "6nc_new_tok") {
		t.Fatal("Save() wrote through symlinked accounts/ directory")
	}
	if err := store.Clear(); err == nil {
		t.Fatal("Clear() accepted symlinked accounts/ directory")
	}
	if _, err := os.Stat(targetAuth); err != nil {
		t.Fatalf("Clear() deleted target file through symlinked accounts/ directory: %v", err)
	}
}

func TestCredentialsStringRedactsToken(t *testing.T) {
	const secret = "6nc_must_never_leak_123456"
	c := Credentials{Origin: "https://login.6net.io", Token: secret, DeviceLabel: "box"}
	for _, rendered := range []string{fmt.Sprint(c), fmt.Sprint(&c)} {
		if strings.Contains(rendered, secret) {
			t.Fatalf("token leaked in String(): %q", rendered)
		}
		if !strings.Contains(rendered, "REDACTED") {
			t.Fatalf("expected REDACTED in %q", rendered)
		}
	}
}

func TestOriginResolutionAndMismatchRefusal(t *testing.T) {
	got, err := ResolveOrigin("", "", "")
	if err != nil || got != DefaultOrigin {
		t.Fatalf("default ResolveOrigin = %q, %v", got, err)
	}
	got, err = ResolveOrigin("", "http://127.0.0.1:4000/", "")
	if err != nil || got != "http://127.0.0.1:4000" {
		t.Fatalf("env loopback ResolveOrigin = %q, %v", got, err)
	}
	if _, err := ResolveOrigin("http://login.6net.io", "", ""); err == nil {
		t.Fatal("accepted non-loopback HTTP origin")
	}

	creds := Credentials{Origin: "https://login.6net.io", Token: "6nc_tok"}
	if got, err := ResolveStoredOrigin(creds, "", ""); err != nil || got != "https://login.6net.io" {
		t.Fatalf("ResolveStoredOrigin default = %q, %v", got, err)
	}
	if got, err := ResolveStoredOrigin(creds, "https://login.6net.io:443/", ""); err != nil || got != "https://login.6net.io" {
		t.Fatalf("ResolveStoredOrigin equivalent = %q, %v", got, err)
	}
	if _, err := ResolveStoredOrigin(creds, "https://evil.example", ""); err == nil {
		t.Fatal("allowed sending token to a different accounts origin")
	}
}

// A login saved into a directory that was opened lands in that directory,
// whatever its name has come to lead to since it was opened.
func TestSaveInWritesInTheDirectoryThatWasOpened(t *testing.T) {
	base := t.TempDir()
	dir := filepath.Join(base, "state")
	decoy := filepath.Join(base, "decoy")
	for _, d := range []string{dir, decoy} {
		if err := os.Mkdir(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	opened, err := os.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer opened.Close()

	// The name is given to another directory after the open.
	moved := filepath.Join(base, "moved")
	if err := os.Rename(dir, moved); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(decoy, dir); err != nil {
		t.Fatal(err)
	}

	store := &AuthStore{Dir: dir}
	creds := Credentials{Origin: "https://login.6net.io", Token: "6nc_token", NodeID: "node-1", RemovedNodeID: "node-1"}
	if err := store.SaveIn(opened, creds); err != nil {
		t.Fatalf("SaveIn: %v", err)
	}
	if entries, err := os.ReadDir(decoy); err != nil || len(entries) != 0 {
		t.Fatalf("the directory the name now leads to holds %d entries, %v: the login went by the name", len(entries), err)
	}
	got, err := (&AuthStore{Dir: moved}).Load()
	if err != nil || got != creds {
		t.Fatalf("the directory that was opened holds %v, %v", got, err)
	}
	for path, mode := range map[string]os.FileMode{filepath.Join(moved, "accounts"): 0o700, filepath.Join(moved, "accounts", "auth.json"): 0o600} {
		if info, err := os.Lstat(path); err != nil || info.Mode().Perm() != mode {
			t.Fatalf("%s: %v, %v, want mode %o", path, info, err, mode)
		}
	}
	if entries, err := os.ReadDir(filepath.Join(moved, "accounts")); err != nil || len(entries) != 1 {
		t.Fatalf("the credentials directory holds %d entries, %v: want the one file", len(entries), err)
	}

	// Saved again, over what is there, and through nothing that is a link.
	creds.RemovedNodeID = ""
	if err := store.SaveIn(opened, creds); err != nil {
		t.Fatalf("SaveIn again: %v", err)
	}
	if got, err := (&AuthStore{Dir: moved}).Load(); err != nil || got != creds {
		t.Fatalf("saved again, the directory holds %v, %v", got, err)
	}
	if err := os.RemoveAll(filepath.Join(moved, "accounts")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(decoy, filepath.Join(moved, "accounts")); err != nil {
		t.Fatal(err)
	}
	if err := store.SaveIn(opened, creds); err == nil || !strings.Contains(err.Error(), "not a symlink") {
		t.Fatalf("SaveIn through a linked credentials directory = %v", err)
	}
	if entries, err := os.ReadDir(decoy); err != nil || len(entries) != 0 {
		t.Fatalf("a linked credentials directory was written through: %d entries, %v", len(entries), err)
	}
}

// A login is deleted from the directory it was read in. The name may lead
// somewhere else by the time the account has answered, to another account's
// directory with a login of its own, and that one is not this command's to
// delete.
func TestClearInDeletesInTheDirectoryThatWasOpened(t *testing.T) {
	base := t.TempDir()
	dir := filepath.Join(base, "state")
	other := filepath.Join(base, "other")
	for _, d := range []string{dir, other} {
		if err := os.Mkdir(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	mine := Credentials{Origin: "https://login.6net.io", Token: "6nc_mine"}
	theirs := Credentials{Origin: "https://login.6net.io", Token: "6nc_theirs"}
	if err := (&AuthStore{Dir: dir}).Save(mine); err != nil {
		t.Fatal(err)
	}
	if err := (&AuthStore{Dir: other}).Save(theirs); err != nil {
		t.Fatal(err)
	}
	opened, err := os.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer opened.Close()

	// The name is given to the other directory after the open.
	moved := filepath.Join(base, "moved")
	if err := os.Rename(dir, moved); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(other, dir); err != nil {
		t.Fatal(err)
	}

	store := &AuthStore{Dir: dir}
	if err := store.ClearIn(opened); err != nil {
		t.Fatalf("ClearIn: %v", err)
	}
	if got, err := (&AuthStore{Dir: other}).Load(); err != nil || got != theirs {
		t.Fatalf("the login in the directory the name now leads to is %v, %v: it was deleted by the name", got, err)
	}
	if _, err := (&AuthStore{Dir: moved}).Load(); !errors.Is(err, ErrNotLoggedIn) {
		t.Fatalf("the login in the directory that was opened: %v, want it deleted", err)
	}
	if _, err := os.Lstat(filepath.Join(moved, "accounts")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the emptied credentials directory is still there: %v", err)
	}

	// Nothing to delete is no error, and a credentials directory that is a
	// link is not deleted through.
	if err := store.ClearIn(opened); err != nil {
		t.Fatalf("ClearIn with nothing there: %v", err)
	}
	if err := os.Symlink(filepath.Join(other, "accounts"), filepath.Join(moved, "accounts")); err != nil {
		t.Fatal(err)
	}
	if err := store.ClearIn(opened); err == nil || !strings.Contains(err.Error(), "not a symlink") {
		t.Fatalf("ClearIn through a linked credentials directory = %v", err)
	}
	if got, err := (&AuthStore{Dir: other}).Load(); err != nil || got != theirs {
		t.Fatalf("a linked credentials directory was deleted through: %v, %v", got, err)
	}
	// A credentials directory that holds something else is left with it.
	if err := os.Remove(filepath.Join(moved, "accounts")); err != nil {
		t.Fatal(err)
	}
	if err := (&AuthStore{Dir: moved}).Save(mine); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(moved, "accounts", "notes"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := store.ClearIn(opened); err != nil {
		t.Fatalf("ClearIn beside another file: %v", err)
	}
	if entries, err := os.ReadDir(filepath.Join(moved, "accounts")); err != nil || len(entries) != 1 || entries[0].Name() != "notes" {
		t.Fatalf("the credentials directory holds %v, %v: want the other file and no login", entries, err)
	}
}
