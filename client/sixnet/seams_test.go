package sixnet_test

import (
	"context"
	"encoding/pem"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/sixnet"
	"github.com/sho/6net/client/sixnet/exitcodes"
	"github.com/sho/6net/client/sixnet/state"
)

func TestForwardSeamsAndMutualExclusion(t *testing.T) {
	spec, err := sixnet.ParseForward("vmrunner=/run/vmrunner.sock")
	if err != nil {
		t.Fatalf("ParseForward valid: %v", err)
	}
	if spec.Kind != "vmrunner" || spec.Socket != "/run/vmrunner.sock" || spec.String() != "vmrunner=/run/vmrunner.sock" {
		t.Fatalf("unexpected spec: %+v", spec)
	}

	// A kind is any word the server takes for one, and may be one organization's.
	named, err := sixnet.ParseForward("printer@acme=/run/printer.sock")
	if err != nil || named.Kind != "printer" || named.Org != "acme" || named.Socket != "/run/printer.sock" ||
		named.String() != "printer@acme=/run/printer.sock" {
		t.Fatalf("ParseForward of a kind and an organization = (%+v, %v)", named, err)
	}

	for _, value := range []string{"Printer=/run/printer.sock", "printer@Acme=/run/printer.sock", "site_runtime=/run/6net-sites/http.sock"} {
		if _, err := sixnet.ParseForward(value); err == nil {
			t.Fatalf("ParseForward(%q): expected a refusal", value)
		} else if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
			t.Fatalf("ParseForward(%q): expected Usage exit code, got code=%d fatal=%v err=%v", value, code, fatal, err)
		}
	}

	if _, err := sixnet.ParseForward("vmrunner=relative.sock"); err == nil {
		t.Fatal("expected relative socket error")
	}

	sr := sixnet.SiteRuntimeForward()
	if sr.Kind != "site_runtime" || sr.Socket != "/run/6net-sites/http.sock" {
		t.Fatalf("unexpected site runtime forward: %+v", sr)
	}
	customSR, err := sixnet.SiteRuntimeForwardFor("/run/gentility-sites/http.sock")
	if err != nil || customSR.Kind != "site_runtime" || customSR.Socket != "/run/gentility-sites/http.sock" {
		t.Fatalf("SiteRuntimeForwardFor valid = (%+v, %v)", customSR, err)
	}
	if _, err := sixnet.SiteRuntimeForwardFor("relative/http.sock"); err == nil {
		t.Fatal("expected SiteRuntimeForwardFor to reject relative path")
	} else if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
		t.Fatalf("expected Usage for relative SiteRuntimeForwardFor, got (%d, %v)", code, fatal)
	}

	if sixnet.HasPeerAPIServer {
		err := (sixnet.Client{Dir: t.TempDir(), Forward: customSR}).Run(t.Context())
		if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
			t.Fatalf("Client.Run(site_runtime) with PeerAPI enabled = (%d, %v, %v), want Usage", code, fatal, err)
		}
	}

	kinds := sixnet.ForwardKinds()
	if len(kinds) == 0 || kinds[0] != "vmrunner" {
		t.Fatalf("unexpected forward kinds: %v", kinds)
	}
	kinds[0] = "mutated"
	if sixnet.ForwardKinds()[0] != "vmrunner" {
		t.Fatal("ForwardKinds leaked mutable slice")
	}

	// Client.Run must reject Forward + Interface with Usage before touching host locks.
	c := sixnet.Client{
		Dir:       t.TempDir(),
		Interface: true,
		Forward:   spec,
	}
	err = c.Run(t.Context())
	if err == nil {
		t.Fatal("expected error when combining Forward and Interface")
	}
	if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
		t.Fatalf("expected Usage exit code, got code=%d fatal=%v err=%v", code, fatal, err)
	}
}

func TestGatewayTLSAndHTTPClientSeam(t *testing.T) {
	var redirected bool
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/redirect" {
			http.Redirect(w, r, "/target", http.StatusFound)
			return
		}
		if r.URL.Path == "/target" {
			redirected = true
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()

	caPEM := string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw}))
	gw := netip.MustParseAddrPort("[fd06:6e7:0:1::1]:443")

	// Reject missing CA when insecure=false.
	if _, _, err := sixnet.GatewayTLS(gw, "", false); err == nil {
		t.Fatal("expected missing CA to fail")
	}

	base, tlsCfg, err := sixnet.GatewayTLS(gw, caPEM, false)
	if err != nil {
		t.Fatalf("GatewayTLS: %v", err)
	}
	if base != "https://[fd06:6e7:0:1::1]:443" || tlsCfg == nil || tlsCfg.InsecureSkipVerify {
		t.Fatalf("unexpected GatewayTLS result: base=%q tlsCfg=%+v", base, tlsCfg)
	}

	// NewGatewayHTTPClient must refuse redirects (http.ErrUseLastResponse) and never use ambient proxy.
	var hc sixnet.HTTPClient = sixnet.NewGatewayHTTPClient(nil, srv.Client().Transport.(*http.Transport).TLSClientConfig)
	req, err := http.NewRequestWithContext(t.Context(), http.MethodGet, srv.URL+"/redirect", nil)
	if err != nil {
		t.Fatal(err)
	}
	resp, err := hc.Do(req)
	if err != nil {
		t.Fatalf("Do: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusFound || redirected {
		t.Fatalf("expected redirect refusal (302), got %d redirected=%v", resp.StatusCode, redirected)
	}
}

func TestOriginTerminalVersionAndRangeHelpers(t *testing.T) {
	got, err := sixnet.NormalizeOrigin("HTTPS://Control.Example:443/")
	if err != nil || got != "https://control.example" {
		t.Fatalf("NormalizeOrigin = (%q, %v)", got, err)
	}
	if _, err := sixnet.NormalizeOrigin("http://insecure.example/secret"); err == nil || strings.Contains(err.Error(), "secret") {
		t.Fatalf("expected redacted origin error, got %v", err)
	}

	sanitized := sixnet.SanitizeTerminal("ok\x1b[31m\nnext")
	if strings.ContainsAny(sanitized, "\x1b\n") {
		t.Fatalf("SanitizeTerminal left control characters: %q", sanitized)
	}

	oldConn, oldCommit := sixnet.ConnectorVersion(), sixnet.CommitVersion()
	t.Cleanup(func() { sixnet.SetVersion(oldConn, oldCommit) })
	sixnet.SetVersion("0.9.0", "deadbeef")
	if sixnet.ConnectorVersion() != "0.9.0" || sixnet.CommitVersion() != "deadbeef" {
		t.Fatalf("SetVersion did not update version getters")
	}
	vs := sixnet.VersionString("connector")
	if !strings.HasPrefix(vs, "connector 0.9.0 (commit deadbeef)") || !strings.Contains(vs, sixnet.GenscaleVersion) || !strings.Contains(vs, sixnet.TailscaleVersion) {
		t.Fatalf("unexpected VersionString: %q", vs)
	}
	if sixnet.NodeCapver < 1 {
		t.Fatalf("unexpected NodeCapver: %d", sixnet.NodeCapver)
	}

	overlay := sixnet.OverlayRange()
	if !overlay.IsValid() || overlay != sixnet.ULARange() {
		t.Fatalf("unexpected ranges: overlay=%v ula=%v", overlay, sixnet.ULARange())
	}
	prefix, err := sixnet.OrgPrefix(netip.MustParseAddr("fd06:6e7:0:1::a"))
	if err != nil || prefix.Bits() != sixnet.OrgPrefixBits {
		t.Fatalf("OrgPrefix = (%v, %v)", prefix, err)
	}
	if _, err := sixnet.OrgPrefix(netip.MustParseAddr("192.0.2.1")); err == nil {
		t.Fatal("expected IPv4 to be rejected by OrgPrefix")
	}
	reserved, err := sixnet.ReservedSubnets()
	if err != nil || len(reserved) == 0 {
		t.Fatalf("ReservedSubnets = (%d, %v)", len(reserved), err)
	}

	grants, err := sixnet.ParseGrants([]sixnet.ConfigGrant{
		{OrgID: "org-1", Org: "acme", Address: "fd06:6e7:0:1::a", Label: "box"},
	})
	if err != nil {
		t.Fatalf("ParseGrants: %v", err)
	}
	src, err := sixnet.SourceFor(grants, netip.MustParseAddr("fd06:6e7:0:1::1"))
	if err != nil || src.Org != "acme" {
		t.Fatalf("SourceFor: (%+v, %v)", src, err)
	}
	if _, err := sixnet.SourceFor(grants, netip.MustParseAddr("fd06:6e7:0:2::1")); !errors.Is(err, sixnet.ErrNoGrant) {
		t.Fatalf("expected ErrNoGrant, got %v", err)
	}

	// Smoke-check HintDefaultRoute does not panic on any platform.
	sixnet.HintDefaultRoute("en0")
}

func TestLoadStatusAndBindingSurface(t *testing.T) {
	dir := t.TempDir()
	now := time.Date(2026, 12, 20, 12, 0, 0, 0, time.UTC)

	snap, err := sixnet.LoadStatus(dir, now)
	if err != nil {
		t.Fatalf("LoadStatus empty dir: %v", err)
	}
	if snap.State != sixnet.StateNotEnrolled || snap.Revision != state.NoRevision {
		t.Fatalf("unexpected empty snapshot: %+v", snap)
	}

	st := state.New(dir)
	if err := st.SaveNode(state.Node{NodeID: "node-1", NodeCredential: "secret", HeadURL: "https://head.example", Hostname: "box", LastRevision: 4}); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveStatus(state.Status{
		WrittenAt: now.Add(-10 * time.Second),
		Revision:  4,
		Name:      "box.acme.6net.io",
		PeerPaths: []state.PeerPath{{Address: "fd06:6e7:0:1::2", Path: "direct"}},
	}); err != nil {
		t.Fatal(err)
	}

	snap, err = sixnet.LoadStatus(dir, now)
	if err != nil {
		t.Fatalf("LoadStatus live: %v", err)
	}
	if snap.State != sixnet.StateLive || snap.Stale || snap.Revision != 4 || snap.NodeID != "node-1" {
		t.Fatalf("unexpected live snapshot: %+v", snap)
	}

	staleSnap, err := sixnet.LoadStatus(dir, now.Add(sixnet.StaleAfter))
	if err != nil || !staleSnap.Stale {
		t.Fatalf("expected stale snapshot after StaleAfter, got stale=%v err=%v", staleSnap.Stale, err)
	}

	// Verify Binding carries all fields required by Lifecycle consumers (e.g. tree).
	var _ sixnet.Lifecycle = testLifecycle{}
	b := sixnet.Binding{
		BaseURL:        "https://[fd06:6e7:0:1::1]:443",
		Credential:     "cred",
		Origin:         "https://control.example",
		Interface:      "utun4",
		HTTP:           &http.Client{},
		Gateway:        sixnet.Gateway{Address: "fd06:6e7:0:1::1", Port: 443, CAPEM: "pem"},
		Organization:   "acme",
		OrganizationID: "org-1",
		NodeID:         "node-1",
		Revision:       4,
		StateDir:       dir,
	}
	if b.NodeID != "node-1" || b.Revision != 4 || b.StateDir != dir {
		t.Fatalf("unexpected binding: %+v", b)
	}

	// Verify Binding redacts Credential under %s, %v, %+v, %#v (value and pointer).
	b.Credential = "super-secret-node-credential"
	for _, formatted := range []string{
		fmt.Sprintf("%s", b),
		fmt.Sprintf("%v", b),
		fmt.Sprintf("%+v", b),
		fmt.Sprintf("%#v", b),
		fmt.Sprintf("%v", &b),
		fmt.Sprintf("%+v", &b),
		fmt.Sprintf("%#v", &b),
	} {
		if strings.Contains(formatted, "super-secret-node-credential") || !strings.Contains(formatted, "REDACTED") {
			t.Fatalf("Binding leaked credential or omitted REDACTED: %s", formatted)
		}
	}

	// Verify RenderStatusFor parameterizes CLI names for custom products.
	prod := sixnet.ProductConfig{Name: "gentility", Label: "ai.gentility.connector"}
	for _, tc := range []struct {
		st   sixnet.StatusState
		want string
	}{
		{sixnet.StateNotEnrolled, "gentility join --origin"},
		{sixnet.StateEnrolled, "gentility serve"},
		{sixnet.StateJoined, "gentility serve"},
		{sixnet.StateUnreadable, "sudo gentility status"},
		{sixnet.StatusRevoked, "sudo gentility leave"},
	} {
		rendered := sixnet.RenderStatusFor(sixnet.Status{State: tc.st, Connector: "1.0.0", NodeCapver: 1, Revision: state.NoRevision}, prod)
		if !strings.HasPrefix(rendered, "gentility 1.0.0") || !strings.Contains(rendered, tc.want) || strings.Contains(rendered, "6net") {
			t.Fatalf("RenderStatusFor(%s) did not parameterize product:\n%s", tc.st, rendered)
		}
	}
}

type testLifecycle struct{}

func (testLifecycle) Update(context.Context, sixnet.Binding) error { return nil }
func (testLifecycle) Close()                                       {}
