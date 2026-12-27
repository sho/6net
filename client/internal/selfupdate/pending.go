package selfupdate

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
	"time"

	"github.com/sho/6net/client/internal/version"
)

// Pending is the record of an update that has replaced a binary and has not
// yet seen the daemon come up on it. It is written, and written through to
// the disk, before the binary is replaced, and removed once the update is
// confirmed or undone. So a machine that goes down in between comes back
// with the record still there, beside the binary it is about, and the next
// `6net update` finishes what was started or takes it back.
type Pending struct {
	// From is the version that was replaced, kept as <binary>.previous.
	From string `json:"from"`
	// To is the version put in its place.
	To string `json:"to"`
	// Started is when.
	Started time.Time `json:"started"`
	// Instance is the supervisor's name for the daemon process that was
	// running the old binary when the swap was made, and empty when none
	// was. A daemon still running under that name was never restarted.
	Instance string `json:"instance,omitempty"`
}

// recordLimit is far more than a record is.
const recordLimit = 4 << 10

// PendingPath is where the record for the binary at path is kept.
func PendingPath(binary string) string { return binary + ".updating" }

// ErrNoPending is ReadPending's answer when no update is unfinished.
var ErrNoPending = errors.New("no update is unfinished")

// errNotARecord is its answer for a file that is not what writePending
// writes.
var errNotARecord = errors.New("not the record of an update")

// ReadPending reads the record for binary. A record that is not one, which
// nothing here writes, is an error that is not ErrNoPending. Both versions in
// a record it returns are versions, so they are safe to show.
//
// The record is believed only if it is in the hands the binary is in (see
// sameHands): what it says decides whether a binary is put back and a
// service restarted, and that is not for another account to say. The
// directory is root's alone wherever root updates, so nobody else can put a
// file there today; the rule does not lean on that.
func ReadPending(binary string) (Pending, error) {
	file, err := os.OpenFile(PendingPath(binary), os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if os.IsNotExist(err) {
		return Pending{}, ErrNoPending
	}
	if err != nil {
		return Pending{}, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return Pending{}, err
	}
	if err := sameHands(info, binary); err != nil {
		return Pending{}, err
	}
	raw, err := io.ReadAll(io.LimitReader(file, recordLimit+1))
	if err != nil {
		return Pending{}, err
	}
	var record Pending
	if len(raw) > recordLimit || json.Unmarshal(raw, &record) != nil ||
		!version.Valid(record.From) || !version.Valid(record.To) || record.Started.IsZero() || !plain(record.Instance) {
		return Pending{}, errNotARecord
	}
	return record, nil
}

// plain says an instance name is short and printable.
func plain(name string) bool {
	if len(name) > 128 {
		return false
	}
	for _, c := range []byte(name) {
		if c < 0x21 || c > 0x7e {
			return false
		}
	}
	return true
}

// sameHands says whether the file info describes is in the hands the binary
// is in: a regular file and not a link to one, owned by the account that
// owns the binary, and writable by no other. It is the rule root's binary is
// itself held to before an update begins, applied to the files beside it
// that an update acts on: the record it reads and the old binary it runs.
// info must come from Lstat or from an open that follows no symlink.
func sameHands(info os.FileInfo, binary string) error {
	beside, err := os.Stat(binary)
	if err != nil {
		return err
	}
	owner, ok := info.Sys().(*syscall.Stat_t)
	wanted, known := beside.Sys().(*syscall.Stat_t)
	switch {
	case !info.Mode().IsRegular():
		return fmt.Errorf("%s is not a regular file", info.Name())
	case !ok || !known:
		return fmt.Errorf("%s has no owner this machine reports", info.Name())
	case owner.Uid != wanted.Uid:
		return fmt.Errorf("%s is owned by uid %d and %s by uid %d", info.Name(), owner.Uid, filepath.Base(binary), wanted.Uid)
	case info.Mode().Perm()&0o022 != 0:
		return fmt.Errorf("%s is %s, writable by accounts other than its owner", info.Name(), info.Mode())
	}
	return nil
}

// writePending leaves the record on disk before anything it describes
// happens: the file whole, then its name, then the directory.
func writePending(binary string, record Pending) error {
	raw, err := json.Marshal(record)
	if err != nil {
		return err
	}
	dir := filepath.Dir(binary)
	file, err := os.CreateTemp(dir, scratch+".updating")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	_, err = file.Write(append(raw, '\n'))
	if err == nil {
		// Anyone may read it: `6net status` says so when it is there.
		err = file.Chmod(0o644)
	}
	if err == nil {
		err = file.Sync()
	}
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if err := os.Rename(file.Name(), PendingPath(binary)); err != nil {
		return err
	}
	return syncDir(dir)
}

// clearPending forgets the record: the update it described is confirmed, or
// the binary it replaced is back.
func clearPending(binary string) {
	if os.Remove(PendingPath(binary)) == nil {
		syncDir(filepath.Dir(binary))
	}
}
