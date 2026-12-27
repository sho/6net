package selfupdate

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

const manifestJSON = `{
  "latest_version": "0.4.0",
  "checksums": {
    "linux/amd64": "1111111111111111111111111111111111111111111111111111111111111111"
  },
  "archives": {
    "linux/amd64": {
      "url": "https://releases.example/6net_0.4.0_linux_amd64.tar.gz",
      "sha256": "2222222222222222222222222222222222222222222222222222222222222222"
    }
  }
}
`

// Every key in these tests is made here and thrown away. No key is kept in
// the repository, and no test key is one a release build trusts.
func newKey(t *testing.T) (ed25519.PublicKey, ed25519.PrivateKey) {
	t.Helper()
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return public, private
}

func sign(private ed25519.PrivateKey, manifest string) []byte {
	return []byte(base64.StdEncoding.EncodeToString(ed25519.Sign(private, []byte(manifest))) + "\n")
}

// release serves a manifest and a signature over TLS and counts what is asked.
func release(t *testing.T, manifest string, signature []byte) (*httptest.Server, *atomic.Int32) {
	t.Helper()
	var asked atomic.Int32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked.Add(1)
		switch r.URL.Path {
		case "/manifest.json":
			w.Write([]byte(manifest))
		case "/manifest.json.sig":
			if signature == nil {
				http.NotFound(w, r)
				return
			}
			w.Write(signature)
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(server.Close)
	return server, &asked
}

func advert(server *httptest.Server, latest string) *state.UpdateStatus {
	return &state.UpdateStatus{LatestVersion: latest, ManifestURL: server.URL + "/manifest.json"}
}

func TestEveryCompiledKeyIsAKey(t *testing.T) {
	ReleaseKeys() // panics on an entry that is not one
	if (Compiled() == nil) != (len(releaseKeys) == 0) {
		t.Fatal("Compiled must be nil exactly when no key is compiled in")
	}
}

// The state this change ships in. Once the owner compiles a key in, this is
// no longer the state and the test stands aside.
func TestABuildWithNoKeyVerifiesAndFetchesNothing(t *testing.T) {
	if len(releaseKeys) > 0 {
		t.Skip("a release key is compiled in")
	}
	_, private := newKey(t)
	server, asked := release(t, manifestJSON, sign(private, manifestJSON))
	checker := Checker{Verify: Compiled(), HTTP: server.Client()}

	if _, err := checker.Manifest(t.Context(), server.URL+"/manifest.json"); !errors.Is(err, ErrCannotVerify) {
		t.Fatalf("Manifest: %v, want ErrCannotVerify", err)
	}
	notice, err := checker.Check(t.Context(), "0.3.4", advert(server, "0.3.9"))
	if err != nil {
		t.Fatal(err)
	}
	if notice.Verified || !notice.Available || notice.Latest != "0.3.9" {
		t.Fatalf("notice = %+v, want the control plane's 0.3.9, available and unverified", notice)
	}
	if asked.Load() != 0 {
		t.Fatalf("a build that cannot verify made %d request(s)", asked.Load())
	}
}

func TestASignedManifestIsBelievedOverTheControlPlane(t *testing.T) {
	public, private := newKey(t)
	server, _ := release(t, manifestJSON, sign(private, manifestJSON))
	checker := Checker{Verify: Pinned(public), HTTP: server.Client()}

	// The control plane says 9.9.9. The signed manifest says 0.4.0.
	notice, err := checker.Check(t.Context(), "0.3.4", advert(server, "9.9.9"))
	if err != nil {
		t.Fatal(err)
	}
	if !notice.Verified || !notice.Available || notice.Latest != "0.4.0" {
		t.Fatalf("notice = %+v, want the manifest's 0.4.0, available and verified", notice)
	}

	notice, err = checker.Check(t.Context(), "0.4.0", advert(server, "9.9.9"))
	if err != nil || notice.Available {
		t.Fatalf("notice = %+v, %v: 0.4.0 is not older than the manifest's 0.4.0", notice, err)
	}
}

// Rotation: the next key is compiled in one release ahead, so a client holds
// both and a manifest signed by either is a release.
func TestAManifestSignedByAnyListedKeyIsAccepted(t *testing.T) {
	oldPublic, oldPrivate := newKey(t)
	nextPublic, nextPrivate := newKey(t)
	verify := Pinned(oldPublic, nextPublic)

	for name, private := range map[string]ed25519.PrivateKey{"old": oldPrivate, "next": nextPrivate} {
		if err := verify([]byte(manifestJSON), sign(private, manifestJSON)); err != nil {
			t.Errorf("signed by the %s key: %v", name, err)
		}
	}
	_, stranger := newKey(t)
	if err := verify([]byte(manifestJSON), sign(stranger, manifestJSON)); err == nil {
		t.Error("a key that is not listed was accepted")
	}
}

func TestWhatIsNotASignedReleaseIsRefused(t *testing.T) {
	public, private := newKey(t)
	_, stranger := newKey(t)
	good := sign(private, manifestJSON)
	altered := strings.Replace(manifestJSON, "0.4.0", "0.4.1", 1)

	for name, tc := range map[string]struct {
		manifest  string
		signature []byte
		want      string
	}{
		"signed by another key":       {manifestJSON, sign(stranger, manifestJSON), "none of the 1 release key(s)"},
		"altered after signing":       {altered, good, "none of the 1 release key(s)"},
		"no signature published":      {manifestJSON, nil, "fetching the manifest's signature"},
		"signature is not base64":     {manifestJSON, []byte("not a signature"), "not an ed25519 signature"},
		"signature is the wrong size": {manifestJSON, []byte(base64.StdEncoding.EncodeToString([]byte("short"))), "not an ed25519 signature"},
		"signature is far too large":  {manifestJSON, []byte(strings.Repeat("A", signatureLimit+1)), "more than 1024 bytes"},
		"manifest is far too large":   {strings.Repeat(" ", manifestLimit+1), good, "more than 1048576 bytes"},
	} {
		t.Run(name, func(t *testing.T) {
			server, _ := release(t, tc.manifest, tc.signature)
			checker := Checker{Verify: Pinned(public), HTTP: server.Client()}
			_, err := checker.Manifest(t.Context(), server.URL+"/manifest.json")
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("Manifest: %v, want an error naming %q", err, tc.want)
			}
			notice, err := checker.Check(t.Context(), "0.3.4", advert(server, "0.4.0"))
			if err == nil || notice.Verified {
				t.Fatalf("Check: %+v, %v, want an error and nothing verified", notice, err)
			}
		})
	}
}

// A signature proves who made the manifest, not that it is well formed.
func TestASignedManifestMustStillBeWellFormed(t *testing.T) {
	public, private := newKey(t)
	for name, manifest := range map[string]string{
		"not JSON":             `latest_version: 0.4.0`,
		"no version":           `{"checksums":{}}`,
		"a tag, not a version": `{"latest_version":"v0.4.0"}`,
		"a short checksum":     `{"latest_version":"0.4.0","checksums":{"linux/amd64":"abc"}}`,
		"an http archive": `{"latest_version":"0.4.0","archives":{"linux/amd64":{"url":"http://releases.example/a.tar.gz",
			"sha256":"2222222222222222222222222222222222222222222222222222222222222222"}}}`,
	} {
		t.Run(name, func(t *testing.T) {
			server, _ := release(t, manifest, sign(private, manifest))
			checker := Checker{Verify: Pinned(public), HTTP: server.Client()}
			if _, err := checker.Manifest(t.Context(), server.URL+"/manifest.json"); err == nil {
				t.Fatal("accepted")
			}
		})
	}
}

func TestOnlyHTTPSIsFetched(t *testing.T) {
	public, private := newKey(t)
	var asked atomic.Int32
	plain := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked.Add(1)
		if strings.HasSuffix(r.URL.Path, ".sig") {
			w.Write(sign(private, manifestJSON))
			return
		}
		w.Write([]byte(manifestJSON))
	}))
	defer plain.Close()

	checker := Checker{Verify: Pinned(public)}
	for _, address := range []string{plain.URL + "/manifest.json", "file:///etc/passwd", "manifest.json", ""} {
		if _, err := checker.Manifest(t.Context(), address); err == nil || !strings.Contains(err.Error(), "the manifest address is not https://") {
			t.Errorf("Manifest(%q): %v, want a refusal", address, err)
		}
	}
	if asked.Load() != 0 {
		t.Fatalf("%d request(s) went to a server that is not https", asked.Load())
	}

	// And an https address that redirects to one that is not.
	redirecting := httptest.NewTLSServer(http.RedirectHandler(plain.URL+"/manifest.json", http.StatusFound))
	defer redirecting.Close()
	client := redirecting.Client()
	client.CheckRedirect = httpsRedirects
	checker.HTTP = client
	if _, err := checker.Manifest(t.Context(), redirecting.URL+"/manifest.json"); err == nil || !strings.Contains(err.Error(), "not https") {
		t.Fatalf("followed a redirect off https: %v", err)
	}
	if asked.Load() != 0 {
		t.Fatalf("%d request(s) went to a server that is not https", asked.Load())
	}
}

func TestAssess(t *testing.T) {
	for name, tc := range map[string]struct {
		running            string
		advertised         *state.UpdateStatus
		available, require bool
	}{
		"nothing advertised":      {"0.3.4", nil, false, false},
		"an empty block":          {"0.3.4", &state.UpdateStatus{}, false, false},
		"current":                 {"0.4.0", &state.UpdateStatus{LatestVersion: "0.4.0", MinVersion: "0.3.0"}, false, false},
		"behind":                  {"0.3.4", &state.UpdateStatus{LatestVersion: "0.4.0", MinVersion: "0.3.0"}, true, false},
		"ahead":                   {"0.5.0", &state.UpdateStatus{LatestVersion: "0.4.0"}, false, false},
		"below the floor":         {"0.2.9", &state.UpdateStatus{LatestVersion: "0.4.0", MinVersion: "0.3.0"}, true, true},
		"floor and no latest":     {"0.2.9", &state.UpdateStatus{MinVersion: "0.3.0"}, false, true},
		"not a release build":     {"unreleased", &state.UpdateStatus{LatestVersion: "0.4.0", MinVersion: "0.3.0"}, false, false},
		"latest is not a version": {"0.3.4", &state.UpdateStatus{LatestVersion: "newest"}, false, false},
	} {
		notice := Assess(tc.running, tc.advertised)
		if notice.Available != tc.available || notice.Required != tc.require || notice.Verified {
			t.Errorf("%s: %+v, want available %v, required %v, never verified", name, notice, tc.available, tc.require)
		}
	}
}

func TestCheckStopsWhenTheContextDoes(t *testing.T) {
	public, private := newKey(t)
	server, _ := release(t, manifestJSON, sign(private, manifestJSON))
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	checker := Checker{Verify: Pinned(public), HTTP: server.Client()}
	if _, err := checker.Manifest(ctx, server.URL+"/manifest.json"); !errors.Is(err, context.Canceled) {
		t.Fatalf("Manifest: %v, want context.Canceled", err)
	}
}
