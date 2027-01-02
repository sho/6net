package state

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"time"

	"golang.org/x/sys/unix"
)

// A device that is already on 6net is given to a second tenant by presenting
// that tenant's enrolment over the overlay, with the device's own credential.
// The process that holds the overlay session is the daemon, and the process a
// person types the enrolment into is not, so the enrolment crosses between
// them here: one file in, one file out.
//
//   - attachFile is the handoff. It holds a nonce, so it is created 0600, whole
//     and at once, and only where nothing is waiting already. The daemon takes
//     it by renaming it away, which is the one moment that decides whether it
//     was the daemon's or was withdrawn, and deletes it before it does anything
//     with what it read.
//   - attachOutcomeFile is the answer. It never holds the nonce.
//
// Only the owner of the state directory can put a file in it, and the owner
// can read the node's credential, so a handoff says nothing a credential
// holder could not say itself.
//
// One command at a time leaves a handoff and waits for its answer: it holds
// attachLockFile from before it writes anything until it has its answer or has
// taken its handoff back. So a handoff that is waiting, and an outcome that has
// been written, are always that one command's, and a second command changes
// neither.
//
// A handoff can outlive its command. A command that is told to stop takes its
// handoff back, but one that is killed outright cannot, and if no daemon is
// running by then (it stopped after the command saw it), attachFile stays
// where it is, nonce and all, until the next command here withdraws it, a
// daemon starts and discards it, or the identity is removed (PurgeAttach).
// Nothing can be made to run at the moment a process is killed, so that is
// left as it is, for these reasons: the file is 0600 in a directory only its
// owner can list, and that owner already holds the node's credential, without
// which the nonce adds no machine; the nonce stops being worth anything when
// the enrolment expires or is used; and a daemon discards what is waiting when
// it takes the directory, and presents none whose command has stopped waiting
// (NotAfter).
const (
	attachFile        = "attach.json"
	attachOfferPrefix = ".attach.offer."
	attachTakenFile   = ".attach.taken"
	attachOutcomeFile = "attach-outcome.json"
	attachLockFile    = ".attach.lock"
)

// attachOfferOnce is the name an earlier version left every offer by.
const attachOfferOnce = ".attach.offer"

// offered reports whether name is one an offer has, or had in an earlier version
// of this program, until it is left: what stays where a command stopped between
// writing an offer and leaving it. Any other name is not this program's to
// delete.
func offered(name string) bool {
	of, ok := numbered(name)
	return name == attachOfferOnce || ok && (of+"." == attachOfferPrefix || of == "."+attachOfferOnce)
}

// ErrAttachPending reports that a handoff is already waiting to be taken.
var ErrAttachPending = errors.New("an enrolment is already waiting for the daemon")

// ErrAttachBusy reports that another command is adding this machine to
// something and has not finished.
var ErrAttachBusy = errors.New("another command is adding this machine to an organisation or account; wait for it to finish and try again")

// What a handoff asks the daemon for.
const (
	// AttachKindPresent presents the enrolment. It is what a handoff that
	// names no kind asks for.
	AttachKindPresent = "attach"
	// AttachKindDescribe asks what the enrolment is for and spends nothing.
	AttachKindDescribe = "describe"
)

// AttachRequest is the handoff: an enrolment for the running daemon to
// describe or to present.
type AttachRequest struct {
	// ID ties the outcome to this request. It is not a secret.
	ID string `json:"id"`
	// Kind is AttachKindPresent or AttachKindDescribe.
	Kind string `json:"kind,omitempty"`
	// NodeID is the node the person at the command line was shown and agreed
	// to add. The daemon acts only while that is still the node it is.
	NodeID string `json:"node_id"`
	// Via is how the claim is to be recorded: ViaLogin or ViaEnrollment.
	Via string `json:"via"`
	// NotAfter is when the command that left this stops waiting for it, RFC
	// 3339. A daemon that reads it later than that, or that cannot read the
	// time, does nothing with it: nobody is there to be told.
	NotAfter string `json:"not_after"`
	// Enrollment is what the daemon needs of the enrolment and no more
	// (ForAttach).
	Enrollment Enrollment `json:"enrollment"`
}

// ForAttach is the part of an enrolment that adds a node that has its
// identity: which enrolment it is, the nonce, when it ends, and what shows it
// to be for the 6net the node is on. The pre-auth key, the gateway's address
// and the origin are for a first join, which this is not, and are left out.
//
// A daemon from before the origin was left out compares one it is handed with
// the node's own, and discards a handoff whose origin differs. Handed none,
// it compares nothing, so it takes a handoff this writes.
func (e Enrollment) ForAttach() Enrollment {
	return Enrollment{
		EnrollmentID: e.EnrollmentID,
		Nonce:        e.Nonce,
		HeadURL:      e.HeadURL,
		ExpiresAt:    e.ExpiresAt,
		GatewayPort:  e.GatewayPort,
		GatewayCA:    e.GatewayCA,
	}
}

// String renders the request without the enrolment's secrets.
func (r AttachRequest) String() string {
	return fmt.Sprintf("attach request %s (%s, via %s, for node %s)", r.ID, r.Enrollment, r.Via, r.NodeID)
}

// LockAttach takes the one place in the queue for the running daemon, and
// answers ErrAttachBusy when another command has it. The caller keeps it until
// its handoff is settled or withdrawn, then calls release.
//
// The lock is a file this makes, so it is made only in a directory that is
// this account's: the directory is opened without following a link, its owner
// is read from what was opened, and the file is made inside that. A directory
// that is another account's (OtherOwnerError), or that a link stands in for
// (ErrLinkedDir), gets nothing.
func (s *Store) LockAttach() (release func(), err error) {
	if err := s.writes("locking the directory for an attach"); err != nil {
		return nil, err
	}
	dir, err := openOwned(s.Dir)
	if err != nil {
		return nil, err
	}
	defer dir.Close()
	fd, err := unix.Openat(int(dir.Fd()), attachLockFile, unix.O_RDWR|unix.O_CREAT|unix.O_NOFOLLOW|unix.O_CLOEXEC, filePerm)
	if err != nil {
		return nil, fmt.Errorf("opening %s: %w", attachLockFile, err)
	}
	f := os.NewFile(uintptr(fd), filepath.Join(s.Dir, attachLockFile))
	if err := flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		f.Close()
		if errors.Is(err, unix.EWOULDBLOCK) {
			return nil, ErrAttachBusy
		}
		return nil, fmt.Errorf("locking %s: %w", attachLockFile, err)
	}
	return func() { unlock(f); f.Close() }, nil
}

// watchLockFile is the lock a program holds for as long as it takes
// handoffs: the daemon, while its watcher runs.
const watchLockFile = ".watch.lock"

// LockWatch takes the lock that says a program on this directory takes
// handoffs, and is kept for as long as it does. The daemon takes it as soon
// as it has the directory and keeps it until it lets the directory go
// (sixnet.Client.Run), so that an enrolment left while its node is still
// coming up is taken when it is up. One that was waiting before is not for it,
// and it discards that first (attach.Watcher.DiscardWaiting).
//
// The directory's own lock says that something is running the device, and
// not what. A command that finds the directory held leaves an enrolment for
// the daemon to present, and waits. Left for a program that runs the device
// and never looks, an application that embeds the client or a relay, it
// would wait out its whole time and then say a daemon did not answer. So
// whatever does look says so with this, and a command asks before it leaves
// anything (Watched).
//
// It is taken by a program that holds the directory, so nothing else wants
// it for more than the moment a command's look lasts, and it waits out that
// moment.
func (s *Store) LockWatch() (release func(), err error) {
	// In the directory that is held, where one is: the file is then in the
	// directory this program has locked, whatever its name leads to.
	dir := s.held
	if dir == nil {
		opened, err := openOwned(s.Dir)
		if err != nil {
			return nil, err
		}
		defer opened.Close()
		dir = opened
	}
	fd, err := unix.Openat(int(dir.Fd()), watchLockFile, unix.O_RDWR|unix.O_CREAT|unix.O_NOFOLLOW|unix.O_CLOEXEC, filePerm)
	if err != nil {
		return nil, fmt.Errorf("opening %s: %w", watchLockFile, err)
	}
	f := os.NewFile(uintptr(fd), filepath.Join(s.Dir, watchLockFile))
	for tries := 0; ; tries++ {
		err := flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB)
		if err == nil {
			return func() { unlock(f); f.Close() }, nil
		}
		if err == unix.EINTR || (err == unix.EWOULDBLOCK && tries < 100) {
			// A command is looking. Its look is over in a moment.
			time.Sleep(10 * time.Millisecond)
			continue
		}
		f.Close()
		return nil, fmt.Errorf("locking %s: %w", watchLockFile, err)
	}
}

// Watched reports whether a program that takes handoffs is running on this
// directory: whether LockWatch is held. It takes nothing and makes nothing.
// A directory with no such lock file has never had such a program.
func (s *Store) Watched() (bool, error) {
	f, err := os.OpenFile(filepath.Join(s.Dir, watchLockFile), os.O_RDONLY|unix.O_NOFOLLOW, 0)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	defer f.Close()
	for {
		// Shared, so that two commands looking at once do not each take the
		// other for a daemon.
		err := flock(int(f.Fd()), unix.LOCK_SH|unix.LOCK_NB)
		switch err {
		case nil:
			unlock(f)
			return false, nil
		case unix.EINTR:
			continue
		case unix.EWOULDBLOCK:
			return true, nil
		default:
			return false, fmt.Errorf("looking at %s: %w", watchLockFile, err)
		}
	}
}

// How an attach ended.
const (
	// AttachAttached: the control plane gave this device to the enrolment's
	// tenant.
	AttachAttached = "attached"
	// AttachRefused: the control plane answered, and the answer was no.
	AttachRefused = "refused"
	// AttachDiscarded: the daemon would not present the enrolment. It was not
	// spent.
	AttachDiscarded = "discarded"
	// AttachFailed: the enrolment was presented and no answer came back that
	// settles it. It may have been spent.
	AttachFailed = "failed"
	// AttachDescribed: the control plane said what the enrolment is for.
	// Nothing was spent.
	AttachDescribed = "described"
	// AttachUndescribed: the control plane did not say what the enrolment is
	// for. Nothing was spent.
	AttachUndescribed = "undescribed"
)

// AttachOutcome is what the daemon says happened. It has no field a nonce
// could be put in.
type AttachOutcome struct {
	ID           string `json:"id"`
	EnrollmentID string `json:"enrollment_id"`
	Result       string `json:"result"`
	// Reason is one word from a fixed vocabulary, or empty.
	Reason    string `json:"reason,omitempty"`
	Status    int    `json:"status,omitempty"`
	NodeID    string `json:"node_id,omitempty"`
	NetworkID string `json:"network_id,omitempty"`
	// NetworkName and NetworkSlug are what the control plane calls the
	// enrolment's organisation, for a description. They are text for a person
	// and are cleaned before they are written here.
	NetworkName string `json:"network_name,omitempty"`
	NetworkSlug string `json:"network_slug,omitempty"`
	// Person and Networks are the rest of a description: whether the enrolment
	// is a person's, and every network it would put the node in.
	Person   bool            `json:"person,omitempty"`
	Networks []AttachNetwork `json:"networks,omitempty"`
	At       string          `json:"at"`
}

// AttachNetwork is one network a description names. The name and slug are
// cleaned as an outcome's own are.
type AttachNetwork struct {
	ID   string `json:"id"`
	Name string `json:"name,omitempty"`
	Slug string `json:"slug,omitempty"`
}

// OfferAttach leaves an enrolment for the running daemon. It refuses when one
// is waiting already, and never replaces it.
func (s *Store) OfferAttach(request AttachRequest) error {
	if err := s.writes("leaving an enrolment for the daemon"); err != nil {
		return err
	}
	// The whole file under a name nothing reads, then a link to the name the
	// daemon takes: a link fails where a rename would replace, so the file
	// appears complete, with its mode, and only where there was none.
	request.Enrollment = request.Enrollment.ForAttach()
	data, err := json.Marshal(request)
	if err != nil {
		return errors.New("encoding the enrolment for the daemon")
	}
	// As every write here: the directory is this account's to list and nobody
	// else's, whoever made it.
	if err := os.MkdirAll(s.Dir, dirPerm); err != nil {
		return fmt.Errorf("creating %s: %w", s.Dir, err)
	}
	if err := os.Chmod(s.Dir, dirPerm); err != nil {
		return fmt.Errorf("securing %s: %w", s.Dir, err)
	}
	offer, err := os.CreateTemp(s.Dir, attachOfferPrefix+"*")
	if err != nil {
		return fmt.Errorf("leaving the enrolment for the daemon: %w", err)
	}
	defer os.Remove(offer.Name())
	if err := offer.Chmod(filePerm); err == nil {
		_, err = offer.Write(data)
	}
	if closeErr := offer.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return fmt.Errorf("leaving the enrolment for the daemon: %w", err)
	}

	err = os.Link(offer.Name(), filepath.Join(s.Dir, attachFile))
	if errors.Is(err, os.ErrExist) {
		return ErrAttachPending
	}
	if err != nil {
		return fmt.Errorf("leaving the enrolment for the daemon: %w", err)
	}
	return nil
}

// WithdrawAttach takes a handoff back. True means it was still waiting, so
// nothing presented it; false means it was gone, which is the daemon having
// taken it.
func (s *Store) WithdrawAttach() (bool, error) {
	err := s.remove(attachFile)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("withdrawing the enrolment: %w", err)
	}
	return true, nil
}

// AttachLeft is which of the two names a handoff has are there, whatever is by them:
// the one it waits by, and the one it is given as it is taken. It takes nothing. A
// daemon asks as it starts: something by the first would be taken for a handoff that
// was left for it, and something by the second keeps it from taking any. Where that
// cannot be told it answers both, with the error.
func (s *Store) AttachLeft() ([]string, error) {
	handoff := []string{attachFile, attachTakenFile}
	names, err := s.names()
	if err != nil {
		return handoff, fmt.Errorf("looking for an enrolment left for the daemon: %w", err)
	}
	return slices.DeleteFunc(handoff, func(name string) bool { return !slices.Contains(names, name) }), nil
}

// TakeAttach is the daemon's: it takes the waiting handoff, if there is one,
// and deletes it before returning what it held. A handoff is taken once.
//
// One that is not a private regular file of this account's is deleted unread. What
// cannot be deleted, as a directory with something in it, stays by the name it was
// taken by, unread as well, and the error says so.
func (s *Store) TakeAttach() (AttachRequest, bool, error) {
	if err := s.writes("taking an enrolment left for the daemon"); err != nil {
		return AttachRequest{}, false, err
	}
	taken := filepath.Join(s.Dir, attachTakenFile)
	if err := os.Rename(filepath.Join(s.Dir, attachFile), taken); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return AttachRequest{}, false, nil
		}
		return AttachRequest{}, false, fmt.Errorf("taking the enrolment: %w", err)
	}
	defer os.Remove(taken)

	var stat unix.Stat_t
	if err := unix.Lstat(taken, &stat); err != nil {
		return AttachRequest{}, false, fmt.Errorf("inspecting the enrolment: %w", err)
	}
	if stat.Mode&unix.S_IFMT != unix.S_IFREG || stat.Mode&0o077 != 0 || int(stat.Uid) != os.Geteuid() {
		const not = "the enrolment left for the daemon was not a private file of this account's"
		if err := os.Remove(taken); err != nil {
			return AttachRequest{}, false, fmt.Errorf("%s; it was not read, and could not be deleted: %w", not, err)
		}
		return AttachRequest{}, false, errors.New(not + "; it was deleted unread")
	}

	var request AttachRequest
	if err := s.readJSON(attachTakenFile, &request); err != nil {
		// The parse error could quote the file, and the file holds a nonce.
		return AttachRequest{}, false, errors.New("the enrolment left for the daemon could not be read; it was deleted")
	}
	if err := os.Remove(taken); err != nil {
		return AttachRequest{}, false, fmt.Errorf("deleting the enrolment before presenting it: %w", err)
	}
	return request, true, nil
}

// attachOfferStaleAfter is how old an offer is before a daemon takes it for one
// a stopped command left. A live command writes its offer and leaves it for
// the daemon in one breath, so one that has lain this long is nobody's.
const attachOfferStaleAfter = time.Minute

// DiscardStaleOffers deletes what a command that stopped halfway left behind:
// an offer it had written and not yet left for the daemon. Each holds a nonce.
// It is for a command that holds the attach lock, so that no offer is another
// live command's.
func (s *Store) DiscardStaleOffers() error {
	return s.discardOffers(0)
}

// discardOffers deletes every offer older than age. The offers are found and
// deleted in the store's directory itself: for a held store that is the one
// that was opened, and not whatever its name leads to.
func (s *Store) discardOffers(age time.Duration) error {
	names, err := s.names()
	if err != nil {
		return fmt.Errorf("looking for stale enrolment files: %w", err)
	}
	for _, name := range names {
		if !offered(name) {
			continue
		}
		if age > 0 {
			written, err := s.modTime(name)
			if err != nil || time.Since(written) < age {
				continue
			}
		}
		if err := s.remove(name); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("removing %s: %w", name, err)
		}
	}
	return nil
}

// DiscardStaleAttach is the daemon's, as it starts and now and then after: it
// deletes a handoff an earlier daemon had taken and not yet deleted, and
// every offer a stopped command left. None is presented.
//
// The daemon holds no lock against a command, so it tells a stopped command's
// offer from a live one's by its age, and leaves any that is new.
//
// What was taken and cannot be deleted does not keep the offers: each holds a
// nonce too.
func (s *Store) DiscardStaleAttach() error {
	return errors.Join(s.discardTaken(), s.discardOffers(attachOfferStaleAfter))
}

func (s *Store) discardTaken() error {
	if err := s.remove(attachTakenFile); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("removing %s: %w", attachTakenFile, err)
	}
	return nil
}

// PurgeAttach deletes every trace of a handoff: one that is waiting, one that
// was taken, stale offers, and the last outcome. It goes with the identity: an
// enrolment a person agreed to add one node with is not left for the next node
// this directory holds.
func (s *Store) PurgeAttach() error {
	for _, name := range []string{attachFile, attachOutcomeFile} {
		if err := s.remove(name); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("removing %s: %w", name, err)
		}
	}
	// Whoever is at work or not: the identity these were for is going.
	if err := s.discardTaken(); err != nil {
		return err
	}
	return s.DiscardStaleOffers()
}

// SaveAttachOutcome writes what happened to a handoff.
func (s *Store) SaveAttachOutcome(outcome AttachOutcome) error {
	return s.writeJSON(attachOutcomeFile, outcome, filePerm)
}

// LoadAttachOutcome reads the last outcome. None is os.ErrNotExist.
func (s *Store) LoadAttachOutcome() (AttachOutcome, error) {
	var outcome AttachOutcome
	if err := s.readJSON(attachOutcomeFile, &outcome); err != nil {
		return AttachOutcome{}, err
	}
	return outcome, nil
}

// ClearAttachOutcome forgets the last outcome.
func (s *Store) ClearAttachOutcome() error {
	if err := s.remove(attachOutcomeFile); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("removing %s: %w", attachOutcomeFile, err)
	}
	return nil
}
