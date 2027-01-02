package config

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
)

// A document is taken on whole or not at all, and the grants come first. The
// grants are what every dial is pinned from, so a node that wrote the gateway
// down and then refused the grants would be holding half a document — and it is
// the half it comes back from a restart with.
//
// The nil node is the second assertion: SetGrants on one would panic, so an
// Adopt that reached it could not pass quietly.
func TestAdoptRefusesTheWholeDocumentWhenTheGrantsDoNot(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{NodeID: "n1", NodeCredential: "secret"}); err != nil {
		t.Fatal(err)
	}

	document := &Document{
		Grants:  []tsnode.ConfigGrant{{Org: "acme", Address: "not an address"}},
		Gateway: Gateway{Address: "fd06:6e7:0:1::1", Port: 443, CAPEM: "-----BEGIN CERTIFICATE-----"},
	}

	if err := document.Adopt(nil, store); err == nil {
		t.Fatal("a document whose grants do not parse was adopted")
	}

	stored, err := store.LoadNode()
	if err != nil {
		t.Fatal(err)
	}
	if stored.GatewayAddr != "" || stored.CAPEM != "" {
		t.Fatalf("the gateway was recorded from a document that was refused: %+v", stored)
	}
}

// Roots this connector cannot read refuse the whole document, and before the
// first write: the login origin goes down ahead of the gateway, so a check
// left to the gateway's own write would leave half a refused document behind.
func TestAdoptRefusesTheWholeDocumentWhenItsRootsCannotBeRead(t *testing.T) {
	directory := t.TempDir()
	store := &state.Store{Dir: directory}
	if err := store.SaveNode(state.Node{NodeID: "node", NodeCredential: "secret", LastRevision: 12}); err != nil {
		t.Fatal(err)
	}
	before, err := os.ReadFile(filepath.Join(directory, "node.json"))
	if err != nil {
		t.Fatal(err)
	}

	document := &Document{
		Grants:   []tsnode.ConfigGrant{{Org: "acme", Address: "fd06:6e7:0:1::a"}},
		Origin:   "https://mcp.example",
		Revision: 13,
		Gateway:  Gateway{Address: "fd06:6e7:0:1::1", Port: 443, CAPEM: "not a certificate"},
	}
	// A nil tsnode panics if the refusal permits any grant application.
	if err := document.Adopt(nil, store); err == nil {
		t.Fatal("a document whose roots cannot be read was adopted")
	}

	after, err := os.ReadFile(filepath.Join(directory, "node.json"))
	if err != nil || !bytes.Equal(before, after) {
		t.Fatalf("a refused document changed the node's state (%v):\n%s", err, after)
	}
}

// A node's gateway is another machine. A document that names one of the node's own
// addresses as its gateway, in any organization, is refused before anything of it
// is written.
func TestAdoptRefusesADocumentWhoseGatewayIsTheNodeItself(t *testing.T) {
	directory := t.TempDir()
	store := &state.Store{Dir: directory}
	if err := store.SaveNode(state.Node{NodeID: "node", NodeCredential: "secret", LastRevision: 12, GatewayAddr: "fd06:6e7:0:1::1", GatewayPort: 443}); err != nil {
		t.Fatal(err)
	}
	before, err := os.ReadFile(filepath.Join(directory, "node.json"))
	if err != nil {
		t.Fatal(err)
	}
	for _, own := range []string{"fd06:6e7:0:1::a", "fd06:6e7:0:2::b", "fd06:6e7:0:2:0:0:0:b"} {
		document := &Document{
			Grants:   []tsnode.ConfigGrant{{Org: "acme", Address: "fd06:6e7:0:1::a"}, {Org: "beta", Address: "fd06:6e7:0:2::b"}},
			Origin:   "https://mcp.example",
			Revision: 13,
			Gateway:  Gateway{Address: own, Port: 443},
		}
		// A nil tsnode panics if the refusal permits any grant application.
		if err := document.Adopt(nil, store); !errors.Is(err, tsnode.ErrOwnAddress) {
			t.Errorf("a document whose gateway is the node's own %s: %v, want ErrOwnAddress", own, err)
		}
	}
	after, err := os.ReadFile(filepath.Join(directory, "node.json"))
	if err != nil || !bytes.Equal(before, after) {
		t.Errorf("a refused document changed the node's state (%v):\n%s", err, after)
	}
}

func TestOriginRefusalPrecedesEffects(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{NodeID: "node", NodeCredential: "secret", Origin: "https://old.example", LastRevision: 12}); err != nil {
		t.Fatal(err)
	}
	for _, origin := range []string{"https://other.example", "https://user:secret@old.example/path", "http://remote.example"} {
		document := &Document{Grants: []tsnode.ConfigGrant{{Org: "acme", Address: "fd06:6e7:0:1::a"}}, Origin: origin, Revision: 13, Gateway: Gateway{Address: "fd06:6e7:0:1::1", Port: 443}}
		// A nil tsnode panics if the refusal permits any grant application.
		if err := document.Adopt(nil, store); err == nil {
			t.Fatal("expected origin refusal")
		}
		saved, err := store.LoadNode()
		if err != nil || saved.Origin != "https://old.example" || saved.LastRevision != 12 {
			t.Fatal("refused config changed state")
		}
	}
}

func TestUnreadableOriginStatePrecedesEffects(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("permission fixture requires unprivileged process")
	}
	directory := t.TempDir()
	store := &state.Store{Dir: directory}
	if err := store.SaveNode(state.Node{NodeID: "node", NodeCredential: "secret"}); err != nil {
		t.Fatal(err)
	}
	before, _ := os.ReadFile(filepath.Join(directory, "node.json"))
	if err := os.Chmod(filepath.Join(directory, "node.json"), 0000); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(filepath.Join(directory, "node.json"), 0600)
	document := &Document{Grants: []tsnode.ConfigGrant{{Org: "acme", Address: "fd06:6e7:0:1::a"}}, Origin: "https://mcp.example", Gateway: Gateway{Address: "fd06:6e7:0:1::1", Port: 443}}
	if err := document.Adopt(nil, store); err == nil {
		t.Fatal("adopted despite unreadable identity")
	}
	if err := os.Chmod(filepath.Join(directory, "node.json"), 0600); err != nil {
		t.Fatal(err)
	}
	after, err := os.ReadFile(filepath.Join(directory, "node.json"))
	if err != nil || !bytes.Equal(before, after) {
		t.Fatal("refusal damaged identity")
	}
}

func TestOptionalOriginWireCompatibility(t *testing.T) {
	for _, wire := range []string{`{"renderer_version":1}`, `{"renderer_version":1,"origin":"https://mcp.example"}`} {
		var current Document
		if err := json.Unmarshal([]byte(wire), &current); err != nil {
			t.Fatal(err)
		}
		var old struct {
			RendererVersion int `json:"renderer_version"`
		}
		if err := json.Unmarshal([]byte(wire), &old); err != nil || old.RendererVersion != RendererVersion {
			t.Fatal("additive field broke old decoder")
		}
	}
}

// `forwardable` is written only when true, so its absence is false: a service
// the server did not mark is one `serve --forward` never binds. readDocument is
// the one decoder every reader of the document goes through.
func TestForwardableIsReadOnlyWhereTheServerWroteIt(t *testing.T) {
	wire := `{"renderer_version":1,"services":[` +
		`{"id":"a","kind":"vmrunner","org":"platform","port":7443,"state":"approved","address":"fd06:6e7:0:a::5","forwardable":true},` +
		`{"id":"b","kind":"egress","org":"platform","port":8443,"state":"approved","address":"fd06:6e7:0:a::5"}]}`

	doc, err := readDocument(bytes.NewBufferString(wire))
	if err != nil {
		t.Fatal(err)
	}
	if !doc.Services[0].Forwardable || doc.Services[1].Forwardable {
		t.Fatalf("forwardable = %t, %t; want true where written and false where absent",
			doc.Services[0].Forwardable, doc.Services[1].Forwardable)
	}

	// Re-encoded, an unmarked service carries no mark, as the server wrote it.
	encoded, err := json.Marshal(doc.Services[1])
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(encoded, []byte("forwardable")) {
		t.Fatalf("an unmarked service encodes as %s, want no forwardable key", encoded)
	}
}

// The two keys a lapsing sign-in adds are read where they are, and a document
// without them reads as it always has.
func TestDocumentReadsASignInsExpiry(t *testing.T) {
	var with Document
	if err := json.Unmarshal([]byte(`{"renderer_version":1,"revision":7,
		"grants":[{"org":"acme","address":"fd06:6e7:0:1::a","label":"n1","expires_at":"2027-06-26T10:00:00.000000Z"}],
		"lapsed":[{"org":"widgets","org_id":"o2","expired_at":"2026-12-28T10:00:00.000000Z"}]}`), &with); err != nil {
		t.Fatal(err)
	}
	if got := with.Grants[0].ExpiresAt; got != "2027-06-26T10:00:00.000000Z" {
		t.Fatalf("ExpiresAt = %q", got)
	}
	if len(with.Lapsed) != 1 || with.Lapsed[0] != (Lapsed{OrgID: "o2", Org: "widgets", ExpiredAt: "2026-12-28T10:00:00.000000Z"}) {
		t.Fatalf("Lapsed = %+v", with.Lapsed)
	}
	if _, err := tsnode.ParseGrants(with.Grants); err != nil {
		t.Fatalf("a grant with an expiry did not parse: %v", err)
	}

	var without Document
	if err := json.Unmarshal([]byte(`{"renderer_version":1,"grants":[{"org":"acme","address":"fd06:6e7:0:1::a","label":"n1"}]}`), &without); err != nil {
		t.Fatal(err)
	}
	if without.Grants[0].ExpiresAt != "" || without.Lapsed != nil {
		t.Fatalf("a document with no expiry read one: %+v", without)
	}
}
