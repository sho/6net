package selfupdate

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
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
}

// PendingPath is where the record for the binary at path is kept.
func PendingPath(binary string) string { return binary + ".updating" }

// ErrNoPending is ReadPending's answer when no update is unfinished.
var ErrNoPending = errors.New("no update is unfinished")

// ReadPending reads the record for binary. A record that is not one, which
// nothing here writes, is an error that is not ErrNoPending. Both versions in
// a record it returns are versions, so they are safe to show.
func ReadPending(binary string) (Pending, error) {
	raw, err := os.ReadFile(PendingPath(binary))
	if os.IsNotExist(err) {
		return Pending{}, ErrNoPending
	}
	if err != nil {
		return Pending{}, err
	}
	var record Pending
	if err := json.Unmarshal(raw, &record); err != nil || !version.Valid(record.From) || !version.Valid(record.To) || record.Started.IsZero() {
		return Pending{}, errors.New("not the record of an update")
	}
	return record, nil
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
