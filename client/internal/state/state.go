// Package state persists network identity and diagnostic snapshots.
// The directory is 0711 and status.json is 0644: the daemon writes as root and
// the person reads its status as themselves, so that one file, which carries no
// secret, is readable by its exact path. Nothing else in the directory is.
//
// The rename is atomic because the temp file and its target share a directory,
// which is a Unix guarantee. On Windows it is best effort — this targets
// macOS and Linux laptops, and a Windows connector will want a real
// replace-file call before it can make the same promise.
package state

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"github.com/sho/6net/client/internal/product"
)

const (
	// dirPerm is traversable but not listable: the person can open the one
	// public file by its exact path, nothing else in the directory is
	// advertised, and every secret stays unreadable by its own mode.
	dirPerm = 0o711
	// filePerm is every file's mode but one: owner-only, because the file may
	// hold a secret.
	filePerm = 0o600
	// publicFilePerm is status.json's mode alone. That file is observability
	// with no secret in it — see statusFile — and is the one thing the person
	// reads from a directory the root daemon owns.
	publicFilePerm = 0o644
)

// LockFile is the name of the directory's lock file, for an install that gives
// the directory to another account.
const LockFile = lockFile

// Names is every name a store keeps something by in its directory, the locks
// included. What the engine keeps is under TSNetDir, and is not among them.
func Names() []string {
	return []string{
		nodeFile, enrollmentFile, statusFile, modeFile, ingressFile, claimsFile, netCheckFile,
		attachFile, attachTakenFile, attachOutcomeFile,
		lockFile, attachLockFile, watchLockFile,
	}
}

// LoginDir is the directory of the command's login to the accounts service, in
// the state directory. The daemon opens nothing in it.
const LoginDir = "accounts"

// Unfinished reports whether name is one the store gives a file it is still
// writing: one of its own names (Names) between a dot and a number, or an offer
// for the daemon (OfferAttach). A program that is stopped as it writes leaves
// one behind, and nothing opens it after.
func Unfinished(name string) bool {
	if offered(name) {
		return true
	}
	of, ok := numbered(name)
	return ok && strings.HasPrefix(of, ".") && slices.Contains(Names(), of[1:])
}

// numbered is what comes before the last dot of name, where a number comes
// after it as os.CreateTemp and createIn write one: 32 bits, in decimal.
func numbered(name string) (of string, ok bool) {
	dot := strings.LastIndexByte(name, '.')
	if dot < 0 {
		return "", false
	}
	n, err := strconv.ParseUint(name[dot+1:], 10, 32)
	return name[:dot], err == nil && strconv.FormatUint(n, 10) == name[dot+1:]
}

// Store is one state directory.
type Store struct {
	Dir               string
	writeJSONOverride func(string, any, os.FileMode) error
	// onSync is told each time a durable write reaches the disk. Tests only.
	onSync func(what string)
	// held is the directory Exclusive locked, for a store it made, or the
	// one Hold opened: see Held.
	held *os.File
	// through is a store that reads and deletes through held and not by its
	// path: one Hold made.
	through bool
	// taken is the directory's lock, for a held store that has taken it
	// (Lock). Close lets it go.
	taken *held
	// after is LetGoAfter's.
	after func(letGo func())
	// rewrites is ToRewrite's.
	rewrites bool
}

func DefaultDir() string { return product.Default().UserDir() }

func (s *Store) readJSON(name string, into any) error {
	data, err := s.readFile(name)
	if err != nil {
		return err
	}
	if err := json.Unmarshal(data, into); err != nil {
		return fmt.Errorf("parsing %s: %w", filepath.Join(s.Dir, name), err)
	}
	return nil
}

// writeJSON writes atomically: a temp file in the target's own directory,
// chmod'd to mode before anything lands in it, renamed over the target. The
// mode is the caller's to name, because only the caller knows whether what it
// writes is a secret.
func (s *Store) writeJSON(name string, value any, mode os.FileMode) error {
	return s.write(name, value, mode, false)
}

// writeDurable is writeJSON for a file whose loss would be believed: the file
// is on disk before it takes its name, and the name is on disk before this
// returns. A record that a power cut could take back is a record that says
// less than what happened.
func (s *Store) writeDurable(name string, value any, mode os.FileMode) error {
	return s.write(name, value, mode, true)
}

func (s *Store) write(name string, value any, mode os.FileMode, durable bool) error {
	if err := s.writes("writing " + name); err != nil {
		return err
	}
	if s.writeJSONOverride != nil {
		return s.writeJSONOverride(name, value, mode)
	}
	data, err := json.Marshal(value)
	if err != nil {
		return fmt.Errorf("encoding %s: %w", name, err)
	}
	return s.writeBytes(name, data, mode, durable)
}

// writeBytes is write for what is to be in the file byte for byte.
func (s *Store) writeBytes(name string, data []byte, mode os.FileMode, durable bool) error {
	if err := s.writes("writing " + name); err != nil {
		return err
	}
	if err := os.MkdirAll(s.Dir, dirPerm); err != nil {
		return fmt.Errorf("creating %s: %w", s.Dir, err)
	}
	// MkdirAll on a directory that already exists says nothing about its mode,
	// and a state dir someone else created at 0755 lists every file in it to
	// anyone who asks. Set it every time; on the common path this is one cheap
	// no-op syscall.
	if err := os.Chmod(s.Dir, dirPerm); err != nil {
		return fmt.Errorf("securing %s: %w", s.Dir, err)
	}

	tmp, err := os.CreateTemp(s.Dir, "."+name+".*")
	if err != nil {
		return fmt.Errorf("creating a temp file in %s: %w", s.Dir, err)
	}
	defer os.Remove(tmp.Name()) // no-op once the rename has succeeded

	if err := tmp.Chmod(mode); err != nil {
		tmp.Close()
		return fmt.Errorf("securing %s: %w", tmp.Name(), err)
	}
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return fmt.Errorf("writing %s: %w", tmp.Name(), err)
	}
	if durable {
		if err := tmp.Sync(); err != nil {
			tmp.Close()
			return fmt.Errorf("writing %s to disk: %w", name, err)
		}
		if s.onSync != nil {
			s.onSync("file")
		}
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("closing %s: %w", tmp.Name(), err)
	}

	if err := os.Rename(tmp.Name(), filepath.Join(s.Dir, name)); err != nil {
		return fmt.Errorf("installing %s: %w", name, err)
	}
	if durable {
		if err := syncDir(s.Dir); err != nil {
			return fmt.Errorf("writing %s to disk: %w", name, err)
		}
		if s.onSync != nil {
			s.onSync("dir")
		}
	}
	return nil
}

// syncDir puts a directory's entries on disk: a rename is durable only once
// the directory that holds the name is.
func syncDir(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}
