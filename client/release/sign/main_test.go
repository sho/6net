package main

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/selfupdate"
)

const manifest = `{"product":"6net","latest_version":"0.4.0","checksums":{},"archives":{}}` + "\n"

// A key made for the test and thrown away, in the PEM openssl writes.
func newKey(t *testing.T) (ed25519.PublicKey, string) {
	t.Helper()
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(private)
	if err != nil {
		t.Fatal(err)
	}
	return public, string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}))
}

func TestWhatSignWritesIsWhatTheClientVerifies(t *testing.T) {
	public, keyPEM := newKey(t)
	other, _ := newKey(t)

	// The list a client holds through a rotation: an old key and this one.
	signature, err := sign([]byte(manifest), keyPEM, []ed25519.PublicKey{other, public})
	if err != nil {
		t.Fatal(err)
	}
	if err := selfupdate.Pinned(public)([]byte(manifest), signature); err != nil {
		t.Fatalf("the client refuses it: %v", err)
	}
	if err := selfupdate.Pinned(public)([]byte(manifest+" "), signature); err == nil {
		t.Fatal("the signature covers something other than the manifest's exact bytes")
	}
	// ed25519 signs the same bytes the same way, so a rerun of the release
	// workflow attaches the file it attached before.
	again, err := sign([]byte(manifest), keyPEM, []ed25519.PublicKey{public})
	if err != nil || string(again) != string(signature) {
		t.Fatalf("signing twice gave two signatures (%v)", err)
	}
}

func TestSignRefusesAKeyTheClientDoesNotTrust(t *testing.T) {
	_, keyPEM := newKey(t)
	other, _ := newKey(t)
	for name, trusted := range map[string][]ed25519.PublicKey{"an empty list": nil, "another key": {other}} {
		_, err := sign([]byte(manifest), keyPEM, trusted)
		if err == nil || !strings.Contains(err.Error(), "not one the client at this commit trusts") {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestSignRefusesWhatIsNotAManifestOrNotAKey(t *testing.T) {
	public, keyPEM := newKey(t)
	trusted := []ed25519.PublicKey{public}
	if _, err := sign([]byte(`{"product":"6net","latest_version":"v0.4.0"}`), keyPEM, trusted); err == nil {
		t.Error("signed a manifest the client would refuse to read")
	}

	ec, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(ec)
	if err != nil {
		t.Fatal(err)
	}
	for name, key := range map[string]string{
		"unset":          "",
		"not PEM":        "c2VjcmV0",
		"not PKCS#8":     string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: []byte("secret-bytes")})),
		"not ed25519":    string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})),
		"a public block": string(pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: der})),
	} {
		_, err := sign([]byte(manifest), key, trusted)
		if err == nil {
			t.Errorf("%s: signed", name)
			continue
		}
		// What is wrong with a key is said without any of the key.
		if key != "" && (strings.Contains(err.Error(), key) || strings.Contains(err.Error(), "secret")) {
			t.Errorf("%s: the error repeats the key: %v", name, err)
		}
	}
}

// The command as the workflow runs it, at this commit: the key comes from the
// environment, and with no key in the client's list it signs nothing and
// leaves no file.
func TestTheCommandSignsNothingWhileTheClientTrustsNoKey(t *testing.T) {
	if len(selfupdate.ReleaseKeys()) > 0 {
		t.Skip("a release key is compiled in")
	}
	_, keyPEM := newKey(t)
	t.Setenv(keyEnv, keyPEM)
	dir := t.TempDir()
	in, out := filepath.Join(dir, "manifest.json"), filepath.Join(dir, "manifest.json.sig")
	if err := os.WriteFile(in, []byte(manifest), 0644); err != nil {
		t.Fatal(err)
	}

	if err := run([]string{"sign", in, out}); err == nil || !strings.Contains(err.Error(), "not one the client at this commit trusts") {
		t.Fatalf("sign: %v", err)
	}
	if _, err := os.Stat(out); !os.IsNotExist(err) {
		t.Fatalf("a signature file was left behind: %v", err)
	}
	if err := run([]string{"verify", in, out}); err == nil {
		t.Fatal("verify passed with no key to verify against")
	}
	if err := run([]string{"sign", in}); err == nil || !strings.HasPrefix(err.Error(), "usage:") {
		t.Fatalf("a wrong invocation: %v", err)
	}
}

// check is the client's reader with no key in sight: what the workflow runs
// on the manifest a build has just written, on a pull request too.
func TestCheckSaysWhetherAClientWouldReadTheManifest(t *testing.T) {
	dir := t.TempDir()
	for name, tc := range map[string]struct {
		manifest string
		read     bool
	}{
		"as package.sh writes it": {manifest, true},
		"a field twice":           {`{"product":"6net","latest_version":"0.4.0","latest_version":"0.4.1"}`, false},
		"a field in another case": {`{"product":"6net","latest_version":"0.4.0","LATEST_VERSION":"0.4.1"}`, false},
		"no product":              {`{"latest_version":"0.4.0"}`, false},
	} {
		path := filepath.Join(dir, "manifest.json")
		if err := os.WriteFile(path, []byte(tc.manifest), 0644); err != nil {
			t.Fatal(err)
		}
		if err := run([]string{"check", path}); (err == nil) != tc.read {
			t.Errorf("%s: check = %v, want read %v", name, err, tc.read)
		}
	}
}
