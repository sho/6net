package enroll

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"

	"tailscale.com/ipn"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
	"tailscale.com/types/persist"

	"github.com/sho/6net/client/internal/state"
)

func keptNode() state.Node {
	return state.Node{
		NodeID: "node_01", NodeCredential: "credential", LastRevision: 41, Hostname: "relay-1", RuntimeToken: "the tenant's",
		HeadURL: "https://head.example/", Origin: "https://control.example",
		GatewayAddr: "fd06:6e7:0:1::9", GatewayPort: 443, CAPEM: "words\n" + strings.ReplaceAll(testCA(1), "\n", "\r\n") + "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\nwords\n" + testCA(2),
	}
}

// What is kept of an identity is what the next start needs, each field as this
// program writes it. The revision and the tenant's token are not.
func TestWhatIsKeptOfAnIdentity(t *testing.T) {
	got, err := KeptNode(keptNode())
	if err != nil {
		t.Fatal(err)
	}
	want := keptNode()
	want.LastRevision, want.RuntimeToken, want.HeadURL, want.CAPEM = state.NoRevision, "", "https://head.example", testCA(1)+testCA(2)
	if got != want {
		t.Errorf("kept %+v\nwant %+v", got, want)
	}
	again, err := KeptNode(got)
	if err != nil || again != got {
		t.Errorf("what was kept is not kept as it is: %+v, %v", again, err)
	}
	// An identity with no gateway and no origin is one as well.
	bare := keptNode()
	bare.Origin, bare.GatewayAddr, bare.GatewayPort, bare.CAPEM = "", "", 0, ""
	if _, err := KeptNode(bare); err != nil {
		t.Errorf("one with no gateway: %v", err)
	}
}

// A field that is not as this program writes it is named, and nothing is kept.
func TestAFieldThisProgramDoesNotWriteIsNamed(t *testing.T) {
	for name, c := range map[string]struct {
		field string
		how   func(*state.Node)
	}{
		"no node":                        {"node_id", func(n *state.Node) { n.NodeID = "" }},
		"a node with a path in it":       {"node_id", func(n *state.Node) { n.NodeID = "../node" }},
		"a node with a line after it":    {"node_id", func(n *state.Node) { n.NodeID += "\n" }},
		"no credential":                  {"node_credential", func(n *state.Node) { n.NodeCredential = "" }},
		"a credential with a line in it": {"node_credential", func(n *state.Node) { n.NodeCredential = "a\r\nb: c" }},
		"a credential that is very long": {"node_credential", func(n *state.Node) { n.NodeCredential = strings.Repeat("a", maxCredential+1) }},
		"no hostname":                    {"hostname", func(n *state.Node) { n.Hostname = "" }},
		"a hostname a terminal acts on":  {"hostname", func(n *state.Node) { n.Hostname = "a\x1b[2J" }},
		"no control server":              {"head_url", func(n *state.Node) { n.HeadURL = " / " }},
		"a control server with a line":   {"head_url", func(n *state.Node) { n.HeadURL = "https://head.example/\nx" }},
		"an origin that is no address":   {"origin", func(n *state.Node) { n.Origin = "nowhere" }},
		"a gateway outside the network":  {"gateway_addr", func(n *state.Node) { n.GatewayAddr = "192.0.2.1" }},
		"a port and no gateway":          {"gateway_addr", func(n *state.Node) { n.GatewayAddr = "" }},
		"a gateway and no port":          {"gateway_port", func(n *state.Node) { n.GatewayPort = 0 }},
		"a port that is none":            {"gateway_port", func(n *state.Node) { n.GatewayPort = 70000 }},
		"a certificate that is none":     {"ca_pem", func(n *state.Node) { n.CAPEM = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n" }},
		"words for a certificate":        {"ca_pem", func(n *state.Node) { n.CAPEM = "words" }},
	} {
		node := keptNode()
		c.how(&node)
		got, err := KeptNode(node)
		if Unfit(err) != c.field || got != (state.Node{}) {
			t.Errorf("%s: %+v, %v, want its %s refused", name, got, err, c.field)
		} else if want := "its " + c.field + " is not one this program writes"; err.Error() != want {
			t.Errorf("%s: it says %q, want %q", name, err, want)
		}
	}
}

// An enrollment is held to the same.
func TestWhatIsKeptOfAnEnrollment(t *testing.T) {
	good := state.Enrollment{EnrollmentID: "enr_01", PreauthKey: "tskey-auth", Nonce: "nonce", ExpiresAt: "2026-09-06T12:00:00Z",
		HeadURL: "https://head.example/", Origin: "https://control.example", GatewayAddr: "fd06:6e7:0:1::9", GatewayPort: 443, GatewayCA: testCA(1)}
	want := good
	want.HeadURL = "https://head.example"
	if got, err := KeptEnrollment(good); err != nil || got != want {
		t.Errorf("kept %+v, %v\nwant %+v", got, err, want)
	}
	for field, how := range map[string]func(*state.Enrollment){
		"enrollment_id": func(e *state.Enrollment) { e.EnrollmentID = "enr 01" },
		"preauth_key":   func(e *state.Enrollment) { e.PreauthKey = "" },
		"nonce":         func(e *state.Enrollment) { e.Nonce = "a\nb" },
		"expires_at":    func(e *state.Enrollment) { e.ExpiresAt = "soon\x1b[2J" },
		"head_url":      func(e *state.Enrollment) { e.HeadURL = "" },
		"origin":        func(e *state.Enrollment) { e.Origin = "nowhere" },
		"gateway_addr":  func(e *state.Enrollment) { e.GatewayAddr = "::1" },
		"gateway_port":  func(e *state.Enrollment) { e.GatewayPort = -1 },
		"gateway_ca":    func(e *state.Enrollment) { e.GatewayCA = "words" },
	} {
		e := good
		how(&e)
		if got, err := KeptEnrollment(e); Unfit(err) != field || got != (state.Enrollment{}) {
			t.Errorf("its %s: %+v, %v", field, got, err)
		}
	}
}

// Any address a first join takes for a control server is kept, and two ways to
// write one are one.
func TestAnAddressAFirstJoinTakesIsKept(t *testing.T) {
	for _, head := range []string{"https://head.example", "http://127.0.0.1:8080", "http://10.0.0.1", "HTTPS://Head.Example:443/", "https://head.example/path"} {
		n := keptNode()
		n.HeadURL = head
		got, err := KeptNode(n)
		if err != nil {
			t.Errorf("%s: %v", head, err)
			continue
		}
		if _, err := EnvFromNode(got, EnrollmentOptions{StateDir: "/state"}); err != nil || !SameHead(got.HeadURL, head) {
			t.Errorf("%s is kept as %s: %v", head, got.HeadURL, err)
		}
	}
	for _, c := range []struct {
		a, b string
		same bool
	}{
		{"https://head.example", "https://head.example/", true},
		{"HTTPS://HEAD.example:443", "https://head.example", true},
		{" https://head.example ", "https://head.example", true},
		{"https://head.example", "https://head.example.other", false},
		{"https://head.example", "http://head.example", false},
		{"https://head.example", "https://head.example:8443", false},
		{"https://head.example", "", false},
		{"", "", false},
		{" ", "/", false},
	} {
		if SameHead(c.a, c.b) != c.same || SameHead(c.b, c.a) != c.same {
			t.Errorf("SameHead(%q, %q) is not %t", c.a, c.b, c.same)
		}
	}
}

// The engine's state is kept with the control server and the name of the identity
// that is kept, and not with those that were in it.
func TestTheEnginesStateIsKeptForTheIdentity(t *testing.T) {
	machine, err := key.NewMachine().MarshalText()
	if err != nil {
		t.Fatal(err)
	}
	prefs := ipn.NewPrefs()
	prefs.ControlURL, prefs.Hostname = "https://another.example", "another"
	prefs.Persist = &persist.Persist{PrivateNodeKey: key.NewNode(), NodeID: "n1", UserProfile: tailcfg.UserProfile{LoginName: "node@example"}}
	profiles, err := json.Marshal(map[string]ipn.LoginProfile{"ab12": {ID: "ab12", Key: "profile-ab12", Name: "node@example", NodeID: "n1"}})
	if err != nil {
		t.Fatal(err)
	}
	was := map[ipn.StateKey][]byte{ipn.MachineKeyStateKey: machine, ipn.CurrentProfileStateKey: []byte("profile-ab12"),
		ipn.KnownProfilesStateKey: profiles, "profile-ab12": prefs.ToBytes()}
	raw, err := json.Marshal(was)
	if err != nil {
		t.Fatal(err)
	}
	node, err := KeptNode(keptNode())
	if err != nil {
		t.Fatal(err)
	}
	kept, err := KeptEngineState(raw, "/state", &node, nil)
	if err != nil {
		t.Fatal(err)
	}
	var now map[ipn.StateKey][]byte
	if err := json.Unmarshal(kept, &now); err != nil {
		t.Fatal(err)
	}
	got := ipn.NewPrefs()
	if err := ipn.PrefsFromBytes(now["profile-ab12"], got); err != nil {
		t.Fatal(err)
	}
	if got.ControlURL != node.HeadURL || got.Hostname != node.Hostname || !got.WantRunning || !bytes.Equal(now[ipn.MachineKeyStateKey], machine) {
		t.Errorf("kept with %s and %s, running %t", got.ControlURL, got.Hostname, got.WantRunning)
	}
	// With an enrollment there may be none yet.
	waiting := state.Enrollment{EnrollmentID: "enr_01", PreauthKey: "tskey-auth", Nonce: "nonce", HeadURL: "https://head.example"}
	if kept, err := KeptEngineState(nil, "/state", nil, &waiting); err != nil || kept != nil {
		t.Errorf("with an enrollment and no state: %q, %v", kept, err)
	}
	if _, err := KeptEngineState(nil, "/state", &node, nil); err == nil {
		t.Error("an identity with no keys was kept")
	}
}

// The address of the control server is shown to a person, who is asked whether it is
// the right one. One that reads as another than a client goes to is not kept.
func TestAnAddressThatReadsAsAnotherIsNotKept(t *testing.T) {
	for _, head := range []string{"https://head.example@other.example", "https://h\u0435ad.example/?", "http://h\u0435ad.example",
		"https://other.example/ (the right one)", "https://other.example#https://head.example", "ftp://head.example", "head.example", "https:head.example"} {
		if kept, err := keptHead(head); Unfit(err) != "head_url" {
			t.Errorf("%q is kept as %q, %v", head, kept, err)
		}
	}
	for head, want := range map[string]string{"https://HEAD.example:443/": "https://head.example", "http://10.0.0.1:8080/": "http://10.0.0.1:8080",
		"https://head.example/net": "https://head.example/net", "http://[fd00::1]:8080": "http://[fd00::1]:8080"} {
		if kept, err := keptHead(head); err != nil || kept != want {
			t.Errorf("%q is kept as %q, %v, want %q", head, kept, err, want)
		}
	}
}
