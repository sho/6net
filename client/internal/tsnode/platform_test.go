package tsnode

import (
	"context"
	"errors"
	"net/netip"
	"slices"
	"testing"

	"tailscale.com/tailcfg"
	"tailscale.com/types/netmap"
)

// The same cases, by the same names, are what control holds its own
// configuration to: a platform name at or under the base domain is one that no
// new device would take for the platform's.
var atOrUnderCases = []struct {
	called, name, base string
	want               bool
}{
	{"defaults", "sixnet.internal", "overlay.internal", false},
	{"equal", "example.test", "example.test", true},
	{"child", "gw.example.test", "example.test", true},
	{"grandchild", "a.gw.example.test", "example.test", true},
	{"suffix_not_label", "team-example.test", "example.test", false},
	{"parent", "example.test", "gw.example.test", false},
	{"sibling", "a.example.test", "b.example.test", false},
	{"name_upper", "GW.Example.Test", "example.test", true},
	{"base_upper", "gw.example.test", "EXAMPLE.TEST", true},
	{"name_final_dot", "gw.example.test.", "example.test", true},
	{"base_final_dot", "gw.example.test", "example.test.", true},
	{"base_only_dot", "gw.example.test", ".", true},
	{"hyphen_before_base", "example-overlay.internal", "overlay.internal", false},
}

func TestANameIsAtOrUnderABaseByWholeLabels(t *testing.T) {
	for _, c := range atOrUnderCases {
		t.Run(c.called, func(t *testing.T) {
			if got := atOrUnder(c.name, c.base); got != c.want {
				t.Errorf("%q at or under %q = %t, want %t", c.name, c.base, got, c.want)
			}
		})
	}
}

// A map's records, by the same cases, give the platform's gateway where the name
// is not under the base domain and nothing where it is.
func TestOnlyANameOutsideTheBaseDomainIsThePlatforms(t *testing.T) {
	for _, c := range atOrUnderCases {
		t.Run(c.called, func(t *testing.T) {
			got := platformRecords([]string{"acme." + c.base}, []tailcfg.DNSRecord{{Name: c.name, Value: "fd06:6e7:0:1::1"}})
			if (len(got) == 0) != c.want {
				t.Errorf("records of %q with the base domain %q = %v", c.name, c.base, got)
			}
		})
	}
}

func TestThePlatformsRecordsAreNoneWhereTheyCannotBeTold(t *testing.T) {
	const platform = "sixnet.internal"
	gateway := tailcfg.DNSRecord{Name: platform, Value: "fd06:6e7:0:1::1"}
	link := tailcfg.DNSRecord{Name: "printer.acme.overlay.internal", Value: "fd06:6e7:0:1::9"}
	for _, c := range []struct {
		name    string
		domains []string
		records []tailcfg.DNSRecord
		want    []tailcfg.DNSRecord
	}{
		{"the platform's beside a link", []string{"acme.overlay.internal"}, []tailcfg.DNSRecord{link, gateway}, []tailcfg.DNSRecord{gateway}},
		{"two organizations under one base", []string{"acme.overlay.internal", "beta.Overlay.Internal."}, []tailcfg.DNSRecord{gateway}, []tailcfg.DNSRecord{gateway}},
		{"the platform's in two organizations", []string{"acme.overlay.internal"},
			[]tailcfg.DNSRecord{gateway, {Name: "SixNet.internal.", Value: "fd06:6e7:0:2::1"}},
			[]tailcfg.DNSRecord{gateway, {Name: "SixNet.internal.", Value: "fd06:6e7:0:2::1"}}},
		{"links alone", []string{"acme.overlay.internal"}, []tailcfg.DNSRecord{link}, nil},
		{"no search domain", nil, []tailcfg.DNSRecord{gateway}, nil},
		{"a search domain of one label", []string{"internal"}, []tailcfg.DNSRecord{gateway}, nil},
		{"an empty search domain", []string{""}, []tailcfg.DNSRecord{gateway}, nil},
		{"one search domain with no base beside one with", []string{"acme.overlay.internal", "internal"}, []tailcfg.DNSRecord{gateway}, nil},
		{"two base domains", []string{"acme.overlay.internal", "acme.other.internal"}, []tailcfg.DNSRecord{gateway}, nil},
		{"two names outside the base domain", []string{"acme.overlay.internal"},
			[]tailcfg.DNSRecord{gateway, {Name: "other.internal", Value: "fd06:6e7:0:1::2"}}, nil},
		{"a second name of another type", []string{"acme.overlay.internal"},
			[]tailcfg.DNSRecord{gateway, {Name: "other.internal", Type: "TXT", Value: "text"}}, nil},
		{"a record of the base domain's own name", []string{"acme.overlay.internal"},
			[]tailcfg.DNSRecord{{Name: "overlay.internal", Value: "fd06:6e7:0:1::9"}, gateway}, []tailcfg.DNSRecord{gateway}},
	} {
		t.Run(c.name, func(t *testing.T) {
			if got := platformRecords(c.domains, c.records); !slices.Equal(got, c.want) {
				t.Errorf("platformRecords = %v, want %v", got, c.want)
			}
		})
	}
}

// A node in two organizations is told both of their gateways, and never one of an
// organization it is not in or an address that a link has.
func TestANodeIsToldTheGatewaysOfTheOrganizationsItIsIn(t *testing.T) {
	prefix := func(a string) netip.Prefix { return netip.PrefixFrom(netip.MustParseAddr(a), 128) }
	nm := &netmap.NetworkMap{SelfNode: (&tailcfg.Node{Addresses: []netip.Prefix{
		prefix("fd06:6e7:0:1::a"), prefix("fd06:6e7:0:2::a"),
	}}).View()}
	nm.DNS = tailcfg.DNSConfig{
		Domains: []string{"acme.overlay.internal", "beta.overlay.internal"},
		ExtraRecords: []tailcfg.DNSRecord{
			{Name: "sixnet.internal", Value: "fd06:6e7:0:2::1"},
			{Name: "sixnet.internal", Value: "fd06:6e7:0:1::1"},
			{Name: "sixnet.internal", Value: "fd06:6e7:0:3::1"},
			{Name: "sixnet.internal", Type: "A", Value: "100.64.0.1"},
			{Name: "printer.acme.overlay.internal", Value: "fd06:6e7:0:1::9"},
		},
	}
	n := &Node{peerMap: func(context.Context) (*netmap.NetworkMap, error) { return nm, nil }}

	named, err := n.NamedGateways(t.Context())
	want := []netip.Addr{netip.MustParseAddr("fd06:6e7:0:1::1"), netip.MustParseAddr("fd06:6e7:0:2::1")}
	if err != nil || !slices.Equal(named, want) {
		t.Errorf("NamedGateways = %v, %v, want %v", named, err, want)
	}
	for _, gateway := range want {
		if _, err := SourceFor(n.grants, gateway); err != nil {
			t.Errorf("the node has no address of its own to reach %s from: %v", gateway, err)
		}
	}

	// A link alone names no gateway, and is a name still.
	nm.DNS.ExtraRecords = nm.DNS.ExtraRecords[4:]
	if named, err := n.NamedGateways(t.Context()); err != nil || len(named) != 0 {
		t.Errorf("NamedGateways of a map with a link alone = %v, %v, want none", named, err)
	}
	if has, err := n.HasNames(t.Context()); err != nil || !has {
		t.Errorf("HasNames of a map with a link = %t, %v", has, err)
	}
	nm.DNS.ExtraRecords = []tailcfg.DNSRecord{{Name: "sixnet.internal", Value: "fd06:6e7:0:3::1"}}
	if has, err := n.HasNames(t.Context()); err != nil || has {
		t.Errorf("HasNames of a map with a name in another organization = %t, %v", has, err)
	}

	nm.SelfNode = (&tailcfg.Node{}).View()
	if named, err := n.NamedGateways(t.Context()); !errors.Is(err, ErrNoAddress) {
		t.Errorf("NamedGateways of a node with no address = %v, %v, want ErrNoAddress", named, err)
	}
	// A failover has no other gateway to ask, and that is no failure of its own.
	if has, err := n.HasNames(t.Context()); err != nil || has {
		t.Errorf("HasNames of a node with no address = %t, %v", has, err)
	}
}
