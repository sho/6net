package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/selfupdate"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/version"
)

// live is a state directory as a running daemon leaves it, with the update
// block the control plane sent. A nil block is a control plane that named no
// release.
func live(t *testing.T, running string, advertised *state.UpdateStatus) {
	t.Helper()
	store := &state.Store{Dir: t.TempDir()}
	t.Setenv("SIXNET_STATE_DIR", store.Dir)
	t.Setenv(updateEnv, "")
	if err := store.SaveNode(state.Node{
		NodeID: "device", NodeCredential: "secret", HeadURL: "https://head.example", Hostname: "device",
		GatewayAddr: "fd06:6e7:0:1::1", GatewayPort: 443, CAPEM: "unused",
	}); err != nil {
		t.Fatal(err)
	}
	if err := store.SaveStatus(state.Status{
		WrittenAt: time.Now(), Revision: 5, PeerPaths: []state.PeerPath{}, Update: advertised,
	}); err != nil {
		t.Fatal(err)
	}
	old := version.Connector
	version.Connector = running
	t.Cleanup(func() { version.Connector = old })
}

// noKey is the build as it ships today: no release key compiled in.
func noKey(t *testing.T) {
	t.Helper()
	old := releaseVerifier
	releaseVerifier = func() selfupdate.Verifier { return nil }
	t.Cleanup(func() { releaseVerifier = old })
}

func cli(t *testing.T, args ...string) (string, int) {
	t.Helper()
	var out bytes.Buffer
	code := run(t.Context(), args, nil, &out, &out)
	return out.String(), code
}

func TestStatusSaysWhenANewerReleaseIsAdvertised(t *testing.T) {
	noKey(t)
	live(t, "0.3.4", &state.UpdateStatus{LatestVersion: "0.4.0", MinVersion: "0.3.0"})

	out, code := cli(t, "status")
	want := "\nupdate\n" +
		"  0.4.0 is available and this is 0.3.4\n" +
		"  this build cannot verify updates: install 0.4.0 the way this one was installed\n"
	if code != 0 || !strings.HasSuffix(out, want) {
		t.Fatalf("status exited %d:\n%s\nwant it to end:\n%s", code, out, want)
	}

	// The same facts for a program, as the control plane gave them.
	out, code = cli(t, "status", "--json")
	var got struct {
		Update state.UpdateStatus `json:"update"`
	}
	if err := json.Unmarshal([]byte(out), &got); code != 0 || err != nil {
		t.Fatalf("status --json exited %d, %v: %s", code, err, out)
	}
	if got.Update.LatestVersion != "0.4.0" || got.Update.MinVersion != "0.3.0" {
		t.Fatalf("status --json update = %+v", got.Update)
	}
}

func TestStatusSaysNothingWhenThereIsNothingToSay(t *testing.T) {
	noKey(t)
	for name, advertised := range map[string]*state.UpdateStatus{
		"nothing advertised": nil,
		"current":            {LatestVersion: "0.3.4", MinVersion: "0.3.0"},
		"ahead of latest":    {LatestVersion: "0.3.0"},
	} {
		live(t, "0.3.4", advertised)
		if out, code := cli(t, "status"); code != 0 || strings.Contains(out, "update") {
			t.Errorf("%s: status exited %d and spoke of an update:\n%s", name, code, out)
		}
	}
	// A build that is not a release cannot be behind one.
	live(t, "unreleased", &state.UpdateStatus{LatestVersion: "0.4.0", MinVersion: "0.3.0"})
	if out, code := cli(t, "status"); code != 0 || strings.Contains(out, "update") {
		t.Errorf("an unstamped build: status exited %d and spoke of an update:\n%s", code, out)
	}
}

func TestSwitchedOffSilencesAvailableAndNotRequired(t *testing.T) {
	noKey(t)
	live(t, "0.3.4", &state.UpdateStatus{LatestVersion: "0.4.0", MinVersion: "0.3.0"})
	t.Setenv(updateEnv, "off")

	if out, code := cli(t, "status"); code != 0 || strings.Contains(out, "update") {
		t.Fatalf("status exited %d and spoke of an update with %s=off:\n%s", code, updateEnv, out)
	}
	if out, code := cli(t, "update", "--check"); code != 0 || out != "update checks are switched off (SIXNET_UPDATE=off)\n" {
		t.Fatalf("update --check exited %d: %s", code, out)
	}

	live(t, "0.2.9", &state.UpdateStatus{LatestVersion: "0.4.0", MinVersion: "0.3.0"})
	t.Setenv(updateEnv, "off")
	out, code := cli(t, "status")
	want := "\nupdate required\n" +
		"  this is 0.2.9 and the control plane supports 0.3.0 and newer\n" +
		"  this build cannot verify updates: install 0.4.0 the way this one was installed\n"
	if code != 0 || !strings.HasSuffix(out, want) {
		t.Fatalf("status exited %d:\n%s\nwant it to end:\n%s", code, out, want)
	}
	out, code = cli(t, "update", "--check")
	want = "update required: this is 0.2.9 and the control plane supports 0.3.0 and newer\n" +
		"update checks are switched off (SIXNET_UPDATE=off)\n"
	if code != 0 || out != want {
		t.Fatalf("update --check exited %d:\n%s\nwant:\n%s", code, out, want)
	}
}

func TestUpdateRefusesInABuildWithNoKey(t *testing.T) {
	noKey(t)
	live(t, "0.3.4", &state.UpdateStatus{LatestVersion: "0.4.0", ManifestURL: "https://releases.example/manifest.json"})

	out, code := cli(t, "update")
	if code != 1 || out != "6net: this build cannot verify updates\n" {
		t.Fatalf("update exited %d: %s", code, out)
	}
}

// With no key the check goes nowhere: it repeats the control plane, and says
// that is all it is.
func TestCheckInABuildWithNoKeyReportsTheControlPlaneUnverified(t *testing.T) {
	noKey(t)
	asked := false
	server := httptest.NewTLSServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { asked = true }))
	defer server.Close()

	live(t, "0.3.4", &state.UpdateStatus{LatestVersion: "0.4.0", MinVersion: "0.3.0", ManifestURL: server.URL + "/manifest.json"})
	out, code := cli(t, "update", "--check")
	want := "0.4.0 is available and this is 0.3.4\n" +
		"unverified: this build cannot verify updates, so this is only what the control plane says\n"
	if code != 0 || out != want {
		t.Fatalf("update --check exited %d:\n%s\nwant:\n%s", code, out, want)
	}
	if asked {
		t.Fatal("a build that cannot verify asked the release server anyway")
	}

	live(t, "0.2.9", &state.UpdateStatus{LatestVersion: "0.4.0", MinVersion: "0.3.0"})
	out, code = cli(t, "update", "--check")
	if code != 0 || !strings.HasPrefix(out, "update required: this is 0.2.9 and the control plane supports 0.3.0 and newer\n") {
		t.Fatalf("update --check exited %d:\n%s", code, out)
	}

	live(t, "0.4.0", &state.UpdateStatus{LatestVersion: "0.4.0"})
	out, code = cli(t, "update", "--check")
	if code != 0 || !strings.HasPrefix(out, "this is 0.4.0 and the newest release is 0.4.0: nothing to install\n") {
		t.Fatalf("update --check exited %d:\n%s", code, out)
	}

	live(t, "0.3.4", nil)
	out, code = cli(t, "update", "--check")
	if code != 0 || out != "6net 0.3.4: the control plane advertises no update\n" {
		t.Fatalf("update --check exited %d:\n%s", code, out)
	}
}

func TestCheckBeforeTheDaemonHasWrittenAnything(t *testing.T) {
	noKey(t)
	t.Setenv("SIXNET_STATE_DIR", t.TempDir())
	t.Setenv(updateEnv, "")
	out, code := cli(t, "update", "--check")
	if code != 0 || !strings.Contains(out, "the daemon has written no status") {
		t.Fatalf("update --check exited %d:\n%s", code, out)
	}
}

// With a key, the check believes the signed manifest and not the control
// plane, and a manifest that does not verify is an error and not a report.
func TestCheckWithAKeyBelievesOnlyASignedManifest(t *testing.T) {
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	const manifest = `{"latest_version":"0.4.0"}`
	signature := base64.StdEncoding.EncodeToString(ed25519.Sign(private, []byte(manifest)))
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/good/manifest.json", "/forged/manifest.json":
			w.Write([]byte(manifest))
		case "/good/manifest.json.sig":
			w.Write([]byte(signature))
		case "/forged/manifest.json.sig":
			w.Write([]byte(base64.StdEncoding.EncodeToString(make([]byte, ed25519.SignatureSize))))
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	oldVerifier, oldHTTP := releaseVerifier, releaseHTTP
	releaseVerifier = func() selfupdate.Verifier { return selfupdate.Pinned(public) }
	releaseHTTP = server.Client()
	t.Cleanup(func() { releaseVerifier, releaseHTTP = oldVerifier, oldHTTP })

	// The control plane claims 9.9.9; the release that was signed is 0.4.0.
	live(t, "0.3.4", &state.UpdateStatus{LatestVersion: "9.9.9", ManifestURL: server.URL + "/good/manifest.json"})
	out, code := cli(t, "update", "--check")
	want := "0.4.0 is available and this is 0.3.4\n" +
		"verified: the signed manifest at " + server.URL + "/good/manifest.json says so\n"
	if code != 0 || out != want {
		t.Fatalf("update --check exited %d:\n%s\nwant:\n%s", code, out, want)
	}

	live(t, "0.3.4", &state.UpdateStatus{LatestVersion: "9.9.9", ManifestURL: server.URL + "/forged/manifest.json"})
	out, code = cli(t, "update", "--check")
	if code != 1 || !strings.Contains(out, "the manifest is not a signed release") || strings.Contains(out, "available") {
		t.Fatalf("update --check exited %d:\n%s", code, out)
	}

	// Installing is not in this version, key or no key.
	out, code = cli(t, "update")
	if code != 1 || !strings.Contains(out, "cannot install one") {
		t.Fatalf("update exited %d:\n%s", code, out)
	}
}
