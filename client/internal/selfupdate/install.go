package selfupdate

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
	"time"

	"github.com/sho/6net/client/internal/version"
)

// Service is the supervised daemon an update restarts onto the new binary.
type Service interface {
	// Stopped says the supervisor holds no daemon and is not starting one: a
	// service a person stopped, or one it gave up on. An update leaves such a
	// service as it is.
	Stopped(ctx context.Context) (bool, error)
	// Instance is the supervisor's name for the daemon process that is
	// running, which is another name whenever the daemon has been started
	// again, and empty when none is running.
	Instance(ctx context.Context) string
	// Restart has the supervisor start the running daemon again from the
	// binary now at its path, and changes nothing else about the service.
	Restart(ctx context.Context) error
	// Healthy returns nil once a daemon started after since has shown that it
	// runs version and goes on running it (see AwaitHealthy), and an error
	// when ctx ends first.
	Healthy(ctx context.Context, version string, since time.Time) error
	// RestartCommand is what a person types to restart the daemon by hand.
	RestartCommand() string
}

// Installer replaces one client binary with a newer release.
type Installer struct {
	// Checker verifies the release. A Checker with no Verifier installs
	// nothing.
	Checker
	// Binary is the file to replace: absolute, with its symlinks resolved.
	Binary string
	// Running is the version of the binary at Binary.
	Running string
	// GOOS and GOARCH name the build to install.
	GOOS, GOARCH string
	// Pre allows a pre-release.
	Pre bool
	// Service is the daemon running Binary, and nil when nothing supervised
	// runs it.
	Service Service
	// HealthWait is how long a restarted daemon has to show it is healthy:
	// the new one before the old one is put back, and then the old one. Zero
	// is two minutes.
	HealthWait time.Duration
	// Out is where what was done is said.
	Out io.Writer
}

// ErrNoManifest is why nothing is installed when the control plane names no
// release manifest.
var ErrNoManifest = errors.New("the control plane names no release manifest, so there is no signed release to install")

const (
	// defaultHealthWait leaves a daemon a minute to join and apply a config
	// document, and then the two heartbeats AwaitHealthy can need.
	defaultHealthWait = 2 * time.Minute
	downloadTimeout   = 15 * time.Minute
	// RestartTimeout is the restart's own. It is longer than the service file
	// of this client lets a stop take, with the clean-up after it (supervise.RenderSystemd,
	// supervise.RenderLaunchd).
	RestartTimeout = 2 * time.Minute
)

// Install fetches the manifest at manifestURL and, if a release key signed it
// and it names a newer release than the running one, replaces the binary with
// that release's and restarts the daemon onto it.
//
// Nothing on disk changes until the new binary has been checked four ways: the
// manifest's signature, the archive's checksum, the binary's checksum, and
// that it is an executable for this platform that says it is that version.
// The swap is one rename. The binary it replaces stays beside it as
// <binary>.previous, and is put back if the daemon does not come up on the new
// one and stay up.
//
// An update that an earlier Install began and did not finish, as when the
// machine went down under it, is finished or taken back first, and that
// needs no manifest: with manifestURL empty Install does that much and then
// returns ErrNoManifest.
func (i Installer) Install(ctx context.Context, manifestURL string) error {
	if i.Verify == nil {
		return ErrCannotVerify
	}
	if i.Out == nil {
		i.Out = io.Discard
	}
	dir := filepath.Dir(i.Binary)

	unlock, err := lock(dir)
	if err != nil {
		return err
	}
	defer unlock()
	if err := i.resume(ctx); err != nil {
		return err
	}
	sweep(dir)

	if manifestURL == "" {
		return ErrNoManifest
	}
	manifest, err := i.Manifest(ctx, manifestURL)
	if err != nil {
		return err
	}
	target := manifest.LatestVersion
	order, release := version.Compare(i.Running, target)
	switch {
	case !release:
		return fmt.Errorf("this build (%s) is not a release, and is not replaced by one", i.Running)
	case order >= 0:
		fmt.Fprintf(i.Out, "this is %s and the newest release is %s: nothing to install\n", i.Running, target)
		return nil
	case version.Prerelease(target) && !i.Pre:
		return fmt.Errorf("%s is a pre-release: pass --pre to install it", target)
	}
	platform := i.GOOS + "/" + i.GOARCH
	archive, hasArchive := manifest.Archives[platform]
	checksum, hasChecksum := manifest.Checksums[platform]
	if !hasArchive || !hasChecksum {
		return fmt.Errorf("release %s has no build for %s", target, platform)
	}

	fmt.Fprintf(i.Out, "release %s is signed by a release key; downloading %s\n", target, archive.URL)
	downloading, stop := context.WithTimeout(ctx, downloadTimeout)
	downloaded, err := i.fetchArchive(downloading, archive, dir)
	stop()
	if err != nil {
		return err
	}
	defer os.Remove(downloaded)
	replacement, err := extractBinary(downloaded, dir, checksum)
	os.Remove(downloaded)
	if err != nil {
		return err
	}
	// Gone by the time this returns unless it was renamed into place.
	defer os.Remove(replacement)

	// It is run once, to see that it starts and is what it says, while it is
	// still this account's alone. Only then is it given the owner and the
	// mode of the binary it replaces.
	if err := checkPlatform(replacement, i.GOOS, i.GOARCH); err != nil {
		return err
	}
	if err := checkRuns(ctx, replacement, target); err != nil {
		return err
	}
	if err := likeTheOld(replacement, i.Binary); err != nil {
		return err
	}

	stopped, instance := false, ""
	if i.Service != nil {
		if stopped, err = i.Service.Stopped(ctx); err != nil {
			return fmt.Errorf("asking the supervisor about the service: %w", err)
		}
		instance = i.Service.Instance(ctx)
	}

	previous, err := keepPrevious(i.Binary)
	if err != nil {
		return fmt.Errorf("keeping the running binary as %s.previous: %w", i.Binary, err)
	}
	// Written, and on the disk, before the binary changes: from here until
	// the update is confirmed or undone, a machine that goes down comes back
	// knowing what was in progress.
	since := time.Now()
	if err := writePending(i.Binary, Pending{From: i.Running, To: target, Started: since.UTC(), Instance: instance}); err != nil {
		os.Remove(previous)
		return fmt.Errorf("recording the update before making it: %w", err)
	}
	if err := os.Rename(replacement, i.Binary); err != nil {
		os.Remove(previous)
		clearPending(i.Binary)
		return fmt.Errorf("replacing %s: %w", i.Binary, err)
	}
	syncDir(dir)
	fmt.Fprintf(i.Out, "replaced %s with %s; %s is kept at %s\n", i.Binary, target, i.Running, previous)

	switch {
	case i.Service == nil:
		clearPending(i.Binary)
		fmt.Fprintf(i.Out, "no 6net service is installed here: whatever runs %s runs %s the next time it starts\n", i.Binary, target)
		return nil
	case stopped:
		clearPending(i.Binary)
		fmt.Fprintf(i.Out, "the 6net service is not running, and was left that way: it runs %s when it is next started (%s)\n",
			target, i.Service.RestartCommand())
		return nil
	}

	failure := i.restart(ctx)
	if failure == nil {
		fmt.Fprintf(i.Out, "restarted the service; waiting up to %s for it to show it is running %s and stays up\n", i.healthWait(), target)
		failure = i.healthy(ctx, target, since)
	}
	if failure == nil {
		clearPending(i.Binary)
		fmt.Fprintf(i.Out, "the service is running %s\n", target)
		return nil
	}
	return i.rollBack(ctx, previous, i.Running, target, failure)
}

func (i Installer) healthWait() time.Duration {
	if i.HealthWait == 0 {
		return defaultHealthWait
	}
	return i.HealthWait
}

// restart is the service's restart under its own deadline, which is not the
// time the daemon then has to come up.
func (i Installer) restart(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, RestartTimeout)
	defer cancel()
	return i.Service.Restart(ctx)
}

func (i Installer) healthy(ctx context.Context, version string, since time.Time) error {
	ctx, cancel := context.WithTimeout(ctx, i.healthWait())
	defer cancel()
	return i.Service.Healthy(ctx, version, since)
}

// rollBack puts the previous binary, which is version old, back in place of
// target, restarts the daemon onto it, and watches it come up the way the new
// one was watched. It runs to the end even if the update was interrupted: an
// interrupted update must not leave a binary in place that never came up.
//
// It always returns an error, because the update failed. The error says
// which of three places the machine was left in: back on the old version and
// seen running it, back on the old binary with a daemon that has not come up,
// or still on the new binary with the old one beside it.
func (i Installer) rollBack(ctx context.Context, previous, old, target string, failure error) error {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), RestartTimeout+i.healthWait()+time.Minute)
	defer cancel()
	restart := i.Service.RestartCommand()

	since := time.Now()
	if err := os.Rename(previous, i.Binary); err != nil {
		return fmt.Errorf("%s did not come up (%v), and putting %s back failed (%v). "+
			"%s is still %s. %s is kept at %s: restore it by hand with `sudo mv %s %s && %s`",
			target, failure, old, err, i.Binary, target, old, previous, previous, i.Binary, restart)
	}
	syncDir(filepath.Dir(i.Binary))
	// The binary in place is the old one again, so nothing is pending.
	clearPending(i.Binary)

	if err := i.restart(ctx); err != nil {
		return fmt.Errorf("%s did not come up (%v). %s is back at %s, but the service did not restart (%v), "+
			"so THE DAEMON IS NOT RUNNING: restart it by hand with `%s`", target, failure, old, i.Binary, err, restart)
	}
	if err := i.healthy(ctx, old, since); err != nil {
		return fmt.Errorf("%s did not come up (%v). %s is back at %s and the service was restarted, "+
			"but RECOVERY IS NOT CONFIRMED: %v. Look at the service, and restart it by hand with `%s`",
			target, failure, old, i.Binary, err, restart)
	}
	return fmt.Errorf("%s did not come up (%v). %s is back at %s and the service is running it again",
		target, failure, old, i.Binary)
}

// resume deals with an update an earlier Install left unfinished: it replaced
// the binary and was gone, with the machine or without it, before it saw the
// daemon come up. The binary in place is then one that never proved itself,
// and this command is running from it.
//
// It finishes that update if the daemon is healthy on the new binary now, and
// otherwise takes it back, exactly as the Install that began it would have.
// It returns nil when there is nothing unfinished or it was finished, the
// rollback's error when it was taken back, and an error that leaves
// everything as it is when the service is not running to be watched.
func (i Installer) resume(ctx context.Context) error {
	record, err := ReadPending(i.Binary)
	switch {
	case errors.Is(err, ErrNoPending):
		return nil
	case errors.Is(err, errNotARecord):
		fmt.Fprintf(i.Out, "note: %s is not the record of an update; removing it\n", PendingPath(i.Binary))
		clearPending(i.Binary)
		return nil
	case err != nil:
		// A file there that this account did not write, or cannot read: it
		// is neither believed nor removed.
		return fmt.Errorf("%s is not a record this update can use (%v). Nothing was changed: look at it, and remove it to go on",
			PendingPath(i.Binary), err)
	case record.To != i.Running:
		// The binary in place is not the one that update put there: it was
		// never swapped in, or someone has put another back since.
		fmt.Fprintf(i.Out, "note: an update from %s to %s was begun at %s and this is %s; forgetting it\n",
			record.From, record.To, record.Started.Format(time.RFC3339), i.Running)
		clearPending(i.Binary)
		return nil
	}

	fmt.Fprintf(i.Out, "an update from %s to %s was begun at %s and never confirmed\n",
		record.From, record.To, record.Started.Format(time.RFC3339))
	if i.Service == nil {
		clearPending(i.Binary)
		fmt.Fprintf(i.Out, "no 6net service is installed here, so there is nothing to confirm: this is %s\n", record.To)
		return nil
	}
	stopped, err := i.Service.Stopped(ctx)
	if err != nil {
		return fmt.Errorf("asking the supervisor about the service: %w", err)
	}
	if stopped {
		// Stopped by a person, or given up on by a supervisor that started
		// the new binary until it would start it no more: which, the
		// supervisor does not say. Nothing is known about the new binary, so
		// the record stays and nothing is called confirmed.
		previous := i.Binary + ".previous"
		return fmt.Errorf("the 6net service is not running, so whether %s works is not known and nothing was changed. "+
			"Start the service with `%s` and run 6net update again, which confirms %s or puts %s back; "+
			"or put %s back by hand with `sudo mv %s %s`",
			record.To, i.Service.RestartCommand(), record.To, record.From, record.From, previous, i.Binary)
	}
	// The update may have gone before it restarted anything. The daemon it
	// found running is then running still, on the old binary, and would
	// never say it runs the new one: restarted once, it is the daemon the
	// update meant to watch.
	since := record.Started
	var failure error
	if record.Instance != "" && i.Service.Instance(ctx) == record.Instance {
		fmt.Fprintf(i.Out, "the daemon that was running %s was never restarted; restarting the service\n", record.From)
		since = time.Now()
		failure = i.restart(ctx)
	}
	if failure == nil {
		fmt.Fprintf(i.Out, "waiting up to %s for the service to show it is running %s and stays up\n", i.healthWait(), record.To)
		failure = i.healthy(ctx, record.To, since)
	}
	if failure == nil {
		clearPending(i.Binary)
		fmt.Fprintf(i.Out, "the service is running %s: that update is confirmed\n", record.To)
		return nil
	}

	// The old binary is run, once, to see that it is the old binary. It is
	// run only if it is in the hands the binary in place is in.
	previous := i.Binary + ".previous"
	err = inSameHands(previous, i.Binary)
	if err == nil {
		err = checkRuns(ctx, previous, record.From)
	}
	if err != nil {
		return fmt.Errorf("%s did not come up (%v), and %s is not there to put back (%v). %s is still %s",
			record.To, failure, previous, err, i.Binary, record.To)
	}
	return i.rollBack(ctx, previous, record.From, record.To, failure)
}

// inSameHands is sameHands for the file at path, which it does not follow if
// it is a symlink.
func inSameHands(path, binary string) error {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	return sameHands(info, binary)
}

// likeTheOld gives the new binary the owner and the mode of the one it
// replaces. Only root can give a file away, and only root's binaries are
// anyone else's to begin with.
func likeTheOld(replacement, old string) error {
	info, err := os.Stat(old)
	if err != nil {
		return err
	}
	if err := os.Chmod(replacement, info.Mode().Perm()); err != nil {
		return err
	}
	owner, ok := info.Sys().(*syscall.Stat_t)
	if !ok || os.Geteuid() != 0 {
		return nil
	}
	return os.Chown(replacement, int(owner.Uid), int(owner.Gid))
}

// MayReplace says whether the account euid may update the binary at path: root
// always, and otherwise only the binary's owner, and only where no service
// would need restarting, because restarting a system service is root's.
func MayReplace(path string, euid int, serviceInstalled bool) error {
	if euid == 0 {
		return nil
	}
	if serviceInstalled {
		return errors.New("updating restarts the 6net service, which needs root: run it with sudo")
	}
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	if owner, ok := info.Sys().(*syscall.Stat_t); !ok || int(owner.Uid) != euid {
		return fmt.Errorf("%s belongs to another account: update it as that account or as root", path)
	}
	return nil
}
