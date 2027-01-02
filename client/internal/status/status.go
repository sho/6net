// Package status is `6net status`: the four questions a
// person standing at a machine must be able to answer, and nothing else.
//
//   - Is this machine enrolled at all?
//   - Has it joined the overlay?
//   - Is the daemon running?
//   - What does it hold, and what is it serving?
//
// It answers all four from the state directory, because it has nothing else to
// answer from: `status` is a separate process from `serve`, so there is no live
// tsnet node to interrogate and no config cursor to read — config.Client's
// restarts at NoRevision in every process by design. What the daemon knows, the
// daemon writes down (state.Status), and this package composes that with the
// identity and the enrollment beside it.
//
// **None of the four is an error.** "Not enrolled" is the first step, not a
// failure, and a person who typed `status` to find out has not done anything
// wrong — so every one of them exits 0, and only a state directory that cannot
// be read is a non-zero.
//
// Snapshot is a plain struct and Render is pure. The clock arrives as an
// argument for the same reason: an age is the load-bearing number here, and one
// that could not be fixed could not be tested byte for byte.
package status

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net"
	"strconv"
	"strings"
	"time"

	"github.com/sho/6net/client/internal/advert"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/product"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
	"github.com/sho/6net/client/internal/version"
)

// StaleAfter is how old a snapshot has to be before it is presented as one
// nobody is refreshing.
//
// Three heartbeats (report.DefaultInterval is thirty seconds), because the
// daemon rewrites the snapshot on every beat as well as on every document: two
// would flag a node that lost a single beat to a slow network, and anything
// longer would present a dead daemon's document as the current one for minutes.
const StaleAfter = 90 * time.Second

// State is which of the answers a snapshot is. They are ordered as a
// machine passes through them.
type State string

const (
	// NotEnrolled: nothing on disk. Run `6net join` to begin.
	NotEnrolled State = "not_enrolled"
	// Enrolled: material earned and never spent. The answer is to start the
	// daemon, which is what exchanges it.
	Enrolled State = "enrolled"
	// Joined: an identity, and no snapshot beside it. The node is on the
	// overlay and the daemon is not running.
	Joined State = "joined"
	// Live: an identity and a snapshot. Everything below is populated.
	Live State = "live"
	// NoPlace: the daemon is running and the head gives this device no
	// address, because it has no place in any organization. The daemon waits
	// and writes this again as it does, so Age and Stale say whether it still
	// is. SignInExpired is filled where a lapsed sign-in is why.
	NoPlace State = "no_place"
	// GatewayUnconfirmed: a program has joined the network, is running, and has
	// sent nothing to 6net yet: the network has not named the gateway, or the one
	// it names shows a certificate this machine was not told to trust
	// (Snapshot.GatewayReason). The program writes it again as it goes on, so Age
	// and Stale say whether it still does. It is the one state of a running
	// program that a machine with no identity can have.
	GatewayUnconfirmed State = "gateway_unconfirmed"
	// Revoked: an identity that was withdrawn, as the daemon wrote down when it
	// learned so and stopped. Age is how long ago that was.
	Revoked State = "revoked"
	// Stopped: the daemon ended and wrote down that it did, when and why
	// (Snapshot.Stopped). Age is how long ago. It is never Stale: no daemon
	// is meant to be refreshing it. A daemon that ended without a word (a
	// crash, a kill, a power cut) leaves its last snapshot as it was, which
	// reads as Live, or NoPlace, and Stale once it is StaleAfter old.
	Stopped State = "stopped"
	// Unreadable: an identity this process may not open and no snapshot it
	// can read, which is a person without sudo reading a daemon that has
	// written nothing they may see. Whether the node joined is the daemon's to
	// say, and it has said nothing readable, so this does not claim Joined.
	Unreadable State = "unreadable"
)

// Snapshot is the whole of what `6net status` says, in one struct, so that
// `--json` and the rendered block cannot disagree.
//
// Fields below Revision are meaningful only in the state that fills them; the
// State field says which one that is, and Render reads nothing a state did not
// fill. Revision is state.NoRevision where there is no document, never zero:
// revision 0 is a real document.
type Snapshot struct {
	State      State  `json:"state"`
	Connector  string `json:"connector"`
	NodeCapver int    `json:"node_capver"`

	// The identity, from node.json.
	NodeID   string `json:"node_id,omitempty"`
	Hostname string `json:"hostname,omitempty"`
	HeadURL  string `json:"head_url,omitempty"`

	// EnrollmentID is the unspent enrollment's, and only Enrolled has one, and
	// GatewayUnconfirmed where the machine has no identity yet.
	EnrollmentID string `json:"enrollment_id,omitempty"`

	Revision int64 `json:"revision"`

	// Age is how long ago the daemon wrote the snapshot, measured against the
	// clock Load was handed. Stale says that is long enough to doubt it.
	//
	// It stays out of the wire form under its own name: a time.Duration
	// marshals as nanoseconds, and MarshalJSON restates it as age_seconds.
	Age   time.Duration `json:"-"`
	Stale bool          `json:"stale,omitempty"`

	// Stopped is the daemon's last word, and only the state Stopped has one:
	// when it ended, why (state.StoppedAsked and the others) and the
	// code its process ended with. Age is then the time since it ended, and
	// Name, Organizations and SignInExpired are what the daemon last wrote
	// while it ran.
	Stopped *state.Stopped `json:"stopped,omitempty"`

	// Unheard is how long the mothership has taken no heartbeat from this
	// node, and zero until that is StaleAfter: the daemon is running and
	// writing, and what it sends is not arriving, so other machines may not
	// reach this one either. It travels as unheard_seconds, as Age does.
	Unheard time.Duration `json:"-"`

	// GatewayReason is why the gateway is not confirmed, where that does not end by
	// itself, and only the state GatewayUnconfirmed has one
	// (state.Status.GatewayReason). Without one the program waits for the network to
	// name the gateway. One that a reader does not know does not end by itself
	// either.
	GatewayReason string `json:"gateway_reason,omitempty"`

	// Enrollments is there while the daemon takes no enrollments that a command
	// here leaves for it, and only the states of a daemon that runs have it, where
	// they are not Stale. That it is absent does not say that the daemon takes them, and
	// it is not about EnrollmentID (state.EnrollmentsStatus).
	Enrollments *state.EnrollmentsStatus `json:"enrollments,omitempty"`

	// Name is this machine's 6net name, as the daemon last wrote it:
	// cedar.morgan.northwind.6net.io.
	Name string `json:"name,omitempty"`

	Relayed   bool   `json:"relayed,omitempty"`
	Endpoint  string `json:"endpoint,omitempty"`
	Interface string `json:"interface,omitempty"`
	// Ingress is the overlay ingress filter as the daemon last wrote it, and
	// nil where there is none. See state.IngressStatus. It has a file of its
	// own, so it is here in every state a daemon can be running in, not only
	// once a config document has been applied. IngressStale says the daemon
	// has not written it for StaleAfter.
	Ingress         *state.IngressStatus `json:"ingress,omitempty"`
	IngressStale    bool                 `json:"ingress_stale,omitempty"`
	PeerPaths       []state.PeerPath     `json:"peer_paths"`
	PathsIncomplete bool                 `json:"paths_incomplete,omitempty"`

	Organizations []state.OrgStatus     `json:"organizations,omitempty"`
	Services      []state.ServiceStatus `json:"services,omitempty"`
	Egress        *state.EgressStatus   `json:"egress,omitempty"`

	// SignInExpired is the organizations this device's sign-in has lapsed in:
	// the ones the daemon's last document said so of, and the ones whose expiry
	// in that document has passed on the clock Load was handed. The second is
	// how a device in one organization learns it, because a lapse there ends
	// its documents. `login` on the device brings each back as it was.
	SignInExpired []state.ExpiredSignIn `json:"sign_in_expired,omitempty"`

	// Update is what the control plane advertises this node should run, as the
	// daemon last wrote it down, and nil where it advertised nothing. Render
	// does not print it: what to do about an update depends on how the binary
	// was installed, which the command that reads this knows and a library
	// embedding the client does not.
	Update *state.UpdateStatus `json:"update,omitempty"`

	// Partial says an identity file is there and this process may not read
	// it: a person reading the daemon's directory, where node.json and
	// enrollment.json are root's and 0600. The state is still right — the
	// file's existence is the answer — and the fields only it carries are
	// empty.
	Partial bool `json:"partial,omitempty"`
}

// plainSnapshot is Snapshot without its methods, so the two below can hand the
// struct to encoding/json without calling themselves.
type plainSnapshot Snapshot

// wireSnapshot is how a Snapshot travels: every field of the struct, plus the
// age restated as whole seconds — the unit the rest of this package measures
// in, rather than the nanoseconds a Duration would print.
type wireSnapshot struct {
	plainSnapshot
	AgeSeconds     int64 `json:"age_seconds,omitempty"`
	UnheardSeconds int64 `json:"unheard_seconds,omitempty"`
}

func (s Snapshot) MarshalJSON() ([]byte, error) {
	return json.Marshal(wireSnapshot{
		plainSnapshot:  plainSnapshot(s),
		AgeSeconds:     int64(s.Age / time.Second),
		UnheardSeconds: int64(s.Unheard / time.Second),
	})
}

// UnmarshalJSON is the other half of it: `--json` has to read back as what it
// printed, and seconds only become a Duration again if something multiplies.
func (s *Snapshot) UnmarshalJSON(data []byte) error {
	var wire wireSnapshot
	if err := json.Unmarshal(data, &wire); err != nil {
		return err
	}
	*s = Snapshot(wire.plainSnapshot)
	s.Age = time.Duration(wire.AgeSeconds) * time.Second
	s.Unheard = time.Duration(wire.UnheardSeconds) * time.Second
	return nil
}

// Load composes the snapshot from the three files that can be in a state
// directory, taking the first door that opens: an identity makes this a joined
// node, a snapshot beside it makes it a live one, and neither with an
// enrollment present makes it a machine waiting for its first start.
//
// now is the clock. It is a parameter and not a package variable so that a
// caller can fix it, which is the only way an age is testable.
//
// A machine with no identity reads the snapshot for one word alone,
// GatewayUnconfirmed: beside an enrollment, whoever may read that, and where there
// is neither only while it is not Stale. A program that was given its enrollment
// another way is waiting then.
//
// A word in the snapshot that this connector does not know is answered as it is
// written, with the Name, Age and Stale of it. A later connector can add one, and
// whoever reads State takes one it does not know for a daemon that runs and is not
// usable yet, and never for Live.
//
// The only error it returns is a state directory it cannot read. Every absence
// is an answer, and so is an identity file it may not open: the snapshot is
// marked Partial and built from what it can read, because status.json is 0644
// precisely so that a person can read the daemon's without sudo.
func Load(store *state.Store, now time.Time) (Snapshot, error) {
	snapshot, err := load(store, now)
	if err != nil {
		return Snapshot{}, err
	}
	// Whatever else is or is not there yet. A file that cannot be read is no
	// answer about the filter, and is not what status fails on.
	if in, err := store.LoadIngress(); err == nil && snapshot.State != Revoked {
		snapshot.Ingress = &in
		snapshot.IngressStale = IngressStale(in, now)
	}
	return snapshot, nil
}

func load(store *state.Store, now time.Time) (Snapshot, error) {
	snapshot := Snapshot{
		State:      NotEnrolled,
		Connector:  version.Connector,
		NodeCapver: version.NodeCapver,
		Revision:   state.NoRevision,
	}

	node, err := loadNode(store)
	switch {
	case state.IsNotEnrolled(err):
		return enrolling(store, snapshot, now)
	case errors.Is(err, fs.ErrPermission):
		snapshot.Partial = true
	case err != nil:
		return Snapshot{}, err
	default:
		snapshot.NodeID = node.NodeID
		snapshot.Hostname = node.Hostname
		snapshot.HeadURL = node.HeadURL
		snapshot.Revision = node.LastRevision
	}
	snapshot.State = Joined

	last, err := loadStatus(store)
	switch {
	case snapshot.Partial && (state.IsNoStatus(err) || errors.Is(err, fs.ErrPermission)):
		snapshot.State = Unreadable
		return snapshot, nil
	case state.IsNoStatus(err):
		// An install may have kept where a release is told of (state.UpdateAnew),
		// which is all such a file says. One that cannot be read says nothing.
		if update, err := store.LoadUpdate(); err == nil {
			snapshot.Update = advert.Sound(update)
		}
		return snapshot, nil
	case err != nil:
		return Snapshot{}, err
	}

	// The snapshot's revision and not node.json's cursor: the daemon writes down
	// the document it just applied, where the cursor is only what a restart
	// resumes from.
	snapshot.State = Live
	if !last.WrittenAt.IsZero() {
		snapshot.Revision = last.Revision
	}
	// Otherwise the file is a last word with no snapshot under it
	// (state.Stopped), which names no document: the identity's cursor is
	// what is known of the documents this device has applied, and a start
	// that failed does not make it none.
	snapshot.Age = age(last.WrittenAt, now)
	if last.State == state.StateRevoked {
		// Never Stale: no daemon is meant to be refreshing it.
		snapshot.State = Revoked
		snapshot.Name = last.Name
		return snapshot, nil
	}
	if last.Stopped != nil {
		// Never Stale either, and nothing of what a running daemon observes:
		// its peers, its paths and its heartbeats ended with it. What the
		// device is in did not.
		word := *last.Stopped
		snapshot.State = Stopped
		snapshot.Stopped = &word
		snapshot.Age = age(word.At, now)
		snapshot.Name = last.Name
		snapshot.Organizations = last.Organizations
		snapshot.SignInExpired = last.ExpiredSignIns(now)
		snapshot.Update = advert.Sound(last.Update)
		return snapshot, nil
	}
	snapshot.Stale = snapshot.Age >= StaleAfter
	if !snapshot.Stale {
		// It is of a daemon that runs, and one that was killed leaves it there.
		snapshot.Enrollments = last.Enrollments
	}
	if last.State == state.StateNoPlace {
		snapshot.State = NoPlace
		snapshot.Name = last.Name
		snapshot.SignInExpired = last.ExpiredSignIns(now)
		return snapshot, nil
	}
	if last.State == state.StateGatewayUnconfirmed {
		snapshot.State = GatewayUnconfirmed
		snapshot.GatewayReason = last.GatewayReason
		snapshot.Update = advert.Sound(last.Update)
		return snapshot, nil
	}
	if last.State != "" && !answers[State(last.State)] {
		snapshot.State = State(last.State)
		snapshot.Name = last.Name
		return snapshot, nil
	}
	if !last.UnheardSince.IsZero() {
		if unheard := age(last.UnheardSince, now); unheard >= StaleAfter {
			snapshot.Unheard = unheard
		}
	}
	snapshot.Name = last.Name
	snapshot.Relayed = last.Relayed
	snapshot.Endpoint = last.Endpoint
	snapshot.PeerPaths = last.PeerPaths
	snapshot.PathsIncomplete = last.PathsIncomplete
	snapshot.Interface = last.Interface
	snapshot.Organizations = last.Organizations
	snapshot.Services = last.Services
	snapshot.Egress = last.Egress
	snapshot.SignInExpired = last.ExpiredSignIns(now)

	// What the file says of an update is believed only as far as it is what
	// it claims to be: the file is the daemon's account's to write, and an
	// older daemon wrote down whatever the control plane sent.
	snapshot.Update = advert.Sound(last.Update)

	return snapshot, nil
}

// answers is the states that Load comes to by itself. No program writes one of
// them in a snapshot, and one that is there says nothing.
var answers = map[State]bool{
	NotEnrolled: true, Enrolled: true, Joined: true, Live: true, Stopped: true, Unreadable: true,
}

// loadNode and loadEnrollment are the Store's readers, held in variables so a
// test can be refused the way a person is refused a root-owned 0600 file. A
// chmod would not do it: root reads through one, and tests may run as root.
var (
	loadNode       = (*state.Store).LoadNode
	loadEnrollment = (*state.Store).LoadEnrollment
	loadStatus     = (*state.Store).LoadStatus
)

// enrolling is the pre-identity half: material a person earned and the daemon
// has not spent, or nothing at all.
//
// A program that waits for the gateway to be confirmed is the one thing a snapshot
// says of a machine with no identity. Any other word there is left by what the
// machine was before, and so is this one where there is no enrollment beside it and
// nobody writes it any more.
func enrolling(store *state.Store, snapshot Snapshot, now time.Time) (Snapshot, error) {
	enrollment, err := loadEnrollment(store)
	staged := true
	switch {
	case state.IsNoEnrollment(err):
		staged = false
	case errors.Is(err, fs.ErrPermission):
		snapshot.State = Enrolled
		snapshot.Partial = true
	case err != nil:
		return Snapshot{}, err
	default:
		snapshot.State = Enrolled
		snapshot.EnrollmentID = enrollment.EnrollmentID
		snapshot.HeadURL = enrollment.HeadURL
	}

	last, err := loadStatus(store)
	if err != nil || last.State != state.StateGatewayUnconfirmed || last.Stopped != nil {
		return snapshot, nil
	}
	old := age(last.WrittenAt, now)
	if stale := old >= StaleAfter; stale && !staged {
		return snapshot, nil
	} else if snapshot.Stale = stale; !stale {
		snapshot.Enrollments = last.Enrollments
	}
	snapshot.State, snapshot.Age, snapshot.GatewayReason = GatewayUnconfirmed, old, last.GatewayReason
	return snapshot, nil
}

// age is how long ago the daemon wrote, to the second. A snapshot dated ahead
// of the clock is a clock that moved, not a snapshot from the future, so it
// reads as new rather than as a negative.
func age(written, now time.Time) time.Duration {
	since := now.Sub(written)
	if since < 0 {
		return 0
	}
	return since.Truncate(time.Second)
}

// Render is the block a person reads using the default 6net CLI name.
func Render(snapshot Snapshot) string {
	return RenderFor(snapshot, product.Default())
}

// RenderFor is the block a person reads with CLI hints parameterized by p.
func RenderFor(snapshot Snapshot, p product.ProductConfig) string {
	name := p.Resolve().Name
	var b strings.Builder
	fmt.Fprintf(&b, "%s %s (node_capver %d)\n", name, snapshot.Connector, snapshot.NodeCapver)

	switch snapshot.State {
	case NotEnrolled:
		fmt.Fprintf(&b, `
this machine is not enrolled in any organization.

join with the trusted control origin and a private file:

  %s join --origin https://control.example --file enrollment.json
`, name)

	case Enrolled:
		if snapshot.Partial {
			needsSudo(&b)
		} else {
			field(&b, "enrollment", snapshot.EnrollmentID)
			field(&b, "head", snapshot.HeadURL)
		}
		ingress(&b, snapshot)
		fmt.Fprintf(&b, `
this machine is enrolled and has not joined the overlay yet.

the daemon has not written a status yet. On a server, start it, which is what
spends the enrollment:

  %s serve
`, name)

	case Joined:
		identity(&b, snapshot)
		field(&b, "config", applied(snapshot))
		ingress(&b, snapshot)
		fmt.Fprintf(&b, `
the daemon has not written a status yet. On a server, start it:

  %s serve
`, name)

	case Live:
		if snapshot.Name != "" {
			field(&b, "name", snapshot.Name)
		}
		identity(&b, snapshot)
		field(&b, "config", freshness(snapshot))
		// A stale snapshot already asks whether the daemon is running, and its
		// last word on its heartbeats is as old as the rest of it.
		if snapshot.Unheard > 0 && !snapshot.Stale {
			field(&b, "presence", fmt.Sprintf(
				"no heartbeat taken for %s; other machines may not reach this one", snapshot.Unheard))
		}
		field(&b, "peers", path(snapshot))
		// Only in interface mode: a userspace node is on no device, and a line
		// that said so would be noise on every machine that never asked.
		if snapshot.Interface != "" {
			field(&b, "interface", snapshot.Interface)
		}
		ingress(&b, snapshot)
		enrollments(&b, snapshot)
		if len(snapshot.PeerPaths) > 0 {
			rows := make([][]string, 0, len(snapshot.PeerPaths))
			for _, peer := range snapshot.PeerPaths {
				rows = append(rows, []string{peer.Address, peerPath(peer)})
			}
			section(&b, "peer paths", rows, "")
		}
		section(&b, "organizations", organizations(snapshot), "none granted")
		if len(snapshot.SignInExpired) > 0 {
			section(&b, "sign-in expired", signIns(snapshot), "")
			fmt.Fprintf(&b, `
this device is out of each organization above until its sign-in there is
renewed. Nothing was removed, and it comes back to each as it was. Signing in
on this device renews the organizations of the account that signs in:

  %s login
`, name)
		}
		section(&b, "services", services(snapshot), "none advertised")
		section(&b, "egress", egress(snapshot), "no relay selected")

	case NoPlace:
		field(&b, "state", running("no place in any organization", snapshot))
		if snapshot.Name != "" {
			field(&b, "name", snapshot.Name)
		}
		identity(&b, snapshot)
		enrollments(&b, snapshot)
		if len(snapshot.SignInExpired) > 0 {
			section(&b, "sign-in expired", signIns(snapshot), "")
			fmt.Fprintf(&b, `
this device is out of each organization above until its sign-in there is
renewed, and is in no other. Nothing was removed, and it comes back to each as
it was. The daemon is waiting and connects by itself. Signing in on this
device renews the organizations of the account that signs in:

  %s login
`, name)
		} else {
			fmt.Fprint(&b, `
this device has no place in any organization. Nothing was removed from it. The
daemon is waiting, and connects by itself once the device is given a place.
`)
		}

	case GatewayUnconfirmed:
		field(&b, "state", running("gateway not confirmed", snapshot))
		if snapshot.EnrollmentID != "" {
			field(&b, "enrollment", snapshot.EnrollmentID)
		}
		switch {
		case snapshot.Partial:
			needsSudo(&b)
		case snapshot.NodeID != "":
			identity(&b, snapshot)
		case snapshot.HeadURL != "":
			field(&b, "head", snapshot.HeadURL)
		}
		ingress(&b, snapshot)
		enrollments(&b, snapshot)
		switch snapshot.GatewayReason {
		case "":
			fmt.Fprintf(&b, "\n%s.\nIt goes on by itself once the network does.\n", overlayhttp.WaitingForGateway)
		case state.GatewayUntrustedCertificate:
			fmt.Fprintf(&b, "\n%s.\nNothing was sent to the gateway. This does not end by itself.\n", overlayhttp.UntrustedGateway)
		default:
			fmt.Fprintf(&b, "\n6net's gateway cannot be used: %s.\nNothing was sent to it. This does not end by itself.\n", terminal.Text(snapshot.GatewayReason))
		}

	case Revoked:
		field(&b, "state", fmt.Sprintf("revoked, noticed %s ago", snapshot.Age))
		if snapshot.Name != "" {
			field(&b, "name", snapshot.Name)
		}
		identity(&b, snapshot)
		fmt.Fprintf(&b, `
this device was revoked and the daemon has stopped. Starting it again will not
bring it back. Its saved identity is still here. Remove it, then join again
with a new enrollment:

  sudo %s leave
`, name)

	case Stopped:
		field(&b, "state", fmt.Sprintf("stopped %s ago, %s", snapshot.Age, stopped(snapshot)))
		if snapshot.Name != "" {
			field(&b, "name", snapshot.Name)
		}
		identity(&b, snapshot)
		field(&b, "config", applied(snapshot))
		if len(snapshot.Organizations) > 0 {
			section(&b, "organizations", organizations(snapshot), "")
		}
		if len(snapshot.SignInExpired) > 0 {
			section(&b, "sign-in expired", signIns(snapshot), "")
		}
		if failed, code := stopReason(snapshot); failed && (code == exitcodes.Temporary || startMends(snapshot)) {
			// No command to start it by: one without the flags the daemon had
			// would start it as something else.
			b.WriteString(`
the daemon is not running: it ended with an error that can pass, which its log
gives. Nothing was removed from this device. If an installed service started
it, the service starts it again by itself. If not, start it with the flags it
had.
`)
		} else if failed {
			fmt.Fprintf(&b, `
the daemon is not running: it ended with an error, which its log gives.
Nothing was removed from this device. On a server, start it:

  %s serve
`, name)
		} else {
			fmt.Fprintf(&b, `
the daemon is not running: it was told to stop. Nothing was removed from this
device. On a server, start it:

  %s serve
`, name)
		}

	case Unreadable:
		field(&b, "note", "the daemon's status could not be read")
		fmt.Fprintf(&b, `
this machine holds an identity this account may not open, and the daemon has
written no status it can read. Ask as root:

  sudo %s status
`, name)

	default:
		field(&b, "state", running(string(snapshot.State), snapshot))
		if snapshot.Name != "" {
			field(&b, "name", snapshot.Name)
		}
		if snapshot.Partial || snapshot.NodeID != "" {
			identity(&b, snapshot)
		}
		// One that is stale has asked whether the daemon is running.
		if snapshot.Stale {
			b.WriteString("\nthis connector does not know the state above, which a later one wrote.\n")
		} else {
			b.WriteString(`
the daemon is running and this device is not usable yet. This connector does not
know the state above, which a later one wrote.
`)
		}
	}

	return b.String()
}

// running is the state line of a daemon that runs and is not serving: what it says,
// and how long ago it did.
func running(what string, snapshot Snapshot) string {
	line := fmt.Sprintf("%s, as of %s ago", what, snapshot.Age)
	if snapshot.Stale {
		line += " (stale — is the daemon still running?)"
	}
	return line
}

// identity is the two lines every state that has an identity opens with, or
// the one line saying why they are missing.
func identity(b *strings.Builder, snapshot Snapshot) {
	if snapshot.Partial {
		needsSudo(b)
		return
	}
	name := snapshot.NodeID
	if snapshot.Hostname != "" {
		name += "  (" + snapshot.Hostname + ")"
	}
	field(b, "node", name)
	field(b, "head", snapshot.HeadURL)
}

// needsSudo stands where the lines from a file this process may not read
// would be.
func needsSudo(b *strings.Builder) { field(b, "note", "identity details need sudo") }

// stopReason is whether the daemon's last word is of an error, and the code
// it ended with. Only the word a daemon writes when it is told to stop is
// read as that: one this connector does not know is one a later daemon
// wrote, and it is read as an error's, which sends a person to the log.
func stopReason(snapshot Snapshot) (failed bool, code int) {
	if snapshot.Stopped == nil {
		return true, 0
	}
	return snapshot.Stopped.Reason != state.StoppedAsked, snapshot.Stopped.ExitCode
}

// startMends is whether the daemon ended for a reason that a later start can mend: it
// lost the overlay ingress filter it was set to run behind, or the overlay interface had
// not got the node's address.
func startMends(snapshot Snapshot) bool {
	return snapshot.Stopped != nil &&
		(snapshot.Stopped.Reason == state.StoppedFilterLost || snapshot.Stopped.Reason == state.StoppedNoOverlayAddress)
}

// stopped is the daemon's last word as a person reads it.
func stopped(snapshot Snapshot) string {
	failed, code := stopReason(snapshot)
	if !failed {
		return "asked to stop"
	}
	return fmt.Sprintf("failed with exit code %d", code)
}

// applied is the config line of a node whose daemon is not running: what it
// last got to, with no claim about now.
func applied(snapshot Snapshot) string {
	if snapshot.Revision == state.NoRevision {
		return "no document applied yet"
	}
	return fmt.Sprintf("revision %d, last applied", snapshot.Revision)
}

// freshness is the config line of a live node: the document, and how long ago
// the daemon said so.
func freshness(snapshot Snapshot) string {
	return fmt.Sprintf("revision %d, as of %s ago", snapshot.Revision, snapshot.Age)
}

// path summarizes observed peers, never the legacy home-relay flag.
func path(snapshot Snapshot) string {
	if snapshot.PeerPaths == nil {
		line := "peer paths unavailable — update the Connector"
		if snapshot.Stale {
			line += " (stale observations — is the daemon still running?)"
		}
		return line
	}
	counts := map[string]int{}
	for _, peer := range snapshot.PeerPaths {
		switch peer.Path {
		case "direct", "idle":
			counts[peer.Path]++
		case "derp", "peer_relay":
			counts["relay"]++
		default:
			counts["unknown"]++
		}
	}
	var parts []string
	for _, kind := range []string{"direct", "relay", "idle", "unknown"} {
		if counts[kind] > 0 {
			parts = append(parts, fmt.Sprintf("%d %s", counts[kind], kind))
		}
	}
	line := strings.Join(parts, ", ")
	if line == "" {
		line = "no peers observed"
	}
	if snapshot.PathsIncomplete {
		line += " (incomplete)"
	}
	if snapshot.Stale {
		line += " (stale observations — is the daemon still running?)"
	}
	return line
}

func peerPath(peer state.PeerPath) string {
	switch peer.Path {
	case "direct", "idle":
		return peer.Path
	case "derp":
		if peer.Relay != "" {
			return "relay (" + peer.Relay + ")"
		}
		return "relay"
	case "peer_relay":
		return "peer relay"
	default:
		return "unknown"
	}
}

// expiredOrgs is the organizations this device is out of for a lapsed sign-in.
// What the last document said of one, its services and its relay, is not in
// force while it is.
func expiredOrgs(snapshot Snapshot) map[string]bool {
	expired := map[string]bool{}
	for _, lapsed := range snapshot.SignInExpired {
		expired[lapsed.Org] = true
	}
	return expired
}

func organizations(snapshot Snapshot) [][]string {
	expired := expiredOrgs(snapshot)
	rows := make([][]string, 0, len(snapshot.Organizations))
	for _, org := range snapshot.Organizations {
		row := []string{org.Org, org.Address + "/80", org.Label}
		switch {
		case expired[org.Org]:
			row = append(row, "sign-in expired")
		case !org.SignInExpiresAt.IsZero():
			row = append(row, "signed in until "+instant(org.SignInExpiresAt))
		}
		rows = append(rows, row)
	}
	return rows
}

func signIns(snapshot Snapshot) [][]string {
	rows := make([][]string, 0, len(snapshot.SignInExpired))
	for _, lapsed := range snapshot.SignInExpired {
		row := []string{lapsed.Org}
		if !lapsed.Since.IsZero() {
			row = append(row, "since "+instant(lapsed.Since))
		}
		rows = append(rows, row)
	}
	return rows
}

// instant is a time to the minute, in UTC so that it reads the same on every
// machine a person compares.
func instant(at time.Time) string { return at.UTC().Format("2006-01-02 15:04 UTC") }

func services(snapshot Snapshot) [][]string {
	expired := expiredOrgs(snapshot)
	rows := make([][]string, 0, len(snapshot.Services))
	for _, service := range snapshot.Services {
		// Approved is what the last document said. Nobody reaches it now.
		state := service.State
		if expired[service.Org] {
			state = "sign-in expired"
		}
		rows = append(rows, []string{
			service.Kind, ":" + strconv.Itoa(service.Port), state, service.Org,
		})
	}
	return rows
}

func egress(snapshot Snapshot) [][]string {
	if snapshot.Egress == nil {
		return nil
	}
	// JoinHostPort rather than a colon, so an IPv6 relay does not read as an
	// address with one more group than it has.
	via := net.JoinHostPort(snapshot.Egress.Via, strconv.Itoa(snapshot.Egress.Port))
	row := []string{snapshot.Egress.Org, "via " + via}
	if expiredOrgs(snapshot)[snapshot.Egress.Org] {
		row = append(row, "sign-in expired")
	}
	return [][]string{row}
}

// fieldWidth is the label column of the header lines. It is one wider than
// `enrollment`, the longest of the labels that are always there, so that one
// has a space after it like the rest.
const fieldWidth = 11

// field writes one header line. A label as wide as the column or wider still
// has a space after it: the value never runs on from the label.
func field(b *strings.Builder, label, value string) {
	fmt.Fprintf(b, "%-*s %s\n", fieldWidth-1, label, terminal.Text(value))
}

// enrollments is the line for a daemon that takes none until somebody removes a
// file. That one could not say it takes them is for its log: there is nothing in
// the state directory to put right.
func enrollments(b *strings.Builder, snapshot Snapshot) {
	if e := snapshot.Enrollments; e != nil && !e.Taken && e.Reason == state.EnrollmentsLeftOver {
		field(b, "enrollment", "none taken: an old attach.json or .attach.taken could not be removed from the state directory. Remove it, then restart the daemon")
	}
}

// section writes one titled block, or the sentence that says it is empty. An
// empty section is printed rather than dropped: "no relay selected" is a
// refusal a person needs to see, and a missing heading reads as a bug.
func section(b *strings.Builder, title string, rows [][]string, empty string) {
	fmt.Fprintf(b, "\n%s\n", title)
	if len(rows) == 0 {
		fmt.Fprintf(b, "  %s\n", empty)
		return
	}
	for _, line := range align(rows) {
		fmt.Fprintf(b, "  %s\n", terminal.Text(line))
	}
}

// align pads each column to the widest cell in it, so a block of addresses
// reads as a table. The last cell is never padded and no line ends in a space —
// trailing whitespace is invisible until it is in a diff.
func align(rows [][]string) []string {
	var widths []int
	for _, row := range rows {
		for i, cell := range row {
			for len(widths) <= i {
				widths = append(widths, 0)
			}
			if len(cell) > widths[i] {
				widths[i] = len(cell)
			}
		}
	}

	lines := make([]string, 0, len(rows))
	for _, row := range rows {
		var line strings.Builder
		for i, cell := range row {
			if i == len(row)-1 {
				line.WriteString(cell)
				break
			}
			fmt.Fprintf(&line, "%-*s  ", widths[i], cell)
		}
		lines = append(lines, strings.TrimRight(line.String(), " "))
	}
	return lines
}

// ingress writes the filter's line where there is a filter to speak of.
func ingress(b *strings.Builder, snapshot Snapshot) {
	if snapshot.Ingress == nil {
		return
	}
	field(b, "ingress filter", IngressLineAt(*snapshot.Ingress, snapshot.IngressStale))
}

// IngressStale says whether the filter's status, written at the instant it
// names, is one the daemon is no longer refreshing: older than StaleAfter, or
// carrying an instant that cannot be told from now's.
func IngressStale(in state.IngressStatus, now time.Time) bool {
	return in.WrittenAt.IsZero() || in.WrittenAt.After(now) || now.Sub(in.WrittenAt) >= StaleAfter
}

// IngressLineAt is IngressLine, and says so when the status is stale: what
// the daemon wrote then is not known to be so now.
func IngressLineAt(in state.IngressStatus, stale bool) string {
	line := IngressLine(in)
	if stale {
		line += "; the daemon has not confirmed this lately"
	}
	return line
}

// ingressTables says which of its two tables an installed filter is in place
// with, and why not the other. The names are overlayingress's.
func ingressTables(in state.IngressStatus) string {
	lacking := ""
	if in.Lacking != "" {
		lacking = " (" + in.Lacking + ")"
	}
	switch in.Tables {
	case "both":
		return "both tables"
	case "owned":
		// Nothing stays behind a daemon that is killed with this table
		// alone, and nothing has to: the filter keeps the interface's file
		// above the table's socket, so the interface is let go of first
		// (overlayingress.Filter.Hold).
		return "second table only, the first is not there" + lacking + "; a daemon that is killed loses its interface before this table"
	case "first":
		if in.Lacking != "" {
			return "first table only, the second is not there" + lacking
		}
		return "first table only: this kernel has no table owners (before Linux 5.12)"
	}
	// A daemon that did not say.
	return "tables not said"
}

// IngressLine is the overlay ingress filter in one line, for status and for
// net check. A filter that is not installed is said in capitals: it is the
// one line here a person must not read past, and it says why the filter is
// not there and why the node was started without it. One that is says which
// of its two tables it is in place with.
func IngressLine(in state.IngressStatus) string {
	if !in.Installed {
		line := "NOT INSTALLED: traffic for the overlay's addresses is accepted from every interface, not only the overlay's"
		if in.Reason != "" {
			line += " (" + in.Reason + ")"
		}
		if in.StartedWithout != "" {
			line += "; the node was started without it because " + in.StartedWithout
		}
		return line
	}
	line := fmt.Sprintf("installed, %s; dropped %d to the overlay, %d from it and %d ICMPv6 errors about it that arrived on another interface, and %d for it that were leaving by one",
		ingressTables(in), in.DroppedToOverlay, in.DroppedFromOverlay, in.DroppedAboutOverlay, in.DroppedLeaving)
	if in.Restored > 0 {
		line += fmt.Sprintf("; put back %d time(s) after being removed or changed", in.Restored)
	}
	return line
}
