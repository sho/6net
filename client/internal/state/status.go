package state

import (
	"errors"
	"fmt"
	"os"
	"time"
)

// statusFile is what the daemon leaves behind for `6net status` to read.
//
// `status` is a SEPARATE PROCESS from `serve`. It cannot ask the live tsnet
// node anything, and config.Client's cursor deliberately restarts at NoRevision
// in every new process, so there is no way for one to see what the other holds
// except for the daemon to write it down. This file is that writing down, and
// the reason `status` needs no IPC.
//
// It is observability and nothing else: no secret goes in it, nothing reads it
// back to decide anything, and a write that fails is a line in the log rather
// than a node that stops serving. That is why it alone is 0644: the daemon
// writes it as root and the person reads it as themselves. It shares the
// directory and the atomic write with the rest of the state, because there is
// no second discipline worth having.
const statusFile = "status.json"

// ErrNoStatus reports that no snapshot has been written: `serve` has never run
// against this state directory, or has not applied a document yet.
//
// It is a state and not a failure, and it is deliberately none of the other
// absences — ErrNoEnrollment is answered by
// `6net join`, ErrNotEnrolled by exchanging, and this one by starting the
// daemon.
var ErrNoStatus = errors.New("no status snapshot")

// IsNoStatus reports whether err means "no snapshot written".
func IsNoStatus(err error) bool { return errors.Is(err, ErrNoStatus) }

// StateRevoked is Status.State once this device has been revoked.
const StateRevoked = "revoked"

// StateNoPlace is Status.State while the daemon runs and the head gives this
// device no overlay address: it has no place in any organization, and waits
// for one. The daemon writes it again as it waits, so its age says whether a
// daemon is still waiting.
const StateNoPlace = "no_place"

// StateGatewayUnconfirmed is Status.State while a program holds the state
// directory, has joined the network, and has sent nothing to 6net yet, because
// no gateway it may speak to answers: the network has not named one, or the one
// it names shows a certificate this machine was not told to trust
// (Status.GatewayReason). It is the only word a program writes here for a
// machine that has no identity yet.
//
// What a reader of the file may count on, whatever program waits: the file is
// written again at least every 30 seconds for as long as it does, and is stale,
// which is that no program is known to wait any longer, once WrittenAt is 90
// seconds old. Both are by the wall clock, so a machine that was paused and goes
// on reads as stale until the next write. When the wait ends the file is again
// what it was before, or is gone where there was none. A program that is killed
// leaves it, and it goes stale.
//
// WrittenAt, State, Connector and Revision are always there, and Revision is
// NoRevision. Enrollments, GatewayReason and Update are there where they have
// something to say. Every other field is absent, but for Relayed, which is false,
// and PeerPaths, which is null: both are always written, and here mean nothing.
const StateGatewayUnconfirmed = "gateway_unconfirmed"

// GatewayUntrustedCertificate is Status.GatewayReason where the gateway that the
// network names shows a certificate that the roots this machine was given do not
// vouch for. Nothing was sent to it. The program goes on trying, and that alone
// does not mend it: this machine has to be enrolled again.
const GatewayUntrustedCertificate = "untrusted_certificate"

// Stopped is the last word of a daemon that ended and knew it: when it
// ended, why, and the code its process ended with. A Status carries one only
// while no daemon runs on it (Store.MarkStopped); a daemon that starts takes
// it out before it does anything else (Store.ClearStopped), and every
// snapshot a running daemon writes is without one.
//
// It is an instant, one of four closed words and a number, and never the
// error's own text. The file it is written in is readable by anyone, and an
// error can carry an address or a URL. The text is in the daemon's log.
type Stopped struct {
	// At is when the daemon stopped.
	At time.Time `json:"at"`
	// Reason is StoppedAsked, StoppedFailed, StoppedFilterLost or
	// StoppedNoOverlayAddress.
	Reason string `json:"reason"`
	// ExitCode is the code the daemon's process ended with: 0 where it was
	// asked to stop, and otherwise what its error calls for (exitcodes.Of),
	// or 1 where the error names none.
	ExitCode int `json:"exit_code"`
}

const (
	// StoppedAsked is a daemon that was told to stop: its supervisor's
	// SIGTERM, a person's interrupt, or the terminal it ran in closing.
	StoppedAsked = "asked"
	// StoppedFailed is a daemon that ended with an error.
	StoppedFailed = "failed"
	// StoppedFilterLost is a daemon set to run only behind the overlay
	// ingress filter that ended because it lost the filter.
	StoppedFilterLost = "ingress_filter_lost"
	// StoppedNoOverlayAddress is a daemon in interface mode that ended its
	// start because the overlay interface had not got the node's address.
	StoppedNoOverlayAddress = "no_overlay_address"
)

// EnrollmentsStatus is whether a daemon takes the enrollments that a command
// here leaves for it, to add this device to another organization (Store.LockWatch).
// It is written only while the daemon takes none, and for as long as it runs.
//
// That there is none does not say that the daemon takes them: it may be one from
// before this was written, or one that has not written a status yet. Nor is it
// about the enrollment a join or an install stages for a first start
// (enrollment.json), which a daemon uses or refuses whatever this says.
type EnrollmentsStatus struct {
	Taken bool `json:"taken"`
	// Reason is EnrollmentsLeftOver or EnrollmentsNotAnnounced. A reader takes
	// one it does not know for a reason all the same.
	Reason string `json:"reason"`
}

const (
	// EnrollmentsLeftOver is a daemon that found an enrollment left from before
	// its start, by either name it has (Store.AttachLeft), and could not take it
	// away. Somebody removes it and starts the daemon again.
	EnrollmentsLeftOver = "left_over"
	// EnrollmentsNotAnnounced is a daemon that could not take the lock that
	// tells a command that it takes enrollments. Its log has the error.
	EnrollmentsNotAnnounced = "not_announced"
)

// Status is what the daemon was doing the last time it said so: the document it
// holds, the path it holds it over, and the instant it wrote that down.
//
// WrittenAt is the load-bearing field. Everything else is a fact about a moment
// that has passed, and it is the age of that moment which tells a reader
// whether the daemon is still there at all.
type Status struct {
	WrittenAt time.Time `json:"written_at"`
	Revision  int64     `json:"revision"`

	// State is StateRevoked in the last snapshot a revoked device writes,
	// StateNoPlace in those of a daemon that waits for a place,
	// StateGatewayUnconfirmed while 6net's gateway is not confirmed, and empty in
	// every snapshot of one that has a place. A reader takes a word it does not
	// know for a daemon that runs and is not usable yet.
	State string `json:"state,omitempty"`

	// GatewayReason is there only beside StateGatewayUnconfirmed, and absent
	// where the network has not named a gateway, which ends by itself when it
	// does. GatewayUntrustedCertificate does not end by itself, and a reader
	// takes a reason it does not know for another that does not.
	GatewayReason string `json:"gateway_reason,omitempty"`

	// Stopped is the daemon's last word, and nil in everything a running
	// daemon writes. Everything else is then the last snapshot the daemon
	// wrote while it ran, untouched, WrittenAt and State included: a reader
	// that does not know this field reads the file as it reads that of a
	// daemon that ended without a word. Where the daemon ended before it
	// wrote any snapshot the word is all there is, and WrittenAt is zero,
	// which that reader takes for no snapshot at all (LoadStatus).
	Stopped *Stopped `json:"stopped,omitempty"`

	// UnheardSince is when the first of the heartbeats the mothership has not
	// taken failed, and zero while the last one landed. The daemon rewrites
	// this file on every beat whether or not the beat lands, so WrittenAt
	// alone reads the same on a node nothing can reach as on one that is well.
	UnheardSince time.Time `json:"unheard_since,omitzero"`

	// Enrollments is there while the daemon takes no enrollments, and nil
	// otherwise (EnrollmentsStatus), under a last word (Stopped) too.
	Enrollments *EnrollmentsStatus `json:"enrollments,omitempty"`

	// Connector is the version of the connector that wrote this, so a reader
	// of the file alone — Desk — can say which one is running.
	Connector string `json:"connector,omitempty"`

	// Name is this node's 6net name as the head gave it, with no trailing
	// dot: cedar.morgan.northwind.6net.io.
	Name string `json:"name,omitempty"`

	// Legacy self-summary, retained for older readers. A home relay is not
	// evidence of a peer's path. New readers use PeerPaths.
	Relayed  bool   `json:"relayed"`
	Endpoint string `json:"endpoint,omitempty"`
	// Self-only probe results; peer endpoints live in the private check file.
	UDPProbe *UDPProbe `json:"udp_probe,omitempty"`

	// Nil means an older writer supplied no observations; an empty list means
	// this writer observed no peers. Never use tsnode.PeerPath here: its Via
	// contains endpoint addresses that must not enter this public file.
	PeerPaths []PeerPath `json:"peer_paths"`
	// Incomplete observations must not look like an exhaustive inventory.
	PathsIncomplete bool `json:"paths_incomplete,omitempty"`

	// Interface is the kernel device the overlay is on — utun4, 6net0 —
	// when the daemon runs in interface mode, and empty in userspace mode,
	// where the overlay is a netstack inside the process and on no device.
	Interface string `json:"interface,omitempty"`

	// Addresses is every overlay address tsnet says this node holds. It is the
	// record rather than the rendering — Organizations is the same set with an
	// organization against each, which is what a person reads.
	Addresses []string `json:"addresses,omitempty"`

	Organizations []OrgStatus     `json:"organizations,omitempty"`
	Services      []ServiceStatus `json:"services,omitempty"`

	// SignInExpired is the organizations the document says a lapsed sign-in
	// has taken this node out of. They are not in Organizations.
	SignInExpired []ExpiredSignIn `json:"sign_in_expired,omitempty"`

	// Had is the organizations this node was in when it last had a place,
	// each with when the sign-in that held it there lapses. Only a snapshot
	// that says the node has no place (StateNoPlace) carries it: the node
	// holds no address in any of them, so they are not in Organizations, and
	// it is still theirs, which is what `leave` asks about and what says,
	// once a sign-in's time has passed, why the node has no place.
	Had []HadOrg `json:"had_organizations,omitempty"`

	// Egress is the relay this node's organization selected, and nil where it
	// selected none. A node with no egress does not fall back to anything, so
	// the absence is a fact worth keeping distinct from a zero one.
	Egress *EgressStatus `json:"egress,omitempty"`

	// AdvertisedPort is the port this node last offered its egress relay on.
	// What it actually binds is the approved service's port, in Services; this
	// is the declaration, and the two differing is worth being able to see.
	AdvertisedPort int `json:"advertised_port,omitempty"`

	// Update is what the control plane last said this node should be running,
	// and nil where it advertised nothing. It is the control plane's word and
	// nothing has checked it: a reader may say an update exists, and whoever
	// installs one verifies the release for itself.
	Update *UpdateStatus `json:"update,omitempty"`
}

// UpdateStatus is the config document's update block as the daemon last read
// it. An empty field is one the control plane did not set.
type UpdateStatus struct {
	LatestVersion string `json:"latest_version,omitempty"`
	MinVersion    string `json:"min_version,omitempty"`
	ManifestURL   string `json:"manifest_url,omitempty"`
}

// UDPProbe is the public self-only summary. Keep this allowlist separate from
// tsnode.UDPProbe so future diagnostic fields cannot become public.
type UDPProbe struct {
	ObservedAt time.Time `json:"observed_at"`
	UDP        bool      `json:"udp"`
	IPv4       bool      `json:"ipv4"`
	IPv6       bool      `json:"ipv6"`
	GlobalV4   string    `json:"global_v4,omitempty"`
	GlobalV6   string    `json:"global_v6,omitempty"`
}

// PeerPath is the public observation of one overlay address. It deliberately
// has no peer endpoint field. Relay names a region, not a network address.
type PeerPath struct {
	Address string `json:"address"`
	Path    string `json:"path"`
	Relay   string `json:"relay,omitempty"`
}

// OrgStatus is one organization this node holds a grant in, and its address
// there.
type OrgStatus struct {
	Org     string `json:"org"`
	Address string `json:"address"`
	Label   string `json:"label,omitempty"`

	// Name is this node's 6net name in the organization, <label>.<org>.<base>
	// with no trailing dot, and empty where the daemon could not tell the base.
	Name string `json:"name,omitempty"`

	// SignInExpiresAt is when the sign-in that holds this grant lapses, and
	// zero where it never does. Once it passes the daemon is sent no further
	// document from this organization, so a reader compares it with the clock.
	SignInExpiresAt time.Time `json:"sign_in_expires_at,omitzero"`
}

// ExpiredSignIn is one organization this node's sign-in has lapsed in, and
// since when.
type ExpiredSignIn struct {
	Org   string    `json:"org"`
	Since time.Time `json:"since"`
}

// HadOrg is one organization a node with no place was last in.
type HadOrg struct {
	Org string `json:"org"`
	// SignInExpiresAt is OrgStatus.SignInExpiresAt as the node last held it.
	SignInExpiresAt time.Time `json:"sign_in_expires_at,omitzero"`
}

// ExpiredSignIns is every organization the sign-in has lapsed in at now, each
// once: those whose expiry has passed, then those the document listed. The
// organizations a node with no place was last in are read as the ones it is
// in are, so a sign-in that lapses after the node lost its place is found the
// next time this is asked.
func (s Status) ExpiredSignIns(now time.Time) []ExpiredSignIn {
	var expired []ExpiredSignIn
	seen := map[string]bool{}
	for _, org := range s.had() {
		if at := org.SignInExpiresAt; !at.IsZero() && !now.Before(at) && !seen[org.Org] {
			seen[org.Org] = true
			expired = append(expired, ExpiredSignIn{Org: org.Org, Since: at})
		}
	}
	for _, lapsed := range s.SignInExpired {
		if !seen[lapsed.Org] {
			seen[lapsed.Org] = true
			expired = append(expired, lapsed)
		}
	}
	return expired
}

// had is the organizations the snapshot says this node is in, or, in one that
// says it has no place, was last in: each once, with its sign-in's expiry.
func (s Status) had() []HadOrg {
	had := make([]HadOrg, 0, len(s.Organizations)+len(s.Had))
	seen := map[string]bool{}
	for _, org := range s.Organizations {
		if !seen[org.Org] {
			seen[org.Org] = true
			had = append(had, HadOrg{Org: org.Org, SignInExpiresAt: org.SignInExpiresAt})
		}
	}
	for _, org := range s.Had {
		if !seen[org.Org] {
			seen[org.Org] = true
			had = append(had, org)
		}
	}
	return had
}

// Holders is every organization the snapshot knows this device to be held
// by, each once: the ones it is in, the ones it was last in where it has no
// place now, and the ones a lapsed sign-in has taken it out of. A lapse and a
// lost place remove nothing: the device is still each one's, and comes back
// to it as it was. A snapshot that says the device was revoked names none.
func (s Status) Holders() []string {
	if s.State == StateRevoked {
		return nil
	}
	var holders []string
	seen := map[string]bool{}
	for _, org := range s.had() {
		if !seen[org.Org] {
			seen[org.Org] = true
			holders = append(holders, org.Org)
		}
	}
	for _, lapsed := range s.SignInExpired {
		if !seen[lapsed.Org] {
			seen[lapsed.Org] = true
			holders = append(holders, lapsed.Org)
		}
	}
	return holders
}

// ServiceStatus is one listener the mothership has recorded for this node.
// State is the mothership's word and never the node's: `declared` is a request
// nobody has answered yet, and only `approved` is a permission.
type ServiceStatus struct {
	Kind  string `json:"kind"`
	Org   string `json:"org"`
	Port  int    `json:"port"`
	State string `json:"state"`
}

// EgressStatus is the relay an organization selected and where it answers.
type EgressStatus struct {
	Org  string `json:"org"`
	Via  string `json:"via"`
	Port int    `json:"port"`
}

// LoadStatus reads the last snapshot the daemon wrote. A missing file, or one
// carrying no instant, is ErrNoStatus: a snapshot whose age cannot be told is
// one nothing wrote. The one file with no instant that is read is a daemon's
// last word with no snapshot under it (Stopped), which has its own.
func (s *Store) LoadStatus() (Status, error) {
	var status Status

	if err := s.readJSON(statusFile, &status); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return Status{}, ErrNoStatus
		}
		return Status{}, err
	}
	if status.WrittenAt.IsZero() && status.Stopped == nil {
		return Status{}, ErrNoStatus
	}
	return status, nil
}

// LoadUpdate reads what the status file says of a release, also where no daemon
// has written a snapshot there yet and an install has kept it (UpdateAnew). Nil
// is a file that says nothing of one. It is ErrNoStatus where there is no file.
func (s *Store) LoadUpdate() (*UpdateStatus, error) {
	var status Status
	if err := s.readJSON(statusFile, &status); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, ErrNoStatus
		}
		return nil, err
	}
	return status.Update, nil
}

// MarkRevoked replaces the snapshot with one that says this device was revoked
// at now. It keeps the revision and the name, and drops what the device no
// longer has: its addresses, organizations, services and peers. The identity
// files are not touched.
//
// Without an identity it writes nothing: a first join that was revoked before
// its exchange has no node.json, and the mark would outlive it and be read as
// the next enrollment's.
func (s *Store) MarkRevoked(now time.Time, connector string) error {
	if _, err := s.LoadNode(); IsNotEnrolled(err) {
		return nil
	}
	marked := Status{Revision: NoRevision, State: StateRevoked, WrittenAt: now, Connector: connector}
	// A snapshot that is missing or cannot be read is no reason not to mark.
	if last, err := s.LoadStatus(); err == nil {
		marked.Revision, marked.Name = last.Revision, last.Name
	}
	return s.SaveStatus(marked)
}

// MarkNoPlace replaces the snapshot with one that says this device has no
// place in any organization at now, and that its daemon is waiting for one. It
// drops what the device does not have: its addresses, its places in
// organizations, its services and peers. It keeps the revision and the name,
// and which organizations the device was last in with the time each one's
// sign-in lapses (Had), because the device is still theirs. The sign-ins that
// have lapsed at now are worked out again from those each time the mark is
// written, so one whose time passes while the daemon waits is said then.
// ClearNoPlace removes the mark once the device has a place.
//
// Without an identity it writes nothing, as MarkRevoked does not.
func (s *Store) MarkNoPlace(now time.Time, connector string) error {
	return s.MarkWaiting(now, connector, nil)
}

// MarkWaiting is MarkNoPlace for a daemon that says what it does with
// enrollments as well (Status.Enrollments): nil where it takes them.
func (s *Store) MarkWaiting(now time.Time, connector string, enrollments *EnrollmentsStatus) error {
	if _, err := s.LoadNode(); IsNotEnrolled(err) {
		return nil
	}
	marked := Status{Revision: NoRevision, State: StateNoPlace, WrittenAt: now, Connector: connector, Enrollments: enrollments}
	if last, err := s.LoadStatus(); err == nil {
		marked.Revision, marked.Name = last.Revision, last.Name
		marked.Had = last.had()
		marked.SignInExpired = last.ExpiredSignIns(now)
	}
	return s.SaveStatus(marked)
}

// MarkStopped writes down, as the last thing a daemon does with the state
// directory, that it stopped and why. The word is added to the last snapshot
// and nothing else in it is changed: what the device was in, its name, its
// revision, whether it had a place, and when the daemon wrote that. With no
// snapshot, or one that cannot be read, the word is all it writes, with the
// connector that wrote it and no instant of a snapshot. Only a program that
// holds the directory calls it (Exclusive): the file is then nobody else's to
// be writing.
//
// Enrollments alone goes: it is said of a daemon that runs.
//
// A device that was revoked keeps the word it has: that says more, and the
// daemon that wrote it has ended too. Without an identity it writes nothing,
// as MarkRevoked does not.
func (s *Store) MarkStopped(connector string, word Stopped) error {
	if _, err := s.LoadNode(); IsNotEnrolled(err) {
		return nil
	}
	marked := Status{Revision: NoRevision, Connector: connector}
	if last, err := s.LoadStatus(); err == nil {
		if last.State == StateRevoked {
			return nil
		}
		marked = last
	} else if update, err := s.LoadUpdate(); err == nil {
		// An install kept it (UpdateAnew), and no daemon has written since.
		marked.Update = update
	}
	marked.Stopped, marked.Enrollments = &word, nil
	return s.SaveStatus(marked)
}

// ClearStopped takes the last word out of the snapshot, for a daemon that is
// starting, and with it that the daemon before took no enrollments
// (Status.Enrollments), which one that was killed leaves with no last word. It
// changes nothing else: the file is again the snapshot that daemon last wrote.
// Where the word was all there was, the file goes with it, and where an install
// had kept where a release is told of, that stays (UpdateAnew).
func (s *Store) ClearStopped() error {
	last, err := s.LoadStatus()
	if err != nil || last.Stopped == nil && last.Enrollments == nil {
		return nil
	}
	if last.WrittenAt.IsZero() && last.Update != nil {
		return s.SaveStatus(Status{Revision: NoRevision, Update: last.Update})
	}
	if last.WrittenAt.IsZero() {
		if err := s.remove(statusFile); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("removing %s: %w", statusFile, err)
		}
		return nil
	}
	last.Stopped, last.Enrollments = nil, nil
	return s.SaveStatus(last)
}

// ClearRevoked removes the mark of a device that is being served again. Serve
// does not need it, because its next snapshot replaces the mark; an embedded
// node writes no snapshots.
func (s *Store) ClearRevoked() error {
	if last, err := s.LoadStatus(); err != nil || last.State != StateRevoked {
		return nil
	}
	if err := s.remove(statusFile); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("removing %s: %w", statusFile, err)
	}
	return nil
}

// ClearNoPlace removes the mark of a device that has been given a place. The
// daemon's next snapshot would replace it, but that is written once a config
// has been applied, and an embedded node writes none: until then the mark would
// say of a device that holds an address that it has none.
func (s *Store) ClearNoPlace() error {
	if last, err := s.LoadStatus(); err != nil || last.State != StateNoPlace {
		return nil
	}
	if err := s.remove(statusFile); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("removing %s: %w", statusFile, err)
	}
	return nil
}

// SaveStatus writes the snapshot, readable by anyone who knows its path.
func (s *Store) SaveStatus(status Status) error {
	return s.writeJSON(statusFile, status, publicFilePerm)
}
