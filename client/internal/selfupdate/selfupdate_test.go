package selfupdate

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/sho/6net/client/internal/selfupdate/sitetest"
	"github.com/sho/6net/client/internal/state"
)

const manifestJSON = `{
  "product": "6net",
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
func release(t *testing.T, manifest string, signature []byte) (*sitetest.Site, *atomic.Int32) {
	t.Helper()
	var asked atomic.Int32
	server := sitetest.Named(t, "releases.test", true, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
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
	return server, &asked
}

func advertised(server *sitetest.Site, latest string) *state.UpdateStatus {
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
	notice, err := checker.Check(t.Context(), "0.3.4", advertised(server, "0.3.9"))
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
	notice, err := checker.Check(t.Context(), "0.3.4", advertised(server, "9.9.9"))
	if err != nil {
		t.Fatal(err)
	}
	if !notice.Verified || !notice.Available || notice.Latest != "0.4.0" {
		t.Fatalf("notice = %+v, want the manifest's 0.4.0, available and verified", notice)
	}

	notice, err = checker.Check(t.Context(), "0.4.0", advertised(server, "9.9.9"))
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
			notice, err := checker.Check(t.Context(), "0.3.4", advertised(server, "0.4.0"))
			if err == nil || notice.Verified {
				t.Fatalf("Check: %+v, %v, want an error and nothing verified", notice, err)
			}
		})
	}
}

// A signature proves who made the manifest, not that it is well formed. And
// a manifest is read strictly: the release workflow checks its manifests with
// jq, which takes the last of two fields with one name and tells fields apart
// by case, so a reader that did either differently could be shown the same
// signed bytes and take another release from them.
func TestASignedManifestMustStillBeWellFormed(t *testing.T) {
	public, private := newKey(t)
	const sum = `"2222222222222222222222222222222222222222222222222222222222222222"`
	archive := func(address string) string {
		return `{"product":"6net","latest_version":"0.4.0","archives":{"linux/amd64":{"url":"` + address + `","sha256":` + sum + `}}}`
	}
	for name, tc := range map[string]struct{ manifest, want string }{
		"not JSON":               {`latest_version: 0.4.0`, "not well formed"},
		"not an object":          {`["6net","0.4.0"]`, "not well formed"},
		"no version":             {`{"product":"6net","checksums":{}}`, "names no release version"},
		"a tag, not a version":   {`{"product":"6net","latest_version":"v0.4.0"}`, "names no release version"},
		"escapes in the version": {`{"product":"6net","latest_version":"0.4.0+\u001b[2K"}`, "names no release version"},
		"a short checksum":       {`{"product":"6net","latest_version":"0.4.0","checksums":{"linux/amd64":"abc"}}`, "is not a SHA-256"},
		"no product":             {`{"latest_version":"0.4.0"}`, "not a 6net release's"},
		"another product":        {`{"product":"other","latest_version":"0.4.0"}`, "not a 6net release's"},
		"a version twice":        {`{"product":"6net","latest_version":"0.4.0","latest_version":"0.3.0"}`, `"latest_version" appears twice`},
		"a product twice":        {`{"product":"other","product":"6net","latest_version":"0.4.0"}`, `"product" appears twice`},
		"a platform twice": {`{"product":"6net","latest_version":"0.4.0","checksums":{"linux/amd64":` + sum + `,"linux/amd64":` + sum + `}}`,
			`"linux/amd64" appears twice`},
		"a field in another case": {`{"product":"6net","latest_version":"0.3.0","LATEST_VERSION":"0.4.0"}`, `no field "LATEST_VERSION"`},
		"only in another case":    {`{"product":"6net","Latest_Version":"0.4.0"}`, `no field "Latest_Version"`},
		"an unknown field":        {`{"product":"6net","latest_version":"0.4.0","min_version":"0.1.0"}`, `no field "min_version"`},
		"an unknown archive field": {`{"product":"6net","latest_version":"0.4.0","archives":{"linux/amd64":{"url":"https://releases.example/a.tar.gz","sha256":` + sum + `,"mirror":"x"}}}`,
			`no field "mirror"`},
		"an archive field in another case": {`{"product":"6net","latest_version":"0.4.0","archives":{"linux/amd64":{"URL":"https://releases.example/a.tar.gz","sha256":` + sum + `}}}`,
			`no field "URL"`},
		"a version that is a number": {`{"product":"6net","latest_version":4}`, "not text"},
		"a version that is null":     {`{"product":"6net","latest_version":null}`, "not text"},
		"checksums that are a list":  {`{"product":"6net","latest_version":"0.4.0","checksums":[]}`, "not well formed"},
		"something after it":         {`{"product":"6net","latest_version":"0.4.0"} {"product":"6net","latest_version":"9.9.9"}`, "something follows"},
		"an http archive":            {archive("http://releases.example/a.tar.gz"), "not https://HOST"},
		"an archive at an address":   {archive("https://169.254.169.254/a.tar.gz"), "not https://HOST"},
		"an archive on this machine": {archive("https://127.0.0.1:8443/a.tar.gz"), "not https://HOST"},
		"an archive with a password": {archive("https://user:pass@releases.example/a.tar.gz"), "not https://HOST"},
		"an archive with a query":    {archive("https://releases.example/a.tar.gz?token=1"), "not https://HOST"},
	} {
		t.Run(name, func(t *testing.T) {
			server, _ := release(t, tc.manifest, sign(private, tc.manifest))
			checker := Checker{Verify: Pinned(public), HTTP: server.Client()}
			_, err := checker.Manifest(t.Context(), server.URL+"/manifest.json")
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("Manifest: %v, want a refusal naming %q", err, tc.want)
			}
		})
	}

	// And the manifest package.sh writes is read whole.
	manifest, err := ParseManifest([]byte(manifestJSON))
	if err != nil {
		t.Fatal(err)
	}
	if manifest.Product != "6net" || manifest.LatestVersion != "0.4.0" ||
		manifest.Checksums["linux/amd64"] != strings.Repeat("1", 64) ||
		manifest.Archives["linux/amd64"] != (Archive{"https://releases.example/6net_0.4.0_linux_amd64.tar.gz", strings.Repeat("2", 64)}) {
		t.Fatalf("read %+v", manifest)
	}
}

func TestOnlyHTTPSIsFetched(t *testing.T) {
	public, private := newKey(t)
	var asked atomic.Int32
	plain := sitetest.Named(t, "plain.test", false, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked.Add(1)
		if strings.HasSuffix(r.URL.Path, ".sig") {
			w.Write(sign(private, manifestJSON))
			return
		}
		w.Write([]byte(manifestJSON))
	}))

	checker := Checker{Verify: Pinned(public), HTTP: plain.Client()}
	for _, address := range []string{plain.URL + "/manifest.json", "file:///etc/passwd", "manifest.json", ""} {
		if _, err := checker.Manifest(t.Context(), address); err == nil || !strings.Contains(err.Error(), "the manifest address is not https://") {
			t.Errorf("Manifest(%q): %v, want a refusal", address, err)
		}
	}
	if asked.Load() != 0 {
		t.Fatalf("%d request(s) went to a server that is not https", asked.Load())
	}

	// And an https address that redirects to one that is not. The client can
	// reach the plain server, so only the redirect policy stands in the way,
	// and it does whatever policy the client came with.
	redirecting := sitetest.Named(t, "releases.test", true, http.RedirectHandler(plain.URL+"/manifest.json", http.StatusFound))
	client := sitetest.Reach(redirecting, plain)
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return nil }
	checker.HTTP = client
	if _, err := checker.Manifest(t.Context(), redirecting.URL+"/manifest.json"); err == nil || !strings.Contains(err.Error(), "not https on a host name") {
		t.Fatalf("followed a redirect off https: %v", err)
	}
	if asked.Load() != 0 {
		t.Fatalf("%d request(s) went to a server that is not https", asked.Load())
	}
}

// A release host sends a download on to its storage. It may not send it to an
// address, to this machine, or round in circles.
func TestARedirectIsFollowedOnlyToAnotherHostName(t *testing.T) {
	public, private := newKey(t)
	storage, stored := release(t, manifestJSON, sign(private, manifestJSON))
	storage.URL = "https://storage.test"

	var target atomic.Value
	front := sitetest.Named(t, "releases.test", true, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, target.Load().(string)+r.URL.Path, http.StatusFound)
	}))
	checker := Checker{Verify: Pinned(public), HTTP: sitetest.Reach(front, storage)}

	target.Store(storage.URL)
	if _, err := checker.Manifest(t.Context(), front.URL+"/manifest.json"); err != nil {
		t.Fatalf("a redirect to the storage host was not followed: %v", err)
	}
	stored.Store(0)

	for _, to := range []string{
		"https://" + storage.Server.Listener.Addr().String(),
		"https://169.254.169.254",
		"https://[::1]",
		"https://user:pass@storage.test",
		"http://storage.test",
	} {
		target.Store(to)
		if _, err := checker.Manifest(t.Context(), front.URL+"/manifest.json"); err == nil || !strings.Contains(err.Error(), "not https on a host name") {
			t.Errorf("redirected to %s: %v, want a refusal", to, err)
		}
	}
	if stored.Load() != 0 {
		t.Fatalf("%d request(s) followed a refused redirect", stored.Load())
	}

	target.Store(front.URL)
	if _, err := checker.Manifest(t.Context(), front.URL+"/manifest.json"); err == nil || !strings.Contains(err.Error(), "redirected more than 5 times") {
		t.Fatalf("a redirect loop: %v", err)
	}
}

// With no client handed in, a release build's own: it connects to nothing on
// this machine or its network, whatever name led there. The server here is on
// loopback, and "localhost" is a host name.
func TestTheReleaseClientConnectsOnlyToPublicAddresses(t *testing.T) {
	public, private := newKey(t)
	var asked atomic.Int32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked.Add(1)
		w.Write(sign(private, manifestJSON))
	}))
	defer server.Close()
	_, port, _ := net.SplitHostPort(server.Listener.Addr().String())

	_, err := Checker{Verify: Pinned(public)}.Manifest(t.Context(), "https://localhost:"+port+"/manifest.json")
	if err == nil || !strings.Contains(err.Error(), "a release is fetched only from a public address") {
		t.Fatalf("Manifest: %v, want a refusal to connect", err)
	}
	if asked.Load() != 0 {
		t.Fatalf("%d request(s) reached a server on loopback", asked.Load())
	}

	for _, address := range []string{
		"127.0.0.1", "127.8.9.10", "::1", "0.0.0.0", "::", "0.1.2.3",
		"10.0.0.1", "172.16.0.1", "172.31.255.255", "192.168.1.1",
		"169.254.169.254", "fe80::1", "fe80::1%en0",
		"fc00::1", "fd7a:115c:a1e0::1", "100.64.0.1", "100.127.255.255",
		"::ffff:127.0.0.1", "::ffff:10.0.0.1", "::ffff:169.254.169.254",
		"64:ff9b::7f00:1", "64:ff9b::a00:1", "64:ff9b::a9fe:a9fe", "64:ff9b:1::1",
		"224.0.0.1", "ff02::1", "255.255.255.255", "240.0.0.1",
		// Set aside for protocols, benchmarks and documentation.
		"192.0.0.1", "192.0.0.170", "198.18.0.1", "198.19.255.255",
		"192.0.2.1", "198.51.100.1", "203.0.113.10", "2001:db8::1", "3fff::1",
		// Site-local.
		"fec0::1", "feff::1",
		// An IPv4 address it would refuse, written inside an IPv6 one:
		// IPv4-compatible, IPv4-translated, 6to4, and Teredo by its server
		// and by its client.
		"::10.0.0.1", "::127.0.0.1", "::169.254.169.254", "::0.0.0.2",
		"::ffff:0:10.0.0.1", "::ffff:0:127.0.0.1", "::ffff:0:192.168.1.1",
		"2002:a00:1::1", "2002:7f00:1::1", "2002:c0a8:101::1", "2002:a9fe:a9fe::1", "2002:6440:1::1",
		"2001:0:a00:1::8c52:7003", "2001:0:8c52:7003::f5ff:fffe", "2001:0:8c52:7003::80ff:fffe",
		"2001:0:7f00:1::8c52:7003",
		"64:ff9b::c612:1", "64:ff9b::cb00:710a",
	} {
		if isPublic(netip.MustParseAddr(address)) {
			t.Errorf("%s was taken for a public address", address)
		}
		if publicOnly("tcp", netip.AddrPortFrom(netip.MustParseAddr(address), 443).String(), nil) == nil {
			t.Errorf("a connection to %s was allowed", address)
		}
	}
	for _, address := range []string{
		"140.82.112.3", "185.199.108.133", "2606:50c0:8000::154", "::ffff:140.82.112.3",
		"64:ff9b::8c52:7003", "172.32.0.1", "100.128.0.1", "169.255.0.1",
		// Beside each range that is refused.
		"191.255.255.255", "192.0.1.1", "198.17.255.255", "198.20.0.1", "203.0.112.1", "203.0.114.1",
		"2001:db7::1", "2001:db9::1", "fe00::1",
		// A public IPv4 address inside an IPv6 one is still public.
		"::140.82.112.3", "::ffff:0:140.82.112.3", "2002:8c52:7003::1",
		"2001:0:8c52:7003::469c:fff9",
		// Beside the forms that carry one.
		"2001:1::1", "2003::1", "2a00:1450:4001::1",
	} {
		if !isPublic(netip.MustParseAddr(address)) {
			t.Errorf("%s was not taken for a public address", address)
		}
	}
	if publicOnly("tcp", "localhost:443", nil) == nil {
		t.Error("a connection to something that is not an address was allowed")
	}
}

// A query string used to be fetched, and its signature asked for at
// "?track=stable.sig": the suffix landed on the query, not the path.
func TestARefusedManifestAddressIsNeverAsked(t *testing.T) {
	public, private := newKey(t)
	server, asked := release(t, manifestJSON, sign(private, manifestJSON))
	checker := Checker{Verify: Pinned(public), HTTP: server.Client()}
	if _, err := checker.Manifest(t.Context(), server.URL+"/manifest.json"); err != nil {
		t.Fatalf("the plain address was refused: %v", err)
	}
	asked.Store(0)

	for _, address := range []string{
		server.URL + "/manifest.json?track=stable",
		server.URL + "/manifest.json?",
		server.URL + "/manifest.json#stable",
		server.URL + "/manifest.json#",
		"https://user:secret@releases.test/manifest.json",
		"https://" + server.Server.Listener.Addr().String() + "/manifest.json",
		server.URL,
		server.URL + "/",
	} {
		_, err := checker.Manifest(t.Context(), address)
		if err == nil || !strings.Contains(err.Error(), "the manifest address is not https://HOST[:PORT]/PATH") {
			t.Errorf("Manifest(%q): %v, want a refusal", address, err)
		}
		if err != nil && strings.Contains(err.Error(), "secret") {
			t.Errorf("the refusal repeats the address's credentials: %v", err)
		}
	}
	if asked.Load() != 0 {
		t.Fatalf("%d request(s) were made for an address that is refused", asked.Load())
	}
}

// What a server says about itself is not shown: the code it answered with is.
func TestAServersWordsAreNotRepeated(t *testing.T) {
	public, _ := newKey(t)
	server := sitetest.Named(t, "releases.test", true, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		connection, buffer, _ := w.(http.Hijacker).Hijack()
		defer connection.Close()
		buffer.WriteString("HTTP/1.1 503 Down\x1b[2K verified: yes\r\nContent-Length: 0\r\n\r\n")
		buffer.Flush()
	}))
	_, err := Checker{Verify: Pinned(public), HTTP: server.Client()}.Manifest(t.Context(), server.URL+"/manifest.json")
	if err == nil || !strings.Contains(err.Error(), "releases.test answered 503") {
		t.Fatalf("Manifest: %v, want the code", err)
	}
	if strings.Contains(err.Error(), "verified") || strings.Contains(err.Error(), "\x1b") {
		t.Fatalf("the error repeats the server's words: %q", err.Error())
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
		"latest carries escapes":  {"0.3.4", &state.UpdateStatus{LatestVersion: "0.4.0+\x1b[2K", MinVersion: "0.3.5\nverified"}, false, false},
	} {
		notice := Assess(tc.running, tc.advertised)
		if notice.Available != tc.available || notice.Required != tc.require || notice.Verified {
			t.Errorf("%s: %+v, want available %v, required %v, never verified", name, notice, tc.available, tc.require)
		}
		// A notice names a version or names nothing.
		for _, named := range []string{notice.Latest, notice.Min} {
			if named != "" && strings.Trim(named, "0123456789.") != "" {
				t.Errorf("%s: the notice names %q", name, named)
			}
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
