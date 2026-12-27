package selfupdate

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"debug/elf"
	"debug/macho"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const (
	archiveLimit = 256 << 20
	binaryLimit  = 512 << 20
	// binaryName is the client's entry in a release tarball.
	binaryName = "6net"
)

// lockName is the file an update of the binaries in a directory locks.
const lockName = ".6net-update.lock"

// lock takes the one lock an update of the binaries in dir holds, and returns
// what releases it. It does not wait: a second update is refused.
//
// The lock is on a file only the updating account can open. A lock is held
// through an open file, and any account that can read a thing can open it, so
// a lock on the directory itself, or on a file others can read, is one any
// local account can take and keep, and with it stop every update. The file is
// left in place: removing a lock file is how two holders come to hold two
// different files of one name.
func lock(dir string) (func(), error) {
	path := filepath.Join(dir, lockName)
	handle, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0o600)
	if err != nil {
		return nil, fmt.Errorf("opening the update lock %s: %w", path, err)
	}
	info, err := handle.Stat()
	if err != nil {
		handle.Close()
		return nil, err
	}
	owner, ok := info.Sys().(*syscall.Stat_t)
	if !info.Mode().IsRegular() || info.Mode().Perm() != 0o600 || !ok || int(owner.Uid) != os.Geteuid() || owner.Nlink != 1 {
		handle.Close()
		return nil, fmt.Errorf("%s is not a file that only this account can open, so it cannot be the update lock: remove it", path)
	}
	if err := syscall.Flock(int(handle.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		handle.Close()
		if errors.Is(err, syscall.EWOULDBLOCK) {
			return nil, fmt.Errorf("another update is already running in %s", dir)
		}
		return nil, fmt.Errorf("locking %s: %w", path, err)
	}
	return func() {
		syscall.Flock(int(handle.Fd()), syscall.LOCK_UN)
		handle.Close()
	}, nil
}

// syncDir has the directory's own entries written through, so that a rename
// or a new file in it is still there after the machine goes down.
func syncDir(dir string) error {
	handle, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer handle.Close()
	return handle.Sync()
}

// scratch is the pattern every file an update makes on its way is named by.
const scratch = ".6net-update-*"

// sweep removes what an earlier update left in dir when it was killed before
// it could tidy up, as by a machine going down. It runs under the lock, so
// nothing it removes belongs to an update that is still running.
func sweep(dir string) {
	stale, _ := filepath.Glob(filepath.Join(dir, scratch))
	for _, path := range stale {
		os.Remove(path)
	}
}

// fetchArchive downloads a release tarball into a new file in dir and returns
// its path, having checked it against the checksum the signed manifest gave.
func (c Checker) fetchArchive(ctx context.Context, archive Archive, dir string) (string, error) {
	file, err := os.CreateTemp(dir, scratch+".tar.gz")
	if err != nil {
		return "", err
	}
	defer file.Close()
	sum := sha256.New()
	if err := c.download(ctx, archive.URL, io.MultiWriter(file, sum), archiveLimit); err != nil {
		os.Remove(file.Name())
		return "", fmt.Errorf("downloading %s: %w", archive.URL, err)
	}
	if got := hex.EncodeToString(sum.Sum(nil)); got != archive.SHA256 {
		os.Remove(file.Name())
		return "", fmt.Errorf("the download from %s is not the release's archive: its SHA-256 is %s and the signed manifest says %s",
			archive.URL, got, archive.SHA256)
	}
	return file.Name(), nil
}

// extractBinary writes the client out of a release tarball into a new
// executable file in dir and returns its path, having checked it against the
// checksum the signed manifest gave. Nothing else in the tarball is written
// anywhere, and no name in it is used as a path.
func extractBinary(archivePath, dir, checksum string) (string, error) {
	archive, err := os.Open(archivePath)
	if err != nil {
		return "", err
	}
	defer archive.Close()
	unzipped, err := gzip.NewReader(archive)
	if err != nil {
		return "", errors.New("the release's archive is not a gzip file")
	}
	entries := tar.NewReader(unzipped)
	for {
		header, err := entries.Next()
		if err == io.EOF {
			return "", fmt.Errorf("the release's archive holds no %s", binaryName)
		}
		if err != nil {
			return "", errors.New("the release's archive is not a tar file")
		}
		if header.Typeflag == tar.TypeReg && strings.TrimPrefix(header.Name, "./") == binaryName {
			break
		}
	}

	// 0600 as it is made, and 0700 once whole: the account that fetched it
	// can run it to see what it is, and nobody else can do anything with it.
	file, err := os.CreateTemp(dir, scratch+".new")
	if err != nil {
		return "", err
	}
	defer file.Close()
	sum := sha256.New()
	written, err := io.Copy(io.MultiWriter(file, sum), io.LimitReader(entries, binaryLimit+1))
	switch {
	case err != nil:
		err = fmt.Errorf("unpacking the release's archive: %w", err)
	case written > binaryLimit:
		err = fmt.Errorf("the release's %s is more than %d bytes", binaryName, binaryLimit)
	case hex.EncodeToString(sum.Sum(nil)) != checksum:
		err = fmt.Errorf("the %s in the release's archive is not the release's binary: its SHA-256 is %s and the signed manifest says %s",
			binaryName, hex.EncodeToString(sum.Sum(nil)), checksum)
	default:
		if err = file.Chmod(0o700); err == nil {
			err = file.Sync()
		}
	}
	if err != nil {
		os.Remove(file.Name())
		return "", err
	}
	return file.Name(), nil
}

// checkPlatform refuses a binary that is not an executable for goos on
// goarch. A manifest lists every platform under its own key, so a wrong
// binary under the right key is a release that was put together wrongly, and
// starting it would be the first anyone heard of it.
func checkPlatform(path, goos, goarch string) error {
	wrong := fmt.Errorf("the release's binary is not a %s/%s executable", goos, goarch)
	switch goos {
	case "linux":
		file, err := elf.Open(path)
		if err != nil {
			return wrong
		}
		defer file.Close()
		machine, known := map[string]elf.Machine{"amd64": elf.EM_X86_64, "arm64": elf.EM_AARCH64}[goarch]
		if !known || file.Machine != machine || (file.Type != elf.ET_EXEC && file.Type != elf.ET_DYN) {
			return wrong
		}
	case "darwin":
		file, err := macho.Open(path)
		if err != nil {
			return wrong
		}
		defer file.Close()
		cpu, known := map[string]macho.Cpu{"amd64": macho.CpuAmd64, "arm64": macho.CpuArm64}[goarch]
		if !known || file.Cpu != cpu || file.Type != macho.TypeExec {
			return wrong
		}
	default:
		return fmt.Errorf("this client does not update itself on %s", goos)
	}
	return nil
}

// checkRuns starts the new binary once, to ask its version, before anything
// depends on it. By now it is the binary the signed manifest names.
func checkRuns(ctx context.Context, path, want string) error {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, path, "version")
	command.Env = []string{}
	command.Dir = filepath.Dir(path)
	out, err := command.Output()
	if err != nil {
		return fmt.Errorf("the release's binary does not run: %w", err)
	}
	said := strings.TrimSpace(string(out))
	if said != binaryName+" "+want && !strings.HasPrefix(said, binaryName+" "+want+" ") {
		return fmt.Errorf("the release's binary says it is %q, not %s", said, want)
	}
	return nil
}

// keepPrevious leaves the binary at path also at path.previous, replacing an
// older one. A hard link where the directory allows it, so the file a running
// daemon was started from is never rewritten; a copy where it does not.
func keepPrevious(path string) (string, error) {
	previous := path + ".previous"
	if err := os.Remove(previous); err != nil && !os.IsNotExist(err) {
		return "", err
	}
	if os.Link(path, previous) == nil {
		return previous, nil
	}
	source, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer source.Close()
	info, err := source.Stat()
	if err != nil {
		return "", err
	}
	copied, err := os.OpenFile(previous, os.O_WRONLY|os.O_CREATE|os.O_EXCL, info.Mode().Perm())
	if err != nil {
		return "", err
	}
	if _, err := io.Copy(copied, source); err != nil {
		copied.Close()
		os.Remove(previous)
		return "", err
	}
	if err := copied.Sync(); err != nil {
		copied.Close()
		os.Remove(previous)
		return "", err
	}
	return previous, copied.Close()
}
