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
		Origin:      "https://account.6net.io/",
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
	if got.Origin != "https://account.6net.io" || got.Token != creds.Token || got.DeviceLabel != "laptop" || got.NodeID != creds.NodeID {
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

	if err := store.Save(Credentials{Origin: "https://account.6net.io", Token: "6nc_secret"}); err != nil {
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
	if err := store.Save(Credentials{Origin: "https://account.6net.io", Token: "6nc_secret_perm_check"}); err != nil {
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
	if err := os.WriteFile(target, []byte(`{"origin":"https://account.6net.io","token":"6nc_sym"}`), 0o600); err != nil {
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

func TestCredentialsStringRedactsToken(t *testing.T) {
	const secret = "6nc_must_never_leak_123456"
	c := Credentials{Origin: "https://account.6net.io", Token: secret, DeviceLabel: "box"}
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
	if _, err := ResolveOrigin("http://account.6net.io", "", ""); err == nil {
		t.Fatal("accepted non-loopback HTTP origin")
	}

	creds := Credentials{Origin: "https://account.6net.io", Token: "6nc_tok"}
	if got, err := ResolveStoredOrigin(creds, "", ""); err != nil || got != "https://account.6net.io" {
		t.Fatalf("ResolveStoredOrigin default = %q, %v", got, err)
	}
	if got, err := ResolveStoredOrigin(creds, "https://account.6net.io:443/", ""); err != nil || got != "https://account.6net.io" {
		t.Fatalf("ResolveStoredOrigin equivalent = %q, %v", got, err)
	}
	if _, err := ResolveStoredOrigin(creds, "https://evil.example", ""); err == nil {
		t.Fatal("allowed sending token to a different accounts origin")
	}
}
