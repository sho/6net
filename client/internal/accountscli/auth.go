// Package accountscli talks to the 6net accounts service on behalf of the CLI
// and keeps the device's CLI token in private state.
package accountscli

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/sho/6net/client/internal/origin"
	"golang.org/x/sys/unix"
)

const (
	// DefaultOrigin is the default 6net accounts service origin.
	DefaultOrigin = "https://login.6net.io"

	// EnvOrigin overrides the accounts service origin.
	EnvOrigin = "SIXNET_ACCOUNTS_ORIGIN"

	accountsSubdir = "accounts"
	authFileName   = "auth.json"

	stateDirPerm    = 0o711
	accountsDirPerm = 0o700
	authFilePerm    = 0o600
	maxAuthFileSize = 16 << 10
)

// ErrNotLoggedIn reports that no CLI token is stored in the state directory.
var ErrNotLoggedIn = errors.New("not logged in; run `6net login` first")

// Credentials holds the CLI bearer token and the accounts origin that issued it.
// String redacts the token so a value or pointer cannot leak into logs or errors.
type Credentials struct {
	Origin      string `json:"origin"`
	Token       string `json:"token"`
	DeviceLabel string `json:"device_label,omitempty"`
	NodeID      string `json:"node_id,omitempty"`
	// RemovedNodeID is the device the accounts service has said it removed
	// for this login, written down by `6net logout` before it does anything
	// on this machine. The login ended with that answer and cannot ask again,
	// so a logout that was stopped part way reads this to finish.
	RemovedNodeID string `json:"removed_node_id,omitempty"`
}

// String renders Credentials without the bearer token.
func (c Credentials) String() string {
	tok := "none"
	if c.Token != "" {
		tok = "REDACTED"
	}
	return fmt.Sprintf("accounts credentials (origin %s, device %q, node %s, token %s)", c.Origin, c.DeviceLabel, c.NodeID, tok)
}

// AuthStore persists CLI credentials in a 0600 file inside a 0700 directory
// beneath the configured state directory.
type AuthStore struct {
	Dir string
}

// DirPath returns the 0700 directory that holds the token file.
func (s *AuthStore) DirPath() string {
	return filepath.Join(s.Dir, accountsSubdir)
}

// Path returns the 0600 token file path.
func (s *AuthStore) Path() string {
	return filepath.Join(s.DirPath(), authFileName)
}

// Save atomically persists credentials with 0700 directory and 0600 file modes.
func (s *AuthStore) Save(creds Credentials) error {
	if !filepath.IsAbs(s.Dir) || filepath.Clean(s.Dir) == "/" {
		return errors.New("use an absolute, dedicated state directory")
	}
	if strings.TrimSpace(creds.Token) == "" {
		return errors.New("cannot save empty CLI token")
	}
	normOrigin, err := origin.Normalize(creds.Origin)
	if err != nil {
		return err
	}
	creds.Origin = normOrigin

	if err := os.MkdirAll(s.Dir, stateDirPerm); err != nil {
		return fmt.Errorf("creating %s: %w", s.Dir, err)
	}
	accDir := s.DirPath()
	if info, err := os.Lstat(accDir); err == nil {
		if info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
			return errors.New("CLI credentials directory must be a private directory, not a symlink")
		}
	} else if errors.Is(err, os.ErrNotExist) {
		if err := os.Mkdir(accDir, accountsDirPerm); err != nil && !errors.Is(err, os.ErrExist) {
			return fmt.Errorf("creating %s: %w", accDir, err)
		}
		if info, err := os.Lstat(accDir); err != nil {
			return fmt.Errorf("inspecting %s: %w", accDir, err)
		} else if info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
			return errors.New("CLI credentials directory must be a private directory, not a symlink")
		}
	} else {
		return fmt.Errorf("inspecting %s: %w", accDir, err)
	}

	dirFile, err := os.OpenFile(accDir, os.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW, 0)
	if err != nil {
		if errors.Is(err, unix.ELOOP) || errors.Is(err, unix.ENOTDIR) {
			return errors.New("CLI credentials directory must be a private directory, not a symlink")
		}
		return fmt.Errorf("opening %s: %w", accDir, err)
	}
	defer dirFile.Close()

	if err := dirFile.Chmod(accountsDirPerm); err != nil {
		return fmt.Errorf("securing %s: %w", accDir, err)
	}

	data, err := json.Marshal(creds)
	if err != nil {
		return errors.New("encoding CLI credentials failed")
	}

	tmp, err := os.CreateTemp(accDir, "."+authFileName+".*")
	if err != nil {
		return fmt.Errorf("creating a temp file in %s: %w", accDir, err)
	}
	defer os.Remove(tmp.Name())

	if err := tmp.Chmod(authFilePerm); err != nil {
		tmp.Close()
		return fmt.Errorf("securing %s: %w", tmp.Name(), err)
	}
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return fmt.Errorf("writing %s: %w", tmp.Name(), err)
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		return fmt.Errorf("syncing %s: %w", tmp.Name(), err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("closing %s: %w", tmp.Name(), err)
	}

	if err := os.Rename(tmp.Name(), s.Path()); err != nil {
		return fmt.Errorf("installing %s: %w", authFileName, err)
	}
	if err := dirFile.Sync(); err != nil {
		return fmt.Errorf("syncing %s: %w", accDir, err)
	}
	return nil
}

// Load reads stored CLI credentials, refusing symlinks or non-private permissions.
func (s *AuthStore) Load() (Credentials, error) {
	accDir := s.DirPath()
	dirInfo, err := os.Lstat(accDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return Credentials{}, ErrNotLoggedIn
		}
		return Credentials{}, fmt.Errorf("inspecting CLI credentials directory: %w", err)
	}
	if dirInfo.Mode()&os.ModeSymlink != 0 || !dirInfo.IsDir() {
		return Credentials{}, errors.New("CLI credentials directory must be a private directory, not a symlink")
	}

	path := s.Path()
	f, err := os.OpenFile(path, os.O_RDONLY|unix.O_NOFOLLOW, 0)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return Credentials{}, ErrNotLoggedIn
		}
		if errors.Is(err, unix.ELOOP) {
			return Credentials{}, errors.New("CLI credentials file must be a private regular file (chmod 600)")
		}
		return Credentials{}, fmt.Errorf("opening CLI credentials: %w", err)
	}
	defer f.Close()

	info, err := f.Stat()
	if err != nil {
		return Credentials{}, fmt.Errorf("inspecting CLI credentials: %w", err)
	}
	if !info.Mode().IsRegular() || info.Mode().Perm()&0o077 != 0 {
		return Credentials{}, errors.New("CLI credentials file must be a private regular file (chmod 600)")
	}

	raw, err := io.ReadAll(io.LimitReader(f, maxAuthFileSize+1))
	if err != nil {
		return Credentials{}, fmt.Errorf("reading CLI credentials: %w", err)
	}
	if len(raw) > maxAuthFileSize {
		return Credentials{}, errors.New("CLI credentials file is unexpectedly large")
	}

	var creds Credentials
	if err := json.Unmarshal(raw, &creds); err != nil {
		return Credentials{}, errors.New("CLI credentials file is corrupt; run `6net login` again")
	}
	if strings.TrimSpace(creds.Token) == "" {
		return Credentials{}, ErrNotLoggedIn
	}
	normOrigin, err := origin.Normalize(creds.Origin)
	if err != nil {
		return Credentials{}, errors.New("stored accounts origin is invalid; run `6net login` again")
	}
	creds.Origin = normOrigin
	return creds, nil
}

// Clear removes stored CLI credentials. Removing an absent file is not an error.
func (s *AuthStore) Clear() error {
	accDir := s.DirPath()
	dirInfo, err := os.Lstat(accDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("inspecting %s: %w", accountsSubdir, err)
	}
	if dirInfo.Mode()&os.ModeSymlink != 0 || !dirInfo.IsDir() {
		return errors.New("CLI credentials directory must be a private directory, not a symlink")
	}
	if err := os.Remove(s.Path()); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("removing %s: %w", authFileName, err)
	}
	_ = os.Remove(accDir)
	return nil
}

// ResolveOrigin selects and normalizes the accounts origin for login.
func ResolveOrigin(flagVal, envVal, fallback string) (string, error) {
	raw := strings.TrimSpace(flagVal)
	if raw == "" {
		raw = strings.TrimSpace(envVal)
	}
	if raw == "" {
		raw = strings.TrimSpace(fallback)
	}
	if raw == "" {
		raw = DefaultOrigin
	}
	return origin.Normalize(raw)
}

// ResolveStoredOrigin ensures authenticated commands never send a bearer token
// issued by one accounts origin to a different accounts origin.
func ResolveStoredOrigin(creds Credentials, flagVal, envVal string) (string, error) {
	stored, err := origin.Normalize(creds.Origin)
	if err != nil {
		return "", errors.New("stored accounts origin is invalid; run `6net login` again")
	}
	explicit := strings.TrimSpace(flagVal)
	if explicit == "" {
		explicit = strings.TrimSpace(envVal)
	}
	if explicit == "" {
		return stored, nil
	}
	norm, err := origin.Normalize(explicit)
	if err != nil {
		return "", err
	}
	if norm != stored {
		return "", fmt.Errorf("stored credentials are for %s, not %s; run `6net login` for that origin", stored, norm)
	}
	return stored, nil
}
