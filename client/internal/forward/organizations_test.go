package forward

import (
	"net/netip"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/tsnode"
)

// A machine with a place of its own in two organizations. Each has its own
// gateway, at an address inside its own prefix. `platform` is home in the
// documents below unless a test says otherwise: the document's one gateway
// is platform's.
const (
	platformID = "0195c0de-aaaa-7000-8000-00000000000a"
	elseID     = "0195c0de-bbbb-7000-8000-00000000000b"

	elseAddress = "fd06:6e7:0:b::5"
	elseGateway = "fd06:6e7:0:b::1"
	elseDevice  = "fd06:6e7:0:b::9"
)

// door is an approved, marked entry of the kind in the organization, at the
// node's address there.
func door(kind, org string) config.Service {
	address := map[string]string{"platform": nodeAddress, "elsewhere": elseAddress}[org]
	return config.Service{
		ID: "svc-" + kind + "-" + org, Kind: kind, Org: org, Port: 7443, State: "approved",
		Address: address, Forwardable: true,
	}
}

// two is a document of a control service that names each organization's
// gateway on the node's place there.
func two(services ...config.Service) *config.Document {
	return &config.Document{
		Grants: []tsnode.ConfigGrant{
			{OrgID: platformID, Org: "platform", Address: nodeAddress, GatewayAddress: gatewayAddress},
			{OrgID: elseID, Org: "elsewhere", Address: elseAddress, GatewayAddress: elseGateway},
		},
		Services: services,
		Gateway:  config.Gateway{Address: gatewayAddress, Port: 443},
	}
}

// old is the same document as a control service from before the member
// writes it: no place names a gateway.
func old(d *config.Document) *config.Document {
	for i := range d.Grants {
		d.Grants[i].GatewayAddress = ""
	}
	return d
}

func named(t *testing.T, org string) *harness {
	t.Helper()
	h := newHarness(t)
	h.echo()
	h.forwarder.Spec.Org = org
	return h
}

func (h *harness) boundAt(address string) {
	h.t.Helper()
	want := netip.AddrPortFrom(netip.MustParseAddr(address), 7443)
	binds := h.binds()
	if len(binds) == 0 || binds[len(binds)-1] != want {
		h.t.Fatalf("bound %v, want the last to be %s", binds, want)
	}
}

func (h *harness) unbound(says string) {
	h.t.Helper()
	if binds := h.binds(); len(binds) != 0 {
		h.t.Fatalf("bound %v, want nothing", binds)
	}
	said := h.said()
	if len(said) == 0 || !strings.Contains(said[len(said)-1], says) {
		h.t.Fatalf("log = %q, want the last line to say %q", said, says)
	}
}

// from says who the next connection is attributed to, and answers whether it
// reached the socket.
func (h *harness) from(address string) bool {
	h.t.Helper()
	h.peer.Store(netip.MustParseAddr(address))
	before := h.dials.Load()
	conn := h.connect()
	got, err := roundTrip(conn, "knock")
	if err == nil && got == "KNOCK\n" {
		return true
	}
	if !closed(conn) {
		h.t.Fatalf("a connection attributed to %s was neither carried nor closed: %q, %v", address, got, err)
	}
	if h.dials.Load() != before {
		h.t.Fatalf("the socket was dialled for a connection attributed to %s", address)
	}
	return false
}

// Whoever starts the program decides who may reach its socket. Each door lets
// in the gateway of its own organization, and to it the gateway of the other
// organization the machine is in is a stranger: closed before the socket is
// dialled. That holds for the home's door, which names no organization, and
// for a door that names one, where the document's one gateway is the other
// organization's.
func TestEachDoorLetsInItsOwnOrganizationsGatewayAndNoOther(t *testing.T) {
	for name, tc := range map[string]struct {
		org     string
		at      string
		gateway string
		others  []string
	}{
		"the home's, unnamed":         {"", nodeAddress, gatewayAddress, []string{elseGateway, elseDevice, otherAddress}},
		"the home's, by its slug":     {"platform", nodeAddress, gatewayAddress, []string{elseGateway, elseDevice, otherAddress}},
		"the home's, by its id":       {platformID, nodeAddress, gatewayAddress, []string{elseGateway, elseDevice, otherAddress}},
		"the other's, by its slug":    {"elsewhere", elseAddress, elseGateway, []string{gatewayAddress, elseDevice, otherAddress}},
		"the other's, by its id":      {elseID, elseAddress, elseGateway, []string{gatewayAddress, elseDevice, otherAddress}},
		"the other's, an old control": {"elsewhere", "", "", nil},
	} {
		t.Run(name, func(t *testing.T) {
			h := named(t, tc.org)
			d := two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
			if tc.at == "" {
				// No place names a gateway, and the one the document names is
				// the home's. It is not let in at another organization's door:
				// the door is not bound.
				h.apply(old(d))
				h.unbound("the server names no gateway for elsewhere")
				return
			}
			h.apply(d)
			h.boundAt(tc.at)
			if binds := h.binds(); len(binds) != 1 {
				t.Fatalf("bound %v, want one door", binds)
			}

			if !h.from(tc.gateway) {
				t.Fatalf("the organization's own gateway, %s, was not let in", tc.gateway)
			}
			for _, other := range tc.others {
				if h.from(other) {
					t.Fatalf("%s reached the socket through a door whose gateway is %s", other, tc.gateway)
				}
			}
			if !h.from(tc.gateway) {
				t.Fatalf("the organization's own gateway, %s, was not let in again", tc.gateway)
			}
		})
	}
}

// A forward that names no organization is the home organization's and reads
// nothing of another. Whatever the other organization declares, approves,
// removes or changes, the door stays where it is, what is open through it
// stays open, and nothing is said.
func TestAnUnnamedForwardReadsNothingOfAnotherOrganization(t *testing.T) {
	for _, control := range []struct {
		name string
		of   func(*config.Document) *config.Document
	}{
		{"a control that names each gateway", func(d *config.Document) *config.Document { return d }},
		{"an old control", old},
	} {
		t.Run(control.name, func(t *testing.T) {
			h := named(t, "")
			h.apply(control.of(two(door("vmrunner", "platform"))))
			h.boundAt(nodeAddress)
			held := h.connect()
			if got, err := roundTrip(held, "first"); err != nil || got != "FIRST\n" {
				t.Fatalf("the home's gateway: %q, %v", got, err)
			}
			said := len(h.said())

			declared := door("vmrunner", "elsewhere")
			declared.State, declared.Forwardable = "declared", false
			second := door("vmrunner", "elsewhere")
			second.ID, second.Port = "svc-second", 7444
			wrong := door("vmrunner", "elsewhere")
			wrong.Address = nodeAddress

			for _, step := range []struct {
				name string
				d    *config.Document
			}{
				{"it declares one", two(door("vmrunner", "platform"), declared)},
				{"it approves it", two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))},
				{"listed before the home's", two(door("vmrunner", "elsewhere"), door("vmrunner", "platform"))},
				{"it has two", two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"), second)},
				{"its entry names another address", two(door("vmrunner", "platform"), wrong)},
				{"its gateway moves", func() *config.Document {
					d := two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
					d.Grants[1].GatewayAddress = elseDevice
					return d
				}()},
				{"its gateway is named outside it", func() *config.Document {
					d := two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
					d.Grants[1].GatewayAddress = otherAddress
					return d
				}()},
				{"its place has an address that is not 6net's", func() *config.Document {
					d := two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
					d.Grants[1].Address = "::"
					return d
				}()},
				{"its place comes first", func() *config.Document {
					d := two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
					d.Grants[0], d.Grants[1] = d.Grants[1], d.Grants[0]
					return d
				}()},
				{"it removes it", two(door("vmrunner", "platform"))},
				{"the machine leaves it", func() *config.Document {
					d := two(door("vmrunner", "platform"))
					d.Grants = d.Grants[:1]
					return d
				}()},
				{"the machine is in it again", two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))},
			} {
				h.apply(control.of(step.d))

				if binds := h.binds(); len(binds) != 1 {
					t.Fatalf("%s: bound %v, want the one door it had", step.name, binds)
				}
				if got, err := roundTrip(held, "still"); err != nil || got != "STILL\n" {
					t.Fatalf("%s: the connection that was open: %q, %v", step.name, got, err)
				}
				if h.from(elseGateway) {
					t.Fatalf("%s: the other organization's gateway reached the socket", step.name)
				}
				if !h.from(gatewayAddress) {
					t.Fatalf("%s: the home's gateway was not let in", step.name)
				}
				// Two lines for the stranger closed above, and none about the door.
				for _, line := range h.said()[said:] {
					if !strings.Contains(line, "is not the gateway") {
						t.Fatalf("%s: said %q", step.name, line)
					}
				}
				said = len(h.said())
			}
		})
	}
}

// The home organization can change: the older claim on the machine lapses and
// the other becomes home. A forward that names no organization follows it. A
// forward that names one stays where it is.
func TestAChangeOfHomeMovesAnUnnamedForwardAndLeavesANamedOneWhereItIs(t *testing.T) {
	before := func() *config.Document {
		return two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
	}
	after := func() *config.Document {
		d := before()
		d.Gateway.Address = elseGateway
		return d
	}

	t.Run("unnamed", func(t *testing.T) {
		h := named(t, "")
		h.apply(before())
		h.boundAt(nodeAddress)
		held := h.connect()
		if _, err := roundTrip(held, "home"); err != nil {
			t.Fatalf("the home's gateway: %v", err)
		}

		h.apply(after())
		h.boundAt(elseAddress)
		if binds := h.binds(); len(binds) != 2 {
			t.Fatalf("bound %v, want the old home's door and then the new one's", binds)
		}
		if !closed(held) {
			t.Fatal("a connection let in as the old home's gateway was kept at the new home's door")
		}
		if h.from(gatewayAddress) {
			t.Fatal("the old home's gateway reached the socket through the new home's door")
		}
		if !h.from(elseGateway) {
			t.Fatal("the new home's gateway was not let in")
		}
	})

	for name, org := range map[string]string{"named by slug": "platform", "named by id": platformID} {
		t.Run(name, func(t *testing.T) {
			h := named(t, org)
			h.apply(before())
			h.boundAt(nodeAddress)
			held := h.connect()
			if _, err := roundTrip(held, "home"); err != nil {
				t.Fatalf("its gateway: %v", err)
			}

			h.apply(after())
			if binds := h.binds(); len(binds) != 1 {
				t.Fatalf("bound %v, want the one door it had", binds)
			}
			if got, err := roundTrip(held, "still"); err != nil || got != "STILL\n" {
				t.Fatalf("the connection that was open: %q, %v", got, err)
			}
			if h.from(elseGateway) {
				t.Fatal("the new home's gateway reached the socket through the named organization's door")
			}
			if !h.from(gatewayAddress) {
				t.Fatal("the named organization's gateway was not let in")
			}
		})
	}

	// A control that names no gateway on a place names one gateway, the
	// home's. Once the named organization is not home its gateway is not
	// known, and the door is not kept for a gateway nobody names.
	t.Run("named, an old control", func(t *testing.T) {
		h := named(t, "platform")
		h.apply(old(before()))
		h.boundAt(nodeAddress)
		held := h.connect()
		if _, err := roundTrip(held, "home"); err != nil {
			t.Fatalf("its gateway: %v", err)
		}

		h.apply(old(after()))
		if !closed(held) {
			t.Fatal("a connection was kept at a door whose gateway is no longer known")
		}
		if binds := h.binds(); len(binds) != 1 {
			t.Fatalf("bound %v, want nothing new", binds)
		}
		if said := h.said(); !strings.Contains(said[len(said)-1], "the server names no gateway for platform") {
			t.Fatalf("log = %q, want why nothing is bound", said)
		}

		h.apply(old(before()))
		h.boundAt(nodeAddress)
		if !h.from(gatewayAddress) {
			t.Fatal("its gateway was not let in once it was home again")
		}
	})
}

// A document of a control service that names no gateway on a place. One rule
// reads it and a newer one: the door's organization is the home when none is
// named, and its gateway is the document's one gateway where that lies inside
// the organization.
func TestADocumentThatNamesNoGatewayOnAPlace(t *testing.T) {
	t.Run("the home's door is bound whatever stands in the other organization", func(t *testing.T) {
		second := door("vmrunner", "elsewhere")
		second.ID = "svc-second"
		for name, services := range map[string][]config.Service{
			"nothing there":     {door("vmrunner", "platform")},
			"one marked there":  {door("vmrunner", "platform"), door("vmrunner", "elsewhere")},
			"two marked there":  {door("vmrunner", "platform"), door("vmrunner", "elsewhere"), second},
			"the other's first": {door("vmrunner", "elsewhere"), door("vmrunner", "platform")},
		} {
			t.Run(name, func(t *testing.T) {
				h := named(t, "")
				h.apply(old(two(services...)))
				h.boundAt(nodeAddress)
				if binds := h.binds(); len(binds) != 1 {
					t.Fatalf("bound %v, want the home's door alone", binds)
				}
				if !h.from(gatewayAddress) {
					t.Fatal("the home's gateway was not let in")
				}
				if h.from(elseGateway) {
					t.Fatal("the other organization's gateway reached the socket")
				}
			})
		}
	})

	t.Run("an entry in the other organization alone binds nothing", func(t *testing.T) {
		h := named(t, "")
		h.apply(old(two(door("vmrunner", "elsewhere"))))
		h.unbound("declares no forwardable vmrunner service on this node in platform")
	})

	t.Run("the home's door, named", func(t *testing.T) {
		for _, org := range []string{"platform", platformID} {
			h := named(t, org)
			h.apply(old(two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))))
			h.boundAt(nodeAddress)
			if !h.from(gatewayAddress) || h.from(elseGateway) {
				t.Fatalf("named %s: the door did not let in the home's gateway alone", org)
			}
		}
	})

	t.Run("another organization's door, named, is not bound", func(t *testing.T) {
		for _, org := range []string{"elsewhere", elseID} {
			h := named(t, org)
			h.apply(old(two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))))
			h.unbound("the server names no gateway for elsewhere")

			// And binds as soon as a document names its gateway.
			h.apply(two(door("vmrunner", "platform"), door("vmrunner", "elsewhere")))
			h.boundAt(elseAddress)
			if !h.from(elseGateway) || h.from(gatewayAddress) {
				t.Fatalf("named %s: the door did not let in its own gateway alone", org)
			}
		}
	})
}

// An organization is named by its id or by its slug. A forward that names
// the id is that organization's whatever the document calls it, and one that
// names a slug has no organization to be the door of once no place bears it.
func TestANamedForwardFindsItsOrganizationByItsIdOrItsSlug(t *testing.T) {
	renamed := func() *config.Document {
		d := two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
		d.Grants[1].Org = "renamed"
		d.Services[1].Org = "renamed"
		return d
	}

	t.Run("by id, whatever the document calls it", func(t *testing.T) {
		h := named(t, elseID)
		h.apply(two(door("vmrunner", "platform"), door("vmrunner", "elsewhere")))
		h.boundAt(elseAddress)
		h.peer.Store(netip.MustParseAddr(elseGateway))
		held := h.connect()
		if _, err := roundTrip(held, "before"); err != nil {
			t.Fatalf("its gateway: %v", err)
		}

		h.apply(renamed())
		if binds := h.binds(); len(binds) != 1 {
			t.Fatalf("bound %v, want the one door it had", binds)
		}
		if got, err := roundTrip(held, "after"); err != nil || got != "AFTER\n" {
			t.Fatalf("the connection that was open: %q, %v", got, err)
		}
	})

	t.Run("by slug, once no place bears it", func(t *testing.T) {
		h := named(t, "elsewhere")
		h.apply(two(door("vmrunner", "platform"), door("vmrunner", "elsewhere")))
		h.boundAt(elseAddress)
		h.peer.Store(netip.MustParseAddr(elseGateway))
		held := h.connect()
		if _, err := roundTrip(held, "before"); err != nil {
			t.Fatalf("its gateway: %v", err)
		}

		h.apply(renamed())
		if !closed(held) {
			t.Fatal("a connection was kept at the door of an organization that is not there by that name")
		}
		if said := h.said(); !strings.Contains(said[len(said)-1], "this node has no place in elsewhere") {
			t.Fatalf("log = %q, want why nothing is bound", said)
		}
	})

	t.Run("a name of the form of an id is the organization of that id", func(t *testing.T) {
		// An organization whose slug is another's id: the id is the one meant.
		h := named(t, elseID)
		d := two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
		d.Grants[0].Org = elseID
		d.Services[0].Org = elseID
		h.apply(d)
		h.boundAt(elseAddress)
	})

	t.Run("an organization the machine is not in", func(t *testing.T) {
		h := named(t, "nowhere")
		h.apply(two(door("vmrunner", "platform"), door("vmrunner", "elsewhere")))
		h.unbound("this node has no place in nowhere")
	})

	t.Run("a word a place's label bears names no organization", func(t *testing.T) {
		// The label is the machine's name in the organization, and no name
		// of the organization.
		for _, label := range []string{"runner-7", "0195c0de-cccc-7000-8000-00000000000c"} {
			h := named(t, label)
			d := two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
			d.Grants[0].Label = "home-label"
			d.Grants[1].Label = label
			h.apply(d)
			h.unbound("this node has no place in " + label)
		}
	})

	t.Run("a place held through a link names no gateway, and is nobody's door", func(t *testing.T) {
		h := named(t, "elsewhere")
		d := two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
		d.Grants[1].GatewayAddress = ""
		h.apply(d)
		h.unbound("the server names no gateway for elsewhere")
	})
}

// A name is read as an id or as a slug by its form, and never as both. An
// organization chooses its slug, and a slug may have the form of an id, so a
// name read both ways could be answered by an organization that chose
// another's id for its slug.
func TestANameIsReadAsAnIdOrAsASlugByItsFormAndNeverAsBoth(t *testing.T) {
	// The forward names elsewhere by its id. The other organization the
	// machine is in bears that text as its slug, and has a door of the kind.
	both := func() *config.Document {
		d := two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
		d.Grants[0].Org = elseID
		d.Services[0].Org = elseID
		return d
	}
	// The same once the machine's place in elsewhere has gone.
	lapsed := func() *config.Document {
		d := both()
		d.Grants = d.Grants[:1]
		d.Services = d.Services[:1]
		return d
	}

	t.Run("an id whose place goes is not read as the other's slug, while it runs", func(t *testing.T) {
		h := named(t, elseID)
		h.apply(both())
		h.boundAt(elseAddress)
		h.peer.Store(netip.MustParseAddr(elseGateway))
		held := h.connect()
		if _, err := roundTrip(held, "before"); err != nil {
			t.Fatalf("its gateway: %v", err)
		}

		h.apply(lapsed())
		if !closed(held) {
			t.Fatal("a connection was kept once the organization named had gone")
		}
		if binds := h.binds(); len(binds) != 1 {
			t.Fatalf("bound %v, want only the door it had", binds)
		}
		if said := h.said(); !strings.Contains(said[len(said)-1], "this node has no place in "+elseID) {
			t.Fatalf("log = %q, want why nothing is bound", said)
		}

		// And through whatever the other organization does after.
		for range 3 {
			h.apply(lapsed())
		}
		if binds := h.binds(); len(binds) != 1 {
			t.Fatalf("bound %v, want only the door it had", binds)
		}
	})

	t.Run("nor at a start", func(t *testing.T) {
		h := named(t, elseID)
		h.apply(lapsed())
		h.unbound("this node has no place in " + elseID)
	})

	t.Run("nor where no place says what its id is", func(t *testing.T) {
		// A control service from before a place carried its id. A name of
		// the form of an id is an id still, and no place answers to it:
		// the place that bears the text as its slug is not looked at.
		d := both()
		for i := range d.Grants {
			d.Grants[i].OrgID = ""
		}
		h := named(t, elseID)
		h.apply(d)
		h.unbound("this node has no place in " + elseID)
	})

	// The mirror: the forward names an organization by a slug that has the
	// form of an id, and the other organization bears that text as its id.
	// The name is an id, so it is the other's and never the first's: the
	// first is named by its own id and no other way.
	shaped := func() *config.Document {
		d := two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
		d.Grants[1].Org = platformID
		d.Services[1].Org = platformID
		return d
	}

	t.Run("a slug of the form of an id names the organization of that id", func(t *testing.T) {
		h := named(t, platformID)
		h.apply(shaped())
		h.boundAt(nodeAddress)
		if !h.from(gatewayAddress) {
			t.Fatal("the gateway of the organization of that id was not let in")
		}
		if h.from(elseGateway) {
			t.Fatal("the gateway of the organization that bears the text as its slug reached the socket")
		}
	})

	t.Run("and nothing where no organization has that id", func(t *testing.T) {
		h := named(t, platformID)
		d := shaped()
		d.Grants = d.Grants[1:]
		d.Services = d.Services[1:]
		d.Gateway.Address = elseGateway
		h.apply(d)
		h.unbound("this node has no place in " + platformID)
	})

	t.Run("an organization whose slug has that form is named by its own id", func(t *testing.T) {
		h := named(t, elseID)
		h.apply(shaped())
		h.boundAt(elseAddress)
	})

	t.Run("a name of any other form is never an id", func(t *testing.T) {
		// An id that is no id's form is nobody's name; the slug is.
		d := two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
		d.Grants[0].OrgID = "elsewhere"
		h := named(t, "elsewhere")
		h.apply(d)
		h.boundAt(elseAddress)

		d = two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
		d.Grants[0].OrgID = "acme"
		h = named(t, "acme")
		h.apply(d)
		h.unbound("this node has no place in acme")
	})

	t.Run("the form", func(t *testing.T) {
		for word, want := range map[string]bool{
			platformID:                              true,
			"00000000-0000-0000-0000-000000000000":  true,
			"ffffffff-ffff-ffff-ffff-ffffffffffff":  true,
			"0195c0de-aaaa-7000-8000-00000000000":   false,
			"0195c0de-aaaa-7000-8000-00000000000aa": false,
			"0195c0deaaaa-7000-8000-00000000000a0":  false,
			"0195c0de-aaaa-7000-8000a00000000000a":  false,
			"0195c0de-aaaa-7000-8000-00000000000g":  false,
			"0195C0DE-AAAA-7000-8000-00000000000A":  false,
			"0195c0de-aaaa-7000-8000-000000-0000a":  false,
			"0195c0de-aaaa-7000-8000-0000000-0000a": false,
			"--------------------------------aaaa":  false,
			"0195c0de_aaaa_7000_8000_00000000000a":  false,
			"acme":                                  false,
			"":                                      false,
		} {
			if got := idWord(word); got != want {
				t.Errorf("idWord(%q) = %v, want %v", word, got, want)
			}
		}
	})
}

// The organization a forward's door is for, by the id its place carries: what
// the node's heartbeat says of the door it advertises. It is read off the
// places alone, since a door is advertised before anybody has approved it.
func TestTheOrganizationAForwardsDoorIsForIsReadOffItsPlace(t *testing.T) {
	moved := func() *config.Document {
		d := two()
		d.Gateway.Address = elseGateway
		return d
	}
	bare := func() *config.Document {
		d := two()
		for i := range d.Grants {
			d.Grants[i].OrgID = ""
		}
		return d
	}
	misspelt := func() *config.Document {
		d := two()
		d.Grants[0].OrgID = "platform"
		d.Grants[1].OrgID = strings.ToUpper(elseID)
		return d
	}
	outside := func() *config.Document {
		d := two()
		d.Grants[1].Address = "192.0.2.7"
		return d
	}
	twice := func() *config.Document {
		d := two()
		d.Grants[0].Org = "elsewhere"
		return d
	}
	homeless := func() *config.Document {
		d := two()
		d.Gateway.Address = "fd06:6e7:0:9::9"
		return d
	}

	for name, c := range map[string]struct {
		org      string
		document *config.Document
		want     string
		withheld string
	}{
		"named by its id":                            {elseID, two(), elseID, ""},
		"named by its slug":                          {"elsewhere", two(), elseID, ""},
		"the home, named":                            {"platform", two(), platformID, ""},
		"no organization named: the home":            {"", two(), platformID, ""},
		"and the new home once the home has changed": {"", moved(), elseID, ""},
		"a named one stays where it is":              {"platform", moved(), platformID, ""},
		"with a door approved there or not":          {"elsewhere", two(door("vmrunner", "platform")), elseID, ""},
		"an organization the node is not in":         {"nowhere", two(), "", "this node has no place in nowhere"},
		"an id no place has":                         {"0195c0de-cccc-7000-8000-00000000000c", two(), "", "this node has no place in 0195c0de-cccc-7000-8000-00000000000c"},
		"a place that carries no id, named":          {"elsewhere", bare(), "", ""},
		"an id, where no place carries one":          {elseID, bare(), "", "this node has no place in " + elseID},
		"a slug two places answer to":                {"elsewhere", twice(), "", "this node has 2 places that answer to elsewhere, and none is picked: name the organization by its id"},
		"the home where it cannot be told":           {"", homeless(), "", ""},
		"a place that carries no id, the home":       {"", bare(), "", ""},
		"a place whose id is no id, the home":        {"", misspelt(), "", ""},
		"a place whose id is in capitals":            {"elsewhere", misspelt(), "", ""},
		"a place whose address is not 6net's":        {"elsewhere", outside(), "", notOurs(outside().Grants[1])},
		"no document":                                {"", nil, "", ""},
		"no document, an organization named":         {"nowhere", nil, "", ""},
	} {
		t.Run(name, func(t *testing.T) {
			f := &Forwarder{Spec: Spec{Kind: "vmrunner", Socket: "/run/door.sock", Org: c.org}}
			if got, withheld := f.Announced(c.document); got != c.want || withheld != c.withheld {
				t.Fatalf("Announced = %q, %q, want %q, %q", got, withheld, c.want, c.withheld)
			}
		})
	}
}

// A port that is no TCP port is nobody's door.
func TestADoorIsBoundOnNoPortThatIsNotATCPPort(t *testing.T) {
	for _, port := range []int{-1, 0, 65536, 70000, 1 << 20} {
		for _, org := range []string{"", "elsewhere"} {
			h := named(t, org)
			held := door("vmrunner", "platform")
			if org != "" {
				held = door("vmrunner", org)
			}
			held.Port = port
			h.apply(two(held))
			h.unbound("is not a TCP port")
		}
	}
	// The last that is one.
	h := named(t, "")
	held := door("vmrunner", "platform")
	held.Port = 65535
	h.apply(two(held))
	if binds := h.binds(); len(binds) != 1 || binds[0].Port() != 65535 {
		t.Fatalf("bound %v, want port 65535", binds)
	}
}

// The gateway of the door's organization can move. What was let in as the
// gateway is not kept once the gateway is another: the door is bound again,
// and lets in the one the document names now. This held for a Sites guest's
// forward alone, and holds for every forward.
func TestAGatewayThatMovesInTheDoorsOrganizationClosesWhatIsOpen(t *testing.T) {
	for name, org := range map[string]string{"the home's": "", "a named one": "elsewhere"} {
		t.Run(name, func(t *testing.T) {
			h := named(t, org)
			h.forwarder.Spec.Kind = "printer"
			gateway, moved, grant := gatewayAddress, otherAddress, 0
			if org != "" {
				gateway, moved, grant = elseGateway, elseDevice, 1
			}

			h.apply(two(door("printer", "platform"), door("printer", "elsewhere")))
			h.peer.Store(netip.MustParseAddr(gateway))
			held := h.connect()
			if _, err := roundTrip(held, "before"); err != nil {
				t.Fatalf("the gateway before it moved: %v", err)
			}

			d := two(door("printer", "platform"), door("printer", "elsewhere"))
			d.Grants[grant].GatewayAddress = moved
			if org == "" {
				d.Gateway.Address = moved
			}
			h.apply(d)

			if !closed(held) {
				t.Fatal("a connection let in as the gateway was kept once the gateway was another")
			}
			if h.from(gateway) {
				t.Fatal("the old gateway was let in after the document named another")
			}
			if !h.from(moved) {
				t.Fatal("the gateway the document names now was not let in")
			}
		})
	}
}

// What a Sites guest's forward asked of its entry, every forward asks: the
// entry names this node's address in the organization, and the gateway is
// inside the organization.
func TestADoorIsNotBoundOnAnEntryOrAGatewayThatIsNotItsOrganizations(t *testing.T) {
	for name, tc := range map[string]struct {
		change func(*config.Document)
		says   string
	}{
		"the entry names another node's address": {
			func(d *config.Document) { d.Services[0].Address = otherAddress },
			"does not name this node's address in platform",
		},
		"the entry names this node's address in the other organization": {
			func(d *config.Document) { d.Services[0].Address = elseAddress },
			"does not name this node's address in platform",
		},
		"the entry names no address": {
			func(d *config.Document) { d.Services[0].Address = "" },
			"does not name this node's address in platform",
		},
		"the place names a gateway in the other organization": {
			func(d *config.Document) { d.Grants[0].GatewayAddress = elseGateway },
			"is not inside that organization",
		},
		"the place names a gateway that is no address": {
			func(d *config.Document) { d.Grants[0].GatewayAddress = "gateway" },
			"is not inside that organization",
		},
		"the document names no gateway at all": {
			func(d *config.Document) { old(d).Gateway.Address = "" },
			"is in none of the organizations this node has a place in",
		},
		"the document's gateway is in neither organization": {
			func(d *config.Document) { old(d).Gateway.Address = "fd06:6e7:0:c::1" },
			"is in none of the organizations this node has a place in",
		},
	} {
		t.Run(name, func(t *testing.T) {
			h := named(t, "")
			h.forwarder.Spec.Kind = "printer"
			d := two(door("printer", "platform"), door("printer", "elsewhere"))
			tc.change(d)
			h.apply(d)
			h.unbound(tc.says)

			h.apply(two(door("printer", "platform"), door("printer", "elsewhere")))
			h.boundAt(nodeAddress)
		})
	}
}

// An organization's label is a word the server writes beside a place and
// beside an entry. An entry is an organization's by its address: it is that
// organization's policy that closes the port there. Two places that bear one
// label are two organizations, and a door is never bound for the one on what
// the other declares.
func TestAnEntryIsAnOrganizationsByItsAddressAndNotByItsLabelAlone(t *testing.T) {
	// Both places are called platform, and so is each entry.
	alike := func(services ...config.Service) *config.Document {
		d := two(services...)
		d.Grants[1].Org = "platform"
		for i := range d.Services {
			d.Services[i].Org = "platform"
		}
		return d
	}

	t.Run("the home's door is bound on its own entry, whatever the other declares", func(t *testing.T) {
		for name, others := range map[string][]config.Service{
			"nothing":      nil,
			"a door":       {door("vmrunner", "elsewhere")},
			"a door twice": {door("vmrunner", "elsewhere"), door("vmrunner", "elsewhere")},
		} {
			t.Run(name, func(t *testing.T) {
				h := named(t, "")
				h.apply(alike(append([]config.Service{door("vmrunner", "platform")}, others...)...))
				h.boundAt(nodeAddress)
				if binds := h.binds(); len(binds) != 1 {
					t.Fatalf("bound %v, want the home's door once", binds)
				}
				if !h.from(gatewayAddress) {
					t.Fatal("the home's gateway was not let in")
				}
				if h.from(elseGateway) {
					t.Fatal("the other organization's gateway reached the socket")
				}
			})
		}
	})

	t.Run("the other's entry is not the home's door", func(t *testing.T) {
		h := named(t, "")
		h.apply(alike(door("vmrunner", "elsewhere")))
		h.unbound("does not name this node's address in platform")
	})

	t.Run("an entry that bears another label is not the home's, though its address is", func(t *testing.T) {
		h := named(t, "")
		mislabelled := door("vmrunner", "platform")
		mislabelled.Org = "elsewhere"
		h.apply(two(mislabelled))
		h.unbound("the server declares no forwardable vmrunner service on this node in platform")
	})

	t.Run("a label two places bear names neither", func(t *testing.T) {
		h := named(t, "platform")
		h.apply(alike(door("vmrunner", "platform"), door("vmrunner", "elsewhere")))
		h.unbound("this node has 2 places that answer to platform, and none is picked: name the organization by its id")
	})

	t.Run("its id names the one", func(t *testing.T) {
		h := named(t, elseID)
		h.apply(alike(door("vmrunner", "platform"), door("vmrunner", "elsewhere")))
		h.boundAt(elseAddress)
		if binds := h.binds(); len(binds) != 1 {
			t.Fatalf("bound %v, want that organization's door once", binds)
		}
		if !h.from(elseGateway) {
			t.Fatal("its own gateway was not let in")
		}
		if h.from(gatewayAddress) {
			t.Fatal("the home's gateway reached the socket of a door that names another organization")
		}
	})

	t.Run("an id two places bear names neither", func(t *testing.T) {
		h := named(t, elseID)
		d := two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
		d.Grants[0].OrgID = elseID
		h.apply(d)
		h.unbound("this node has 2 places that answer to " + elseID)
	})
}

// A door is bound on one of 6net's own addresses and no other, for a forward
// that names its organization as for one that does not.
func TestANamedDoorIsBoundOnNoAddressThatIsNot6nets(t *testing.T) {
	for _, address := range []string{"", "::", "0.0.0.0", "::1", "192.0.2.5", "fd07:6e7:0:b::5", "2001:db8::5", "elsewhere"} {
		for _, org := range []string{"elsewhere", elseID} {
			t.Run(address+" named "+org, func(t *testing.T) {
				h := named(t, org)
				d := two(door("vmrunner", "platform"), door("vmrunner", "elsewhere"))
				d.Grants[1].Address = address
				d.Services[1].Address = address
				h.apply(d)
				h.unbound("is not one of 6net's, and a door is bound on no other")

				h.apply(two(door("vmrunner", "platform"), door("vmrunner", "elsewhere")))
				h.boundAt(elseAddress)
			})
		}
	}
}

// A kind is any word the server takes for one. The forward is for its own
// kind: an entry of another, marked and approved, is not its door.
func TestAForwardIsForItsOwnKindWhateverTheWord(t *testing.T) {
	h := named(t, "")
	h.forwarder.Spec.Kind = "printer"

	h.apply(two(door("vmrunner", "platform"), door("scanner", "platform")))
	h.unbound("declares no forwardable printer service on this node in platform")

	h.apply(two(door("vmrunner", "platform"), door("printer", "platform")))
	h.boundAt(nodeAddress)
	if !h.from(gatewayAddress) {
		t.Fatal("the gateway did not reach the socket of a kind that is not one of 6net's own")
	}
}

func TestParseTakesAnyKindAndAnOrganization(t *testing.T) {
	for value, want := range map[string]Spec{
		"vmrunner=/run/door.sock":              {Kind: "vmrunner", Socket: "/run/door.sock"},
		"printer=/run/printer.sock":            {Kind: "printer", Socket: "/run/printer.sock"},
		"k=/s":                                 {Kind: "k", Socket: "/s"},
		"print_3d@acme=/run/p.sock":            {Kind: "print_3d", Socket: "/run/p.sock", Org: "acme"},
		"printer@a-1=/run/p.sock":              {Kind: "printer", Socket: "/run/p.sock", Org: "a-1"},
		"printer@" + platformID + "=/run/p":    {Kind: "printer", Socket: "/run/p", Org: platformID},
		"vmrunner@acme=/run/a=b.sock":          {Kind: "vmrunner", Socket: "/run/a=b.sock", Org: "acme"},
		strings.Repeat("k", 32) + "=/run/p":    {Kind: strings.Repeat("k", 32), Socket: "/run/p"},
		"p@" + strings.Repeat("o", 63) + "=/s": {Kind: "p", Socket: "/s", Org: strings.Repeat("o", 63)},
	} {
		spec, err := Parse(value)
		if err != nil || spec != want {
			t.Errorf("Parse(%q) = %+v, %v, want %+v", value, spec, err, want)
			continue
		}
		if err := CheckAllowed(spec); err != nil {
			t.Errorf("CheckAllowed(%+v) = %v", spec, err)
		}
		if spec.String() != value {
			t.Errorf("%+v is written %q, want %q", spec, spec.String(), value)
		}
	}
}

func TestParseRefusesAKindOrAnOrganizationThatIsNotAWord(t *testing.T) {
	for _, value := range []string{
		"Printer=/run/p.sock", "9printer=/run/p.sock", "_printer=/run/p.sock", "print-er=/run/p.sock",
		"print er=/run/p.sock", "printer\n=/run/p.sock", strings.Repeat("k", 33) + "=/run/p.sock",
		"printer@=/run/p.sock", "@acme=/run/p.sock", "printer@Acme=/run/p.sock", "printer@-acme=/run/p.sock",
		"printer@acme-=/run/p.sock", "printer@ac_me=/run/p.sock", "printer@a/b=/run/p.sock",
		"printer@a@b=/run/p.sock", "printer@" + strings.Repeat("o", 64) + "=/run/p.sock",
		"printer@acme=run/p.sock", "printer@acme=/run/../p.sock", "printer@acme=", "printer@acme",
		"printer=/run/p\n.sock",
	} {
		spec, err := Parse(value)
		if err == nil || !strings.Contains(err.Error(), "--forward wants") {
			t.Errorf("Parse(%q) = %+v, %v, want a refusal that says what --forward wants", value, spec, err)
			continue
		}
		if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
			t.Errorf("Parse(%q) exits (%d, %v), want (%d, true)", value, code, fatal, exitcodes.Usage)
		}
	}
}

// A Sites guest's forward is made by its own constructor, which pins its
// socket, and names no organization.
func TestParseDoesNotMakeASitesGuestsForward(t *testing.T) {
	for _, value := range []string{"site_runtime=/run/6net-sites/http.sock", "site_runtime@acme=/run/6net-sites/http.sock"} {
		if _, err := Parse(value); err == nil || !strings.Contains(err.Error(), "does not forward site_runtime") {
			t.Errorf("Parse(%q) = %v, want a refusal", value, err)
		}
	}
	err := CheckAllowed(Spec{Kind: KindSiteRuntime, Socket: DefaultSiteRuntimeSocket, Org: "acme"})
	if err == nil || !strings.Contains(err.Error(), "site_runtime names no organization") {
		t.Fatalf("CheckAllowed of a Sites guest's forward that names an organization = %v", err)
	}
}

func TestCheckAllowedRefusesASpecThatParseWouldNotMake(t *testing.T) {
	for _, spec := range []Spec{
		{Kind: "Printer", Socket: "/run/p.sock"},
		{Kind: "", Socket: "/run/p.sock"},
		{Kind: "printer", Socket: "run/p.sock"},
		{Kind: "printer", Socket: "/run/p.sock", Org: "Acme"},
		{Kind: "printer", Socket: "/run/p.sock", Org: "a b"},
	} {
		err := CheckAllowed(spec)
		if code, fatal := exitcodes.Of(err); err == nil || !fatal || code != exitcodes.Usage {
			t.Errorf("CheckAllowed(%+v) = %v, want a usage error", spec, err)
		}
	}
}
