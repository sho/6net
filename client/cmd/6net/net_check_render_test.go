package main

import (
	"bytes"
	"flag"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
)

var updateNetCheck = flag.Bool("update-net-check", false, "update network check CLI fixtures")

func TestNetCheckRenderFixtures(t *testing.T) {
	now := time.Date(2026, 11, 14, 9, 0, 0, 0, time.UTC)
	fresh := networkCheck{ReadAt: now, WrittenAt: now.Add(-5 * time.Second), Probe: &state.UDPProbe{
		ObservedAt: now.Add(-20 * time.Second), UDP: true, IPv4: true, GlobalV4: "192.0.2.4:41641",
	}}
	fresh.PeerPaths = []state.PeerPath{
		{Address: "fd06:6e7:0:1::b", Path: "direct"},
		{Address: "fd06:6e7:0:1::c", Path: "derp", Relay: "test"},
	}
	negative := fresh
	negative.Probe = &state.UDPProbe{ObservedAt: fresh.Probe.ObservedAt}
	missing := fresh
	missing.Probe = nil
	missing.PeerPaths = nil
	idle := fresh
	idle.Probe = &state.UDPProbe{ObservedAt: now.Add(-5 * time.Minute), UDP: true}
	stale := fresh
	stale.WrittenAt = now.Add(-5 * time.Minute)
	stale.Stale = true
	stale.Probe = &state.UDPProbe{ObservedAt: now.Add(-5 * time.Minute), UDP: true, GlobalV4: "192.0.2.4:41641"}
	private := fresh
	private.Endpoints = &state.NetCheck{WrittenAt: fresh.WrittenAt, Peers: []tsnode.PeerDiagnostic{
		{PeerPath: tsnode.PeerPath{Address: "fd06:6e7:0:1::b", Path: "direct", Via: "192.0.2.5:41641"}, Endpoints: []string{"192.0.2.5:41641", "192.0.2.6:41641"}},
		{PeerPath: tsnode.PeerPath{Address: "fd06:6e7:0:1::c", Path: "derp", Relay: "test"}, Endpoints: []string{}},
	}}
	unavailableCandidates := private
	unavailableCandidates.Endpoints = &state.NetCheck{WrittenAt: fresh.WrittenAt, Peers: []tsnode.PeerDiagnostic{
		{PeerPath: tsnode.PeerPath{Address: "fd06:6e7:0:1::b", Path: "idle"}, EndpointsUnavailable: true},
	}}
	for name, check := range map[string]networkCheck{"candidates_unavailable": unavailableCandidates, "fresh": fresh, "idle": idle, "negative": negative, "unavailable": missing, "stale": stale, "endpoints": private} {
		t.Run(name, func(t *testing.T) {
			var out bytes.Buffer
			renderNetCheck(&out, check)
			path := filepath.Join("testdata", "net_check_"+name+".txt")
			if *updateNetCheck {
				if err := os.WriteFile(path, out.Bytes(), 0644); err != nil {
					t.Fatal(err)
				}
				return
			}
			want, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			if out.String() != string(want) {
				t.Fatalf("render changed:\n%s\nwant:\n%s", &out, want)
			}
		})
	}
}

// net check repeats status's line for the overlay ingress filter, and says
// nothing of it where there is none.
func TestNetCheckSaysWhetherTheIngressFilterIsInstalled(t *testing.T) {
	now := time.Date(2026, 11, 14, 9, 0, 0, 0, time.UTC)
	check := networkCheck{ReadAt: now, WrittenAt: now.Add(-5 * time.Second)}

	var out bytes.Buffer
	renderNetCheck(&out, check)
	if strings.Contains(out.String(), "ingress filter") {
		t.Fatalf("a check with no filter rendered a line for one:\n%s", out.String())
	}

	check.Ingress = &state.IngressStatus{Installed: true, Tables: "both", DroppedToOverlay: 2}
	out.Reset()
	renderNetCheck(&out, check)
	if want := "Overlay ingress filter: installed, both tables; dropped 2 to the overlay, 0 from it and 0 ICMPv6 errors about it that arrived on another interface, and 0 for it that were leaving by one\n"; !strings.Contains(out.String(), want) {
		t.Fatalf("net check does not say %q:\n%s", want, out.String())
	}

	// The filter's status has its own age: the rest being fresh does not
	// make it so.
	check.IngressStale = true
	out.Reset()
	renderNetCheck(&out, check)
	if want := "leaving by one; the daemon has not confirmed this lately\n"; !strings.Contains(out.String(), want) {
		t.Fatalf("net check does not say %q:\n%s", want, out.String())
	}
	check.IngressStale = false

	// Before the daemon has written anything else, the filter is what there
	// is to say, and it is said.
	out.Reset()
	renderNetCheck(&out, networkCheck{ReadAt: now, Stale: true, NoSnapshot: true, Ingress: &state.IngressStatus{Reason: "no nf_tables"}})
	for _, want := range []string{"Daemon observations: none yet", "Overlay ingress filter: NOT INSTALLED", "(no nf_tables)"} {
		if !strings.Contains(out.String(), want) {
			t.Fatalf("net check before the first snapshot does not say %q:\n%s", want, out.String())
		}
	}

	check.Ingress = &state.IngressStatus{Reason: "operation not permitted"}
	out.Reset()
	renderNetCheck(&out, check)
	if want := "Overlay ingress filter: NOT INSTALLED"; !strings.Contains(out.String(), want) {
		t.Fatalf("net check does not say %q:\n%s", want, out.String())
	}
}
