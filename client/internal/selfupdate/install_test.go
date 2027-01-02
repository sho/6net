package selfupdate

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/selfupdate/sitetest"
	"github.com/sho/6net/client/internal/state"
)

// The updater is tested by updating something: a stand-in client built here
// at two versions, a release of it served over TLS and signed with a key made
// for the test, and a stand-in supervisor that kills and starts the stand-in
// daemon. Everything is in the test's temporary directories.

var (
	fakes   sync.Map // build flags -> path
	fakeDir string
)

func TestMain(m *testing.M) {
	dir, err := os.MkdirTemp("", "selfupdate-fakes-*")
	if err != nil {
		panic(err)
	}
	fakeDir = dir
	code := m.Run()
	os.RemoveAll(dir)
	os.Exit(code)
}

// fake builds the stand-in client and returns its bytes. vars are -X settings
// of its main package; platform is "os/arch", empty for this machine's.
func fake(t *testing.T, platform string, vars ...string) []byte {
	t.Helper()
	if platform == "" {
		platform = runtime.GOOS + "/" + runtime.GOARCH
	}
	key := platform + " " + strings.Join(vars, " ")
	if path, ok := fakes.Load(key); ok {
		raw, err := os.ReadFile(path.(string))
		if err != nil {
			t.Fatal(err)
		}
		return raw
	}
	goos, goarch, _ := strings.Cut(platform, "/")
	var flags []string
	for _, v := range vars {
		flags = append(flags, "-X", "main."+v)
	}
	out := filepath.Join(fakeDir, sum([]byte(key))[:24])
	cmd := exec.Command("go", "build", "-ldflags", strings.Join(flags, " "), "-o", out, "./testdata/fakeclient")
	cmd.Env = append(os.Environ(), "GOOS="+goos, "GOARCH="+goarch, "CGO_ENABLED=0")
	if msg, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("building the stand-in client: %v\n%s", err, msg)
	}
	fakes.Store(key, out)
	raw, err := os.ReadFile(out)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func tarball(t *testing.T, entries map[string][]byte) []byte {
	t.Helper()
	var out bytes.Buffer
	zipped := gzip.NewWriter(&out)
	archive := tar.NewWriter(zipped)
	names := make([]string, 0, len(entries))
	for name := range entries {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		if err := archive.WriteHeader(&tar.Header{Name: name, Mode: 0o755, Size: int64(len(entries[name])), Typeflag: tar.TypeReg}); err != nil {
			t.Fatal(err)
		}
		archive.Write(entries[name])
	}
	archive.Close()
	zipped.Close()
	return out.Bytes()
}

func sum(raw []byte) string {
	digest := sha256.Sum256(raw)
	return hex.EncodeToString(digest[:])
}

// published is one release on a server: what is served, and what was asked.
type published struct {
	site     *sitetest.Site
	asked    atomic.Int32
	manifest string
	// Each may be changed after publishing, to serve something the signed
	// manifest does not describe.
	archive   []byte
	signature []byte
}

func (p *published) url() string { return p.site.URL + "/manifest.json" }

// written is a manifest as client/release/package.sh writes one.
func written(t *testing.T, manifest Manifest) string {
	t.Helper()
	archives := map[string]map[string]string{}
	for platform, archive := range manifest.Archives {
		archives[platform] = map[string]string{"url": archive.URL, "sha256": archive.SHA256}
	}
	raw, err := json.Marshal(map[string]any{
		"product": manifest.Product, "latest_version": manifest.LatestVersion,
		"checksums": manifest.Checksums, "archives": archives,
	})
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}

// publish serves a release of binary at version for this machine's platform,
// signed by private. alter, when not nil, changes the manifest before it is
// signed.
func publish(t *testing.T, private ed25519.PrivateKey, version string, binary []byte, alter func(*Manifest)) *published {
	t.Helper()
	release := &published{}
	release.site = sitetest.Named(t, "releases.test", true, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		release.asked.Add(1)
		switch r.URL.Path {
		case "/manifest.json":
			w.Write([]byte(release.manifest))
		case "/manifest.json.sig":
			w.Write(release.signature)
		case "/6net.tar.gz":
			w.Write(release.archive)
		default:
			http.NotFound(w, r)
		}
	}))

	release.archive = tarball(t, map[string][]byte{"6net": binary, "LICENSE": []byte("MIT\n")})
	platform := runtime.GOOS + "/" + runtime.GOARCH
	manifest := Manifest{
		Product:       Product,
		LatestVersion: version,
		Checksums:     map[string]string{platform: sum(binary)},
		Archives:      map[string]Archive{platform: {URL: release.site.URL + "/6net.tar.gz", SHA256: sum(release.archive)}},
	}
	if alter != nil {
		alter(&manifest)
	}
	release.manifest = written(t, manifest)
	release.signature = sign(private, release.manifest)
	return release
}

// supervisor stands in for systemd or launchd: it runs the binary at a path
// as a daemon, starts it again whenever it dies, as a unit with
// Restart=on-failure is, and restarts it when told.
type supervisor struct {
	t      *testing.T
	binary string
	store  *state.Store

	mu       sync.Mutex
	daemon   *exec.Cmd // the process that is up, and nil between two
	halted   bool      // the test is over: start nothing more
	watching sync.WaitGroup

	restarts int
	// failFrom makes the restart with that number, and every later one, fail.
	failFrom int
	// whenWaiting runs once the updater starts waiting for the new daemon.
	whenWaiting func()
	// held is a daemon that is not started again when it dies, until it is
	// restarted (holdStarts).
	held bool
	// stopped is a service a person stopped: nothing runs and nothing is
	// started.
	stopped bool
}

// sustain is how long the stand-in daemon, which writes its status every 50
// milliseconds, has to stay up to be called healthy.
const sustain = 300 * time.Millisecond

func (s *supervisor) Stopped(context.Context) (bool, error) { return s.stopped, nil }

func (s *supervisor) Instance(ctx context.Context) string {
	name, _ := s.instance(ctx)
	return name
}

func (s *supervisor) Restart(context.Context) error {
	s.restarts++
	if s.failFrom > 0 && s.restarts >= s.failFrom {
		return errors.New("the supervisor refused")
	}
	s.kill()
	s.mu.Lock()
	s.held = false
	s.mu.Unlock()
	return s.start()
}

// holdStarts leaves a daemon that dies down until the updater restarts the
// service. A test whose daemon dies while the updater unpacks a release needs
// it.
//
// systemd and launchd start the daemon from a process of their own. This
// stand-in starts it from the updater's, and a process that is started while
// the updater has the new binary open for writing has it open too, until it
// runs its own program: the updater then finds the binary busy ("text file
// busy") when it runs it to ask its version. No start is under way once this
// returns.
func (s *supervisor) holdStarts() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.held = true
}

// start runs the daemon and, when it dies without having been killed, runs
// it again.
func (s *supervisor) start() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.halted || s.held || s.daemon != nil {
		// Over, held, or already up: a restart got there before the
		// supervisor's own.
		return nil
	}
	daemon := exec.Command(s.binary, "serve", s.store.Dir)
	if err := daemon.Start(); err != nil {
		return err
	}
	s.daemon = daemon
	s.watching.Add(1)
	go func() {
		defer s.watching.Done()
		daemon.Wait()
		s.mu.Lock()
		died := s.daemon == daemon
		if died {
			s.daemon = nil
		}
		s.mu.Unlock()
		if died {
			time.Sleep(50 * time.Millisecond)
			s.start()
		}
	}()
	return nil
}

// kill stops the daemon that is up, so that nothing starts it again.
func (s *supervisor) kill() {
	s.mu.Lock()
	daemon := s.daemon
	s.daemon = nil
	s.mu.Unlock()
	if daemon != nil {
		daemon.Process.Kill()
	}
}

func (s *supervisor) stop() {
	s.mu.Lock()
	s.halted = true
	s.mu.Unlock()
	s.kill()
	s.watching.Wait()
}

// instance is the supervisor's word on the daemon: whether a process is up,
// and which.
func (s *supervisor) instance(context.Context) (string, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.daemon == nil {
		return "", false
	}
	return strconv.Itoa(s.daemon.Process.Pid), true
}

func (s *supervisor) Healthy(ctx context.Context, version string, since time.Time) error {
	if s.whenWaiting != nil {
		s.whenWaiting()
		s.whenWaiting = nil
	}
	return AwaitHealthy(ctx, Watch{Store: s.store, Instance: s.instance, Sustain: sustain}, version, since)
}

func (s *supervisor) RestartCommand() string { return "sudo restart-the-service" }

// running says which version the daemon is writing status as, right now.
func (s *supervisor) running() string {
	s.t.Helper()
	asked := time.Now()
	deadline := asked.Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if last, err := s.store.LoadStatus(); err == nil && last.WrittenAt.After(asked) {
			return last.Connector
		}
		time.Sleep(20 * time.Millisecond)
	}
	return "nothing"
}

// started is every version a daemon was started as, in order.
func (s *supervisor) started() []string {
	s.t.Helper()
	raw, err := os.ReadFile(filepath.Join(s.store.Dir, "starts"))
	if err != nil {
		s.t.Fatal(err)
	}
	return strings.Fields(string(raw))
}

// machine is a directory holding an installed client at 0.3.4, a daemon
// running it, and an Installer pointed at release.
type machine struct {
	*supervisor
	installer Installer
	dir       string
	old       []byte
	out       *bytes.Buffer
}

func install(t *testing.T, public ed25519.PublicKey, release *published) *machine {
	t.Helper()
	return installed(t, public, release, fake(t, "", "Version=0.3.4"))
}

// installed is install, with old as the client that is installed at 0.3.4.
func installed(t *testing.T, public ed25519.PublicKey, release *published, old []byte) *machine {
	t.Helper()
	dir := t.TempDir()
	binary := filepath.Join(dir, "6net")
	if err := os.WriteFile(binary, old, 0o755); err != nil {
		t.Fatal(err)
	}
	s := &supervisor{t: t, binary: binary, store: &state.Store{Dir: t.TempDir()}}
	t.Cleanup(s.stop)
	if err := s.start(); err != nil {
		t.Fatal(err)
	}
	if got := s.running(); got != "0.3.4" {
		t.Fatalf("the stand-in daemon runs %s before anything was updated", got)
	}
	out := &bytes.Buffer{}
	return &machine{
		supervisor: s, dir: dir, old: old, out: out,
		installer: Installer{
			Checker: Checker{Verify: Pinned(public), HTTP: release.site.Client()},
			Binary:  binary, Running: "0.3.4", GOOS: runtime.GOOS, GOARCH: runtime.GOARCH,
			Service: s, HealthWait: 2 * time.Second, Out: out,
		},
	}
}

// files is what the binary's directory holds, the update lock aside: that is
// left there by every update that got as far as taking it.
func (m *machine) files() string {
	m.t.Helper()
	entries, err := os.ReadDir(m.dir)
	if err != nil {
		m.t.Fatal(err)
	}
	names := make([]string, 0, len(entries))
	for _, entry := range entries {
		if entry.Name() != lockName {
			names = append(names, entry.Name())
		}
	}
	return strings.Join(names, " ")
}

func (m *machine) says(path string) string {
	m.t.Helper()
	out, err := exec.Command(path, "version").Output()
	if err != nil {
		m.t.Fatalf("%s version: %v", path, err)
	}
	return strings.TrimSpace(string(out))
}

// untouched fails unless the machine is exactly as install left it.
func (m *machine) untouched() {
	m.t.Helper()
	now, err := os.ReadFile(m.binary)
	if err != nil {
		m.t.Fatal(err)
	}
	if !bytes.Equal(now, m.old) {
		m.t.Error("the installed binary was changed")
	}
	if got := m.files(); got != "6net" {
		m.t.Errorf("the binary's directory holds %q, want only the binary", got)
	}
	if m.restarts != 0 {
		m.t.Errorf("the service was restarted %d time(s)", m.restarts)
	}
}

func TestInstallReplacesTheBinaryAndTheDaemonComesUpOnIt(t *testing.T) {
	public, private := newKey(t)
	release := publish(t, private, "0.4.0", fake(t, "", "Version=0.4.0"), nil)
	m := install(t, public, release)

	// What an update that was killed mid-way leaves behind, and an older
	// kept binary: neither survives the next update.
	for _, stale := range []string{".6net-update-1234.tar.gz", ".6net-update-5678.new", "6net.previous"} {
		if err := os.WriteFile(filepath.Join(m.dir, stale), []byte("stale"), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	// While the new daemon is being watched, the update is on record beside
	// the binary: a machine that went down now would come back knowing.
	var during Pending
	var duringErr error
	m.whenWaiting = func() { during, duringErr = ReadPending(m.binary) }

	if err := m.installer.Install(t.Context(), release.url()); err != nil {
		t.Fatalf("Install: %v\n%s", err, m.out)
	}
	if duringErr != nil || during.From != "0.3.4" || during.To != "0.4.0" || time.Since(during.Started) > time.Minute {
		t.Errorf("the record during the wait was %+v, %v", during, duringErr)
	}
	if _, err := ReadPending(m.binary); !errors.Is(err, ErrNoPending) {
		t.Errorf("a confirmed update is still on record: %v", err)
	}

	if got := m.says(m.binary); !strings.HasPrefix(got, "6net 0.4.0 ") {
		t.Errorf("the installed binary says %q", got)
	}
	if got := m.says(m.binary + ".previous"); !strings.HasPrefix(got, "6net 0.3.4 ") {
		t.Errorf("the kept binary says %q", got)
	}
	if got := m.running(); got != "0.4.0" {
		t.Errorf("the daemon runs %s", got)
	}
	if m.restarts != 1 {
		t.Errorf("the service was restarted %d times, want once", m.restarts)
	}
	if got := m.files(); got != "6net 6net.previous" {
		t.Errorf("the binary's directory holds %q", got)
	}
	info, err := os.Stat(m.binary)
	if err != nil || info.Mode().Perm() != 0o755 {
		t.Errorf("the installed binary's mode is %v (%v)", info.Mode(), err)
	}
	for _, want := range []string{"is signed by a release key", "replaced " + m.binary + " with 0.4.0", "the service is running 0.4.0"} {
		if !strings.Contains(m.out.String(), want) {
			t.Errorf("it did not say %q:\n%s", want, m.out)
		}
	}

	// Asked again, there is nothing to do and nothing is touched.
	m.out.Reset()
	m.installer.Running = "0.4.0"
	if err := m.installer.Install(t.Context(), release.url()); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(m.out.String(), "nothing to install") || m.restarts != 1 {
		t.Errorf("a second update did something: %d restarts\n%s", m.restarts, m.out)
	}
}

// A release whose daemon never comes up is taken back out: the old binary is
// in place again, running again, and the command fails saying so.
func TestInstallPutsTheOldBinaryBackWhenTheNewDaemonDoesNotComeUp(t *testing.T) {
	public, private := newKey(t)
	release := publish(t, private, "0.4.0", fake(t, "", "Version=0.4.0", "Broken=yes"), nil)
	m := install(t, public, release)

	err := m.installer.Install(t.Context(), release.url())
	if err == nil {
		t.Fatalf("a release that does not start was installed:\n%s", m.out)
	}
	for _, want := range []string{"0.4.0 did not come up", "0.3.4 is back at " + m.binary, "the service is running it again"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("the error does not say %q: %v", want, err)
		}
	}
	if _, err := ReadPending(m.binary); !errors.Is(err, ErrNoPending) {
		t.Errorf("an update that was taken back is still on record: %v", err)
	}
	now, readErr := os.ReadFile(m.binary)
	if readErr != nil || !bytes.Equal(now, m.old) {
		t.Errorf("the binary in place is not the old one (%v)", readErr)
	}
	if got := m.files(); got != "6net" {
		t.Errorf("the binary's directory holds %q, want only the binary", got)
	}
	if got := m.running(); got != "0.3.4" {
		t.Errorf("the daemon runs %s after the rollback", got)
	}
	if m.restarts != 2 {
		t.Errorf("the service was restarted %d times, want twice: onto the new binary and back", m.restarts)
	}
}

// Interrupting the wait is not a way to keep a release that never came up.
func TestAnInterruptedUpdateStillRollsBack(t *testing.T) {
	public, private := newKey(t)
	release := publish(t, private, "0.4.0", fake(t, "", "Version=0.4.0", "Broken=yes"), nil)
	m := install(t, public, release)
	m.installer.HealthWait = time.Minute
	ctx, interrupt := context.WithCancel(t.Context())
	m.whenWaiting = interrupt

	err := m.installer.Install(ctx, release.url())
	if err == nil || !strings.Contains(err.Error(), "0.3.4 is back at") {
		t.Fatalf("Install: %v", err)
	}
	if got := m.running(); got != "0.3.4" {
		t.Errorf("the daemon runs %s after the rollback", got)
	}
}

// When the rollback itself fails, the person is told where the old binary is
// and exactly what to type.
func TestAFailedRollbackSaysHowToRestoreByHand(t *testing.T) {
	public, private := newKey(t)
	release := publish(t, private, "0.4.0", fake(t, "", "Version=0.4.0", "Broken=yes"), nil)

	t.Run("the service will not restart onto the old binary", func(t *testing.T) {
		m := install(t, public, release)
		m.failFrom = 2
		err := m.installer.Install(t.Context(), release.url())
		if err == nil {
			t.Fatal("no error")
		}
		for _, want := range []string{"0.3.4 is back at " + m.binary, "the service did not restart", "THE DAEMON IS NOT RUNNING", "`sudo restart-the-service`"} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("the error does not say %q: %v", want, err)
			}
		}
		now, _ := os.ReadFile(m.binary)
		if !bytes.Equal(now, m.old) {
			t.Error("the binary in place is not the old one")
		}
	})

	t.Run("the old binary cannot be put back", func(t *testing.T) {
		if os.Geteuid() == 0 {
			t.Skip("root renames in a directory nobody may write")
		}
		m := install(t, public, release)
		// The directory stops accepting changes once the new binary is in.
		m.whenWaiting = func() { os.Chmod(m.dir, 0o555) }
		t.Cleanup(func() { os.Chmod(m.dir, 0o755) })

		err := m.installer.Install(t.Context(), release.url())
		if err == nil {
			t.Fatal("no error")
		}
		previous := m.binary + ".previous"
		for _, want := range []string{
			"putting 0.3.4 back failed",
			m.binary + " is still 0.4.0",
			"0.3.4 is kept at " + previous,
			"`sudo mv " + previous + " " + m.binary + " && sudo restart-the-service`",
		} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("the error does not say %q: %v", want, err)
			}
		}
		if got := m.says(previous); !strings.HasPrefix(got, "6net 0.3.4 ") {
			t.Errorf("the kept binary says %q", got)
		}
		// The new binary is still in place, so the update is still on record.
		if record, err := ReadPending(m.binary); err != nil || record.To != "0.4.0" {
			t.Errorf("the record is %+v, %v", record, err)
		}
	})

	// The old binary is back and the supervisor took the restart, and the
	// daemon still is not up. That is not a recovery, and is not called one.
	t.Run("the old daemon does not come back up", func(t *testing.T) {
		m := installed(t, public, release, fake(t, "", "Version=0.3.4", "Dies=yes"))
		m.holdStarts()
		err := m.installer.Install(t.Context(), release.url())
		if err == nil {
			t.Fatal("no error")
		}
		for _, want := range []string{
			"0.4.0 did not come up", "0.3.4 is back at " + m.binary, "RECOVERY IS NOT CONFIRMED",
			"the daemon said it was running 0.3.4", "`sudo restart-the-service`",
		} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("the error does not say %q: %v", want, err)
			}
		}
		if strings.Contains(err.Error(), "running it again") {
			t.Errorf("a daemon that crashes was reported recovered: %v", err)
		}
		now, _ := os.ReadFile(m.binary)
		if !bytes.Equal(now, m.old) {
			t.Error("the binary in place is not the old one")
		}
	})
}

// The test the review asked for. A release that joins, writes its status and
// then crashes, over and over under a supervisor that keeps starting it, has
// said "I am running 0.4.0" as often as it was started. One such line used to
// end the wait and call the update a success. Now the update fails, the old
// binary is put back, and the old daemon is watched until it has stayed up.
func TestACrashLoopIsNotAnUpdateAndThePreviousDaemonIsSeenToRecover(t *testing.T) {
	public, private := newKey(t)
	release := publish(t, private, "0.4.0", fake(t, "", "Version=0.4.0", "Dies=yes"), nil)
	m := install(t, public, release)

	began := time.Now()
	err := m.installer.Install(t.Context(), release.url())
	if err == nil {
		t.Fatalf("a release that crashes after its first status was installed:\n%s", m.out)
	}

	// It did say so, validly, and more than once: this is the crash loop.
	crashes := 0
	for _, version := range m.started() {
		if version == "0.4.0" {
			crashes++
		}
	}
	if crashes < 2 {
		t.Fatalf("the new daemon was started %d time(s); this was no crash loop", crashes)
	}
	for _, want := range []string{
		"0.4.0 did not come up", "the daemon said it was running 0.4.0",
		"0.3.4 is back at " + m.binary, "the service is running it again",
	} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("the error does not say %q: %v", want, err)
		}
	}
	if time.Since(began) < m.installer.HealthWait {
		t.Errorf("the update gave up after %s, before the %s the new daemon had", time.Since(began), m.installer.HealthWait)
	}

	// The recovery is what the error says it is.
	now, readErr := os.ReadFile(m.binary)
	if readErr != nil || !bytes.Equal(now, m.old) {
		t.Errorf("the binary in place is not the old one (%v)", readErr)
	}
	if got := m.files(); got != "6net" {
		t.Errorf("the binary's directory holds %q, want only the binary", got)
	}
	if m.restarts != 2 {
		t.Errorf("the service was restarted %d times, want twice: onto the new binary and back", m.restarts)
	}
	first, up := m.instance(t.Context())
	if !up || m.running() != "0.3.4" {
		t.Fatalf("the daemon is up: %v, running %s", up, m.running())
	}
	time.Sleep(2 * sustain)
	if again, up := m.instance(t.Context()); !up || again != first || m.running() != "0.3.4" {
		t.Errorf("the old daemon did not stay up: process %s then %s, up %v", first, again, up)
	}
	started := m.started()
	if last := started[len(started)-1]; last != "0.3.4" {
		t.Errorf("the last daemon started was %s", last)
	}
}

// A status file that an install wrote is no daemon's: the wait goes on as if there
// were none, and the daemon's own ends it.
func TestAwaitHealthyTakesNoInstallsFileForADaemons(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	dir, err := os.Open(store.Dir)
	if err != nil {
		t.Fatal(err)
	}
	defer dir.Close()
	watch := Watch{Store: store, Instance: func(context.Context) (string, bool) { return "1", true }, Sustain: time.Nanosecond}
	said := func() string {
		ctx, cancel := context.WithTimeout(t.Context(), 1200*time.Millisecond)
		defer cancel()
		return fmt.Sprint(AwaitHealthy(ctx, watch, "0.4.0", time.Time{}))
	}
	without := said()
	if err := state.Opened(dir, store.Dir).UpdateAnew(state.UpdateStatus{ManifestURL: "https://releases.example/manifest.json"}); err != nil {
		t.Fatal(err)
	}
	if with := said(); with != without || !strings.Contains(with, "the daemon wrote no status to say it is running 0.4.0") {
		t.Errorf("with an install's file it says %q, and with none %q", with, without)
	}
}

// One status is a daemon that got as far as writing one. What ends the wait
// is a second, later, from the same process.
func TestAwaitHealthyWantsTheSameDaemonToStayUp(t *testing.T) {
	write := func(store *state.Store, version string) {
		if err := store.SaveStatus(state.Status{WrittenAt: time.Now(), Revision: 1, Connector: version, PeerPaths: []state.PeerPath{}}); err != nil {
			t.Error(err)
		}
	}
	// daemon is what a watch sees: the process the supervisor names, whether
	// it is up, and the directory it writes its status to. Each test case
	// says what it does on every beat, 50 milliseconds apart.
	type daemon struct {
		pid   atomic.Int64
		up    atomic.Bool
		store *state.Store
	}
	watch := func(d *daemon) Watch {
		return Watch{Store: d.store, Sustain: sustain, Instance: func(context.Context) (string, bool) {
			return strconv.FormatInt(d.pid.Load(), 10), d.up.Load()
		}}
	}
	run := func(t *testing.T, each func(d *daemon, beat int)) error {
		d := &daemon{store: &state.Store{Dir: t.TempDir()}}
		d.pid.Store(100)
		d.up.Store(true)
		ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
		stopped := make(chan struct{})
		go func() {
			defer close(stopped)
			for beat := 0; ctx.Err() == nil; beat++ {
				each(d, beat)
				time.Sleep(50 * time.Millisecond)
			}
		}()
		// The daemon is gone before the directory it writes to is.
		defer func() { cancel(); <-stopped }()
		return AwaitHealthy(ctx, watch(d), "0.4.0", time.Now().Add(-time.Second))
	}

	if err := run(t, func(d *daemon, _ int) { write(d.store, "0.4.0") }); err != nil {
		t.Errorf("a daemon that stays up: %v", err)
	}
	// A daemon whose device has no place in any organization runs the new
	// binary and stays up, and writes that it waits as often as one with a
	// place writes its status. The update is not what took the place away,
	// and is not rolled back for it.
	waits := func(d *daemon, _ int) {
		if err := d.store.SaveStatus(state.Status{WrittenAt: time.Now(), Revision: 1, Connector: "0.4.0", State: state.StateNoPlace}); err != nil {
			t.Error(err)
		}
	}
	if err := run(t, waits); err != nil {
		t.Errorf("a daemon that waits for a place: %v", err)
	}
	// So does one that waits for the network to name its gateway, or that will
	// not trust the one named.
	for _, reason := range []string{"", state.GatewayUntrustedCertificate} {
		unconfirmed := func(d *daemon, _ int) {
			if err := d.store.SaveStatus(state.Status{WrittenAt: time.Now(), Revision: state.NoRevision, Connector: "0.4.0", State: state.StateGatewayUnconfirmed, GatewayReason: reason}); err != nil {
				t.Error(err)
			}
		}
		if err := run(t, unconfirmed); err != nil {
			t.Errorf("a daemon whose gateway is not confirmed (%q): %v", reason, err)
		}
	}
	// A device that was revoked has no daemon that goes on: the mark is the
	// last thing one wrote before it ended.
	revoked := func(d *daemon, _ int) {
		if err := d.store.SaveStatus(state.Status{WrittenAt: time.Now(), Revision: 1, Connector: "0.4.0", State: state.StateRevoked}); err != nil {
			t.Error(err)
		}
	}
	if err := run(t, revoked); err == nil || !strings.Contains(err.Error(), "revoked") {
		t.Errorf("a device that was revoked: %v, want an error that says so", err)
	}
	// A daemon that came up on the new binary and ended says so as it ends,
	// and that is not a daemon saying it runs: however many times it is
	// written, by whatever the supervisor still calls one process, it never
	// ends the wait, and the error gives the code to look for in the log.
	word := func(d *daemon, code int) {
		if err := d.store.SaveStatus(state.Status{WrittenAt: time.Now(), Revision: 1, Connector: "0.4.0", PeerPaths: []state.PeerPath{},
			Stopped: &state.Stopped{At: time.Now(), Reason: state.StoppedFailed, ExitCode: code}}); err != nil {
			t.Error(err)
		}
	}
	if err := run(t, func(d *daemon, _ int) { word(d, 75) }); err == nil || !strings.Contains(err.Error(), "the daemon says it stopped (exit code 75)") {
		t.Errorf("a daemon that only ever says it stopped: %v, want an error that says so", err)
	}
	// The word alone, with no status under it, names the version of the
	// daemon that wrote it and nothing else. Where the daemon before ran
	// that version too, and had written no status, this is what its stop
	// leaves, so it is not said to be this daemon's: the error is the one
	// for a daemon that has written nothing, and gives the word after it.
	alone := func(d *daemon, _ int) {
		if err := d.store.SaveStatus(state.Status{Revision: state.NoRevision, Connector: "0.4.0",
			Stopped: &state.Stopped{At: time.Now(), Reason: state.StoppedFailed, ExitCode: 2}}); err != nil {
			t.Error(err)
		}
	}
	if err := run(t, alone); err == nil || strings.Contains(err.Error(), "the daemon says it stopped") ||
		!strings.Contains(err.Error(), "has written no status since it was restarted to say it is running 0.4.0. The status file holds a daemon's word that it stopped (exit code 2), which may be the word of the daemon before this one") {
		t.Errorf("a word with no status under it: %v, want the error for no status, and the word after it", err)
	}
	// One that said it was running and then ended is told apart from one
	// that never said it ran, and its code is given too. The daemon here
	// ends the moment the watch has seen its status.
	{
		store := &state.Store{Dir: t.TempDir()}
		write(store, "0.4.0")
		ended := false
		ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
		err := AwaitHealthy(ctx, Watch{Store: store, Sustain: sustain, Instance: func(context.Context) (string, bool) {
			if !ended {
				ended = true
				word(&daemon{store: store}, 5)
			}
			return "100", true
		}}, "0.4.0", time.Now().Add(-time.Second))
		cancel()
		if err == nil || !strings.Contains(err.Error(), "said it was running 0.4.0, and then that it stopped (exit code 5)") {
			t.Errorf("a status and then a last word: %v, want an error that says both", err)
		}
	}
	// A word from before the restart is the daemon before's, and says
	// nothing of this one.
	if err := run(t, func(d *daemon, beat int) {
		if beat == 0 {
			if err := d.store.SaveStatus(state.Status{WrittenAt: time.Now().Add(-time.Minute), Revision: 1, Connector: "0.4.0",
				Stopped: &state.Stopped{At: time.Now().Add(-time.Minute), Reason: state.StoppedAsked}}); err != nil {
				t.Error(err)
			}
		}
	}); err == nil || !strings.Contains(err.Error(), "has written no status since it was restarted") || strings.Contains(err.Error(), "word") {
		t.Errorf("the word of the daemon before, and nothing since: %v", err)
	}
	// The order an update makes: since is taken, and then the restart stops
	// the daemon before, which writes its word as it ends. That word is
	// dated after since, on a snapshot from before it. With a daemon that
	// then writes nothing, the word is not said to be this daemon's: the
	// error is what it is with no word at all, with the word given after
	// it as one that may be the daemon before's. So it is whether the
	// daemon before ran another version, or, as after a roll-back onto a
	// release whose snapshot is still there, the one that is wanted.
	for name, tc := range map[string]struct {
		connector string
		written   time.Duration
		want      string
	}{
		"the daemon before ran another version":                                {"0.3.4", -time.Minute, "has written no status since it was restarted to say it is running 0.4.0"},
		"the daemon before ran the version that is wanted":                     {"0.4.0", -time.Minute, "has written no status since it was restarted to say it is running 0.4.0"},
		"the daemon before, of another version, wrote once more as it stopped": {"0.3.4", 0, "the daemon says it is running 0.3.4, not 0.4.0"},
	} {
		err := run(t, func(d *daemon, beat int) {
			if beat == 0 {
				if err := d.store.SaveStatus(state.Status{WrittenAt: time.Now().Add(tc.written), Revision: 1, Connector: tc.connector, PeerPaths: []state.PeerPath{},
					Stopped: &state.Stopped{At: time.Now(), Reason: state.StoppedAsked}}); err != nil {
					t.Error(err)
				}
			}
		})
		if err == nil || strings.Contains(err.Error(), "the daemon says it stopped") || strings.Contains(err.Error(), "and then that it stopped") ||
			!strings.Contains(err.Error(), tc.want+". The status file holds a daemon's word that it stopped (exit code 0), which may be the word of the daemon before this one") {
			t.Errorf("%s, and this one wrote nothing: %v\nwant %q, and the word after it as one that may be the daemon before's", name, err, tc.want)
		}
	}
	// The word of the daemon before, where the release being installed is
	// the one that was running, does not spoil a daemon that then stays up.
	if err := run(t, func(d *daemon, beat int) {
		if beat == 0 {
			word(d, 0)
			return
		}
		write(d.store, "0.4.0")
	}); err != nil {
		t.Errorf("a last word and then a daemon that stays up: %v", err)
	}
	for name, tc := range map[string]struct {
		each func(d *daemon, beat int)
		want string
	}{
		"a new process every time": {
			func(d *daemon, beat int) { d.pid.Store(int64(100 + beat)); write(d.store, "0.4.0") },
			"did not stay up: it was started again",
		},
		"one status and then nothing": {
			func(d *daemon, beat int) {
				if beat == 0 {
					write(d.store, "0.4.0")
				}
			},
			"once, and not again",
		},
		"a status, and no process": {
			func(d *daemon, _ int) { d.up.Store(false); write(d.store, "0.4.0") },
			"the supervisor says it is not running",
		},
		"the old version still": {
			func(d *daemon, _ int) { write(d.store, "0.3.4") },
			"it is running 0.3.4, not 0.4.0",
		},
		"no status at all": {func(*daemon, int) {}, "wrote no status"},
	} {
		if err := run(t, tc.each); err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: %v, want an error saying %q", name, err, tc.want)
		}
	}
}

// The twenty seconds are this process's, not the status file's. A status
// written a second after the restart and another, 1.2 seconds later, that
// says it was written 24 seconds after the first used to end the wait in a
// second and a half: the file's writer, or a clock stepped forward, had said
// the time had passed.
func TestAwaitHealthyCountsTheTimeOnItsOwnClock(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	write := func(at time.Time) {
		if err := store.SaveStatus(state.Status{WrittenAt: at, Revision: 1, Connector: "0.4.0", PeerPaths: []state.PeerPath{}}); err != nil {
			t.Error(err)
		}
	}
	since := time.Now()
	write(since.Add(time.Second))
	later := time.AfterFunc(1200*time.Millisecond, func() { write(since.Add(25 * time.Second)) })
	defer later.Stop()

	same := func(context.Context) (string, bool) { return "one-process", true }
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
	defer cancel()
	began := time.Now()
	err := AwaitHealthy(ctx, Watch{Store: store, Instance: same}, "0.4.0", since)
	if err == nil {
		t.Fatalf("the wait ended after %s on the file's word that %s had passed", time.Since(began), DefaultSustain)
	}
	if !strings.Contains(err.Error(), "it was not watched that long") {
		t.Errorf("the error is %v", err)
	}

	// And with the time really passed, here a shorter one, the same two
	// writes are a daemon that stayed up.
	since = time.Now()
	write(since.Add(time.Second))
	later = time.AfterFunc(1200*time.Millisecond, func() { write(since.Add(25 * time.Second)) })
	defer later.Stop()
	ctx, cancel = context.WithTimeout(t.Context(), 4*time.Second)
	defer cancel()
	if err := AwaitHealthy(ctx, Watch{Store: store, Instance: same, Sustain: time.Second}, "0.4.0", since); err != nil {
		t.Errorf("a second really passed, and: %v", err)
	}
}

// A machine that goes down between the swap and the daemon coming up comes
// back with the new binary in place, the old one beside it, and the record.
// The next update finishes that one or takes it back before anything else.
func TestAnUpdateTheMachineWentDownUnderIsFinishedOrTakenBack(t *testing.T) {
	public, private := newKey(t)
	good := fake(t, "", "Version=0.4.0")

	// swapped leaves m as an update to candidate left it the moment after
	// the swap: the old binary kept, the record written with the daemon that
	// was running, the new binary in place, and that daemon running still.
	swapped := func(t *testing.T, m *machine, candidate []byte) {
		t.Helper()
		previous, err := keepPrevious(m.binary)
		if err != nil || previous != m.binary+".previous" {
			t.Fatal(err)
		}
		record := Pending{From: "0.3.4", To: "0.4.0", Started: time.Now().UTC(), Instance: m.Instance(t.Context())}
		if record.Instance == "" {
			t.Fatal("no daemon is running")
		}
		if err := writePending(m.binary, record); err != nil {
			t.Fatal(err)
		}
		next := m.binary + ".next"
		if err := os.WriteFile(next, candidate, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(next, m.binary); err != nil {
			t.Fatal(err)
		}
		// The command is now the new binary's.
		m.installer.Running = "0.4.0"
	}
	// interrupted leaves m as an update to candidate left it when the machine
	// went down, and has the supervisor start the daemon as a boot would.
	interrupted := func(t *testing.T, m *machine, candidate []byte) {
		t.Helper()
		swapped(t, m, candidate)
		m.kill()
		if err := m.start(); err != nil {
			t.Fatal(err)
		}
	}

	t.Run("the new daemon is healthy: the update is confirmed", func(t *testing.T) {
		release := publish(t, private, "0.4.0", good, nil)
		m := install(t, public, release)
		interrupted(t, m, good)

		if err := m.installer.Install(t.Context(), release.url()); err != nil {
			t.Fatalf("Install: %v\n%s", err, m.out)
		}
		for _, want := range []string{"an update from 0.3.4 to 0.4.0 was begun", "that update is confirmed", "nothing to install"} {
			if !strings.Contains(m.out.String(), want) {
				t.Errorf("it did not say %q:\n%s", want, m.out)
			}
		}
		if _, err := ReadPending(m.binary); !errors.Is(err, ErrNoPending) {
			t.Errorf("the record is still there: %v", err)
		}
		if got := m.says(m.binary); !strings.HasPrefix(got, "6net 0.4.0 ") || m.restarts != 0 {
			t.Errorf("the binary says %q after %d restart(s)", got, m.restarts)
		}
	})

	t.Run("the new daemon never came up: the old one is put back", func(t *testing.T) {
		release := publish(t, private, "0.4.0", good, nil)
		m := install(t, public, release)
		interrupted(t, m, fake(t, "", "Version=0.4.0", "Dies=yes"))

		err := m.installer.Install(t.Context(), release.url())
		if err == nil {
			t.Fatalf("no error:\n%s", m.out)
		}
		for _, want := range []string{"0.4.0 did not come up", "0.3.4 is back at " + m.binary, "the service is running it again"} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("the error does not say %q: %v", want, err)
			}
		}
		now, _ := os.ReadFile(m.binary)
		if !bytes.Equal(now, m.old) || m.running() != "0.3.4" {
			t.Errorf("the old binary is not back and running: the daemon runs %s", m.running())
		}
		if _, err := ReadPending(m.binary); !errors.Is(err, ErrNoPending) {
			t.Errorf("the record is still there: %v", err)
		}
		if got := m.files(); got != "6net" {
			t.Errorf("the binary's directory holds %q", got)
		}
		if release.asked.Load() != 0 {
			t.Errorf("the release server was asked %d time(s) before the unfinished update was dealt with", release.asked.Load())
		}
	})

	t.Run("the new daemon never came up and there is nothing to put back", func(t *testing.T) {
		release := publish(t, private, "0.4.0", good, nil)
		m := install(t, public, release)
		interrupted(t, m, fake(t, "", "Version=0.4.0", "Broken=yes"))
		os.Remove(m.binary + ".previous")

		err := m.installer.Install(t.Context(), release.url())
		if err == nil || !strings.Contains(err.Error(), "is not there to put back") || !strings.Contains(err.Error(), m.binary+" is still 0.4.0") {
			t.Fatalf("Install: %v", err)
		}
		if record, err := ReadPending(m.binary); err != nil || record.To != "0.4.0" {
			t.Errorf("the record is %+v, %v", record, err)
		}
	})

	// The update went after the swap and before it restarted anything, so
	// the daemon is the one it found, still running the old version. Left
	// alone it would never say it runs the new one, and a good release would
	// be taken back after two minutes. It is restarted, once.
	t.Run("the daemon was never restarted: it is, and the update is confirmed", func(t *testing.T) {
		release := publish(t, private, "0.4.0", good, nil)
		m := install(t, public, release)
		swapped(t, m, good)
		if got := m.running(); got != "0.3.4" {
			t.Fatalf("the daemon runs %s before anything restarted it", got)
		}

		if err := m.installer.Install(t.Context(), release.url()); err != nil {
			t.Fatalf("Install: %v\n%s", err, m.out)
		}
		for _, want := range []string{"was never restarted; restarting the service", "that update is confirmed"} {
			if !strings.Contains(m.out.String(), want) {
				t.Errorf("it did not say %q:\n%s", want, m.out)
			}
		}
		if m.restarts != 1 || m.running() != "0.4.0" {
			t.Errorf("after %d restart(s) the daemon runs %s", m.restarts, m.running())
		}
		if _, err := ReadPending(m.binary); !errors.Is(err, ErrNoPending) {
			t.Errorf("the record is still there: %v", err)
		}
		if got := m.says(m.binary); !strings.HasPrefix(got, "6net 0.4.0 ") {
			t.Errorf("the binary says %q", got)
		}
	})

	// And a bad release found the same way is restarted onto once, and then
	// taken back: two restarts, not three.
	t.Run("the daemon was never restarted, and the new one does not come up", func(t *testing.T) {
		release := publish(t, private, "0.4.0", good, nil)
		m := install(t, public, release)
		swapped(t, m, fake(t, "", "Version=0.4.0", "Dies=yes"))

		err := m.installer.Install(t.Context(), release.url())
		if err == nil || !strings.Contains(err.Error(), "the service is running it again") {
			t.Fatalf("Install: %v\n%s", err, m.out)
		}
		if m.restarts != 2 || m.running() != "0.3.4" {
			t.Errorf("after %d restart(s) the daemon runs %s", m.restarts, m.running())
		}
	})

	// The record and the old binary are acted on only in the hands the
	// binary is in. Nobody else can write the directory where root updates;
	// the rule holds without that.
	t.Run("a record or an old binary that another account could have written", func(t *testing.T) {
		release := publish(t, private, "0.4.0", good, nil)
		for name, loosen := range map[string]func(m *machine){
			"a record others can write": func(m *machine) { os.Chmod(PendingPath(m.binary), 0o666) },
			"a record that is a symlink": func(m *machine) {
				elsewhere := filepath.Join(t.TempDir(), "record")
				os.Rename(PendingPath(m.binary), elsewhere)
				os.Symlink(elsewhere, PendingPath(m.binary))
			},
		} {
			m := install(t, public, release)
			interrupted(t, m, fake(t, "", "Version=0.4.0", "Broken=yes"))
			loosen(m)
			err := m.installer.Install(t.Context(), release.url())
			if err == nil || !strings.Contains(err.Error(), "is not a record this update can use") || !strings.Contains(err.Error(), "Nothing was changed") {
				t.Errorf("%s: %v", name, err)
			}
			if _, err := os.Lstat(PendingPath(m.binary)); err != nil {
				t.Errorf("%s: the file was removed: %v", name, err)
			}
			if got := m.says(m.binary); !strings.HasPrefix(got, "6net 0.4.0 ") || m.restarts != 0 || release.asked.Load() != 0 {
				t.Errorf("%s: the binary says %q after %d restart(s) and %d request(s)", name, got, m.restarts, release.asked.Load())
			}
			if _, err := ReadPending(m.binary); err == nil || errors.Is(err, ErrNoPending) {
				t.Errorf("%s: ReadPending: %v", name, err)
			}
		}

		// The old binary here would say so if it were run.
		m := install(t, public, release)
		interrupted(t, m, fake(t, "", "Version=0.4.0", "Broken=yes"))
		previous := m.binary + ".previous"
		ran := filepath.Join(t.TempDir(), "ran")
		os.Remove(previous)
		script := "#!/bin/sh\ntouch " + ran + "\necho 6net 0.3.4\n"
		if err := os.WriteFile(previous, []byte(script), 0o777); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(previous, 0o777); err != nil {
			t.Fatal(err)
		}
		err := m.installer.Install(t.Context(), release.url())
		if err == nil || !strings.Contains(err.Error(), "writable by accounts other than its owner") || !strings.Contains(err.Error(), m.binary+" is still 0.4.0") {
			t.Fatalf("Install: %v", err)
		}
		if _, err := os.Stat(ran); err == nil {
			t.Error("an old binary others can write was run")
		}
		// The same file, its own again, is run and put back.
		if err := os.Chmod(previous, 0o755); err != nil {
			t.Fatal(err)
		}
		err = m.installer.Install(t.Context(), release.url())
		if _, ranErr := os.Stat(ran); ranErr != nil || err == nil || !strings.Contains(err.Error(), "0.3.4 is back at") {
			t.Errorf("Install: %v (run: %v)", err, ranErr)
		}
	})

	// A service that is not running says nothing about the new binary: it
	// may have been stopped, or started until the supervisor gave up. The
	// update is neither confirmed nor forgotten.
	t.Run("the service is not running", func(t *testing.T) {
		release := publish(t, private, "0.4.0", good, nil)
		m := install(t, public, release)
		interrupted(t, m, good)
		m.kill()
		m.stopped = true

		err := m.installer.Install(t.Context(), release.url())
		if err == nil {
			t.Fatalf("no error:\n%s", m.out)
		}
		for _, want := range []string{
			"is not running, so whether 0.4.0 works is not known", "nothing was changed",
			"`sudo restart-the-service`", "`sudo mv " + m.binary + ".previous " + m.binary + "`",
		} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("the error does not say %q: %v", want, err)
			}
		}
		if record, err := ReadPending(m.binary); err != nil || record.To != "0.4.0" {
			t.Errorf("the record is %+v, %v", record, err)
		}
		if got := m.says(m.binary); !strings.HasPrefix(got, "6net 0.4.0 ") || m.restarts != 0 || release.asked.Load() != 0 {
			t.Errorf("the binary says %q after %d restart(s) and %d request(s)", got, m.restarts, release.asked.Load())
		}
	})

	// A record of an update that never replaced the binary, or one a person
	// has already undone by hand, is forgotten and the update goes ahead.
	t.Run("the binary in place is not the one on record", func(t *testing.T) {
		release := publish(t, private, "0.4.0", good, nil)
		m := install(t, public, release)
		if err := writePending(m.binary, Pending{From: "0.3.3", To: "0.3.9", Started: time.Now().UTC()}); err != nil {
			t.Fatal(err)
		}
		if err := m.installer.Install(t.Context(), release.url()); err != nil {
			t.Fatalf("Install: %v\n%s", err, m.out)
		}
		if !strings.Contains(m.out.String(), "this is 0.3.4; forgetting it") || m.running() != "0.4.0" {
			t.Errorf("the daemon runs %s:\n%s", m.running(), m.out)
		}
	})

	t.Run("a record that is not one", func(t *testing.T) {
		release := publish(t, private, "0.4.0", good, nil)
		m := install(t, public, release)
		for _, text := range []string{"", "{}", `{"from":"0.3.4","to":"0.4.0\u001b[2K","started":"2026-01-01T00:00:00Z"}`, `{"from":"0.3.4","to":"0.4.0"}`} {
			if err := os.WriteFile(PendingPath(m.binary), []byte(text), 0o644); err != nil {
				t.Fatal(err)
			}
			if _, err := ReadPending(m.binary); err == nil || errors.Is(err, ErrNoPending) {
				t.Errorf("%q was read as a record, or as none: %v", text, err)
			}
		}
		if err := m.installer.Install(t.Context(), release.url()); err != nil {
			t.Fatalf("Install: %v\n%s", err, m.out)
		}
		if !strings.Contains(m.out.String(), "is not the record of an update") || m.running() != "0.4.0" {
			t.Errorf("the daemon runs %s:\n%s", m.running(), m.out)
		}
	})
}

// A service someone stopped is left stopped: the binary is replaced, and
// nothing is started to see whether it works.
func TestAStoppedServiceIsLeftStopped(t *testing.T) {
	public, private := newKey(t)
	release := publish(t, private, "0.4.0", fake(t, "", "Version=0.4.0"), nil)
	m := install(t, public, release)
	m.kill()
	m.stopped = true

	if err := m.installer.Install(t.Context(), release.url()); err != nil {
		t.Fatalf("Install: %v\n%s", err, m.out)
	}
	if got := m.says(m.binary); !strings.HasPrefix(got, "6net 0.4.0 ") {
		t.Errorf("the installed binary says %q", got)
	}
	if _, up := m.instance(t.Context()); up || m.restarts != 0 {
		t.Errorf("a stopped service was started: up %v, %d restart(s)", up, m.restarts)
	}
	if !strings.Contains(m.out.String(), "is not running, and was left that way") {
		t.Errorf("it did not say so:\n%s", m.out)
	}
	if _, err := ReadPending(m.binary); !errors.Is(err, ErrNoPending) {
		t.Errorf("an update with nothing to confirm is on record: %v", err)
	}
}

// The new binary is run once, to ask what it is, before it is given to
// anyone: while it is this account's alone.
func TestTheNewBinaryIsRunBeforeItIsHandedOver(t *testing.T) {
	dir := t.TempDir()
	binary := fake(t, "", "Version=0.4.0")
	archive := filepath.Join(dir, "release.tar.gz")
	if err := os.WriteFile(archive, tarball(t, map[string][]byte{"6net": binary}), 0o600); err != nil {
		t.Fatal(err)
	}
	extracted, err := extractBinary(archive, dir, sum(binary))
	if err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(extracted)
	if err != nil || info.Mode().Perm() != 0o700 {
		t.Fatalf("the extracted binary is %v (%v), want 0700", info.Mode().Perm(), err)
	}
	if err := checkRuns(t.Context(), extracted, "0.4.0"); err != nil {
		t.Fatalf("it does not run as extracted: %v", err)
	}

	// Install's own order, read from its source: what loosens the file comes
	// after what runs it.
	source, err := os.ReadFile("install.go")
	if err != nil {
		t.Fatal(err)
	}
	runs := strings.Index(string(source), "checkRuns(ctx, replacement, target)")
	hands := strings.Index(string(source), "likeTheOld(replacement, i.Binary)")
	if runs < 0 || hands < 0 || hands < runs {
		t.Fatalf("Install hands the new binary over (at %d) before it runs it (at %d)", hands, runs)
	}
}

// Everything that can be wrong with a release is found before anything on the
// machine changes.
func TestInstallRefusesWhatIsNotTheSignedReleaseAndChangesNothing(t *testing.T) {
	public, private := newKey(t)
	_, stranger := newKey(t)
	good := fake(t, "", "Version=0.4.0")
	platform := runtime.GOOS + "/" + runtime.GOARCH
	other := "linux/arm64"
	if platform == other {
		other = "linux/amd64"
	}

	for name, tc := range map[string]struct {
		version string
		binary  []byte
		alter   func(*Manifest)
		after   func(*published)
		setup   func(*Installer)
		want    string
	}{
		"a manifest signed by another key": {
			version: "0.4.0", binary: good,
			after: func(p *published) { p.signature = sign(stranger, p.manifest) },
			want:  "not a signed release",
		},
		"an archive that is not the one the manifest names": {
			version: "0.4.0", binary: good,
			after: func(p *published) {
				p.archive = tarball(t, map[string][]byte{"6net": fake(t, "", "Version=0.4.0", "Broken=yes")})
			},
			want: "is not the release's archive",
		},
		"a binary that is not the one the manifest names": {
			version: "0.4.0", binary: good,
			alter: func(m *Manifest) { m.Checksums[platform] = sum([]byte("another binary")) },
			want:  "is not the release's binary",
		},
		"a binary for another platform": {
			version: "0.4.0", binary: fake(t, other, "Version=0.4.0"),
			want: "is not a " + platform + " executable",
		},
		"a file that is no executable at all": {
			version: "0.4.0", binary: []byte("#!/bin/sh\necho 6net 0.4.0\n"),
			want: "is not a " + platform + " executable",
		},
		"a binary that says it is another version": {
			version: "0.4.0", binary: fake(t, "", "Version=0.3.9"),
			want: "not 0.4.0",
		},
		"no build for this platform": {
			version: "0.4.0", binary: good,
			alter: func(m *Manifest) {
				m.Archives = map[string]Archive{"plan9/386": m.Archives[platform]}
			},
			want: "has no build for " + platform,
		},
		"a pre-release, unasked": {
			version: "0.4.0-rc.1", binary: fake(t, "", "Version=0.4.0-rc.1"),
			want: "is a pre-release: pass --pre",
		},
		"a build that is not a release": {
			version: "0.4.0", binary: good,
			setup: func(i *Installer) { i.Running = "unreleased" },
			want:  "is not a release",
		},
		"a build with no release key": {
			version: "0.4.0", binary: good,
			setup: func(i *Installer) { i.Verify = nil },
			want:  ErrCannotVerify.Error(),
		},
	} {
		t.Run(name, func(t *testing.T) {
			release := publish(t, private, tc.version, tc.binary, tc.alter)
			if tc.after != nil {
				tc.after(release)
			}
			m := install(t, public, release)
			if tc.setup != nil {
				tc.setup(&m.installer)
			}
			err := m.installer.Install(t.Context(), release.url())
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("Install: %v, want an error saying %q", err, tc.want)
			}
			m.untouched()
		})
	}
}

func TestInstallRefusesAnArchiveWithNoClientAndABinaryThatDoesNotRun(t *testing.T) {
	public, private := newKey(t)

	empty := publish(t, private, "0.4.0", fake(t, "", "Version=0.4.0"), nil)
	empty.archive = tarball(t, map[string][]byte{"LICENSE": []byte("MIT\n"), "bin/6net": []byte("not at the top")})
	// Signed as it is served, so only the missing client is wrong with it.
	manifest, err := ParseManifest([]byte(empty.manifest))
	if err != nil {
		t.Fatal(err)
	}
	platform := runtime.GOOS + "/" + runtime.GOARCH
	manifest.Archives[platform] = Archive{URL: manifest.Archives[platform].URL, SHA256: sum(empty.archive)}
	empty.manifest = written(t, manifest)
	empty.signature = sign(private, empty.manifest)
	m := install(t, public, empty)
	if err := m.installer.Install(t.Context(), empty.url()); err == nil || !strings.Contains(err.Error(), "holds no 6net") {
		t.Fatalf("Install: %v", err)
	}
	m.untouched()

	// The right format for this machine, cut short: it parses as an
	// executable or it does not, and either way it is not run in place.
	whole := fake(t, "", "Version=0.4.0")
	cut := publish(t, private, "0.4.0", whole[:len(whole)*3/4], nil)
	m = install(t, public, cut)
	if err := m.installer.Install(t.Context(), cut.url()); err == nil {
		t.Fatal("a truncated binary was installed")
	}
	m.untouched()
}

func TestInstallLeavesAnOlderOrEqualReleaseAlone(t *testing.T) {
	public, private := newKey(t)
	for _, version := range []string{"0.3.4", "0.3.3", "0.3.4-rc.1"} {
		release := publish(t, private, version, fake(t, "", "Version="+version), nil)
		m := install(t, public, release)
		if err := m.installer.Install(t.Context(), release.url()); err != nil {
			t.Fatalf("%s: %v", version, err)
		}
		if !strings.Contains(m.out.String(), "nothing to install") {
			t.Errorf("%s: it said %q", version, m.out)
		}
		m.untouched()
	}
}

func TestInstallTakesAPreReleaseWhenAsked(t *testing.T) {
	public, private := newKey(t)
	release := publish(t, private, "0.4.0-rc.1", fake(t, "", "Version=0.4.0-rc.1"), nil)
	m := install(t, public, release)
	m.installer.Pre = true
	if err := m.installer.Install(t.Context(), release.url()); err != nil {
		t.Fatalf("Install: %v\n%s", err, m.out)
	}
	if got := m.running(); got != "0.4.0-rc.1" {
		t.Errorf("the daemon runs %s", got)
	}
}

func TestTwoUpdatesCannotRunAtOnce(t *testing.T) {
	public, private := newKey(t)
	release := publish(t, private, "0.4.0", fake(t, "", "Version=0.4.0"), nil)
	m := install(t, public, release)

	unlock, err := lock(m.dir)
	if err != nil {
		t.Fatal(err)
	}
	err = m.installer.Install(t.Context(), release.url())
	if err == nil || !strings.Contains(err.Error(), "another update is already running") {
		t.Fatalf("Install while another holds the lock: %v", err)
	}
	if release.asked.Load() != 0 {
		t.Errorf("the second update asked the release server %d time(s)", release.asked.Load())
	}
	m.untouched()

	// And the lock is let go of, by the holder and by a finished update.
	unlock()
	if err := m.installer.Install(t.Context(), release.url()); err != nil {
		t.Fatalf("Install once the lock was released: %v", err)
	}
	if unlock, err = lock(m.dir); err != nil {
		t.Fatalf("a finished update still holds the lock: %v", err)
	}
	unlock()
}

// The lock is a file only the updating account can open. A lock is held
// through an open file, and what anyone can read anyone can open: the lock
// used to be on the directory, so any local account could hold it and stop
// every update, root's included.
func TestTheUpdateLockCannotBeHeldByAnAccountThatCanOnlyRead(t *testing.T) {
	dir := t.TempDir()

	// What uid 65534 did to root's 0755 directory: a read-only open, locked.
	reader, err := os.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	if err := syscall.Flock(int(reader.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	unlock, err := lock(dir)
	if err != nil {
		t.Fatalf("a lock on the directory, held through a read-only open, blocked the update: %v", err)
	}

	path := filepath.Join(dir, lockName)
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0o600 {
		t.Fatalf("the lock file is %v (%v), want a regular file of mode 0600", info.Mode(), err)
	}
	if _, err := lock(dir); err == nil || !strings.Contains(err.Error(), "another update is already running") {
		t.Fatalf("a second lock: %v", err)
	}
	unlock()
	if unlock, err = lock(dir); err != nil {
		t.Fatalf("the lock was not let go of: %v", err)
	}
	unlock()

	// A file there that others can open is not the lock, and is not used as
	// one: whoever can open it can hold it.
	for name, plant := range map[string]func(){
		"readable by others": func() { os.WriteFile(path, nil, 0o644) },
		"a symlink":          func() { os.Symlink(filepath.Join(dir, "elsewhere"), path) },
		"a second name for another file": func() {
			os.WriteFile(filepath.Join(dir, "other"), nil, 0o600)
			os.Link(filepath.Join(dir, "other"), path)
		},
		"a directory": func() { os.Mkdir(path, 0o700) },
	} {
		os.RemoveAll(path)
		plant()
		if unlock, err := lock(dir); err == nil {
			unlock()
			t.Errorf("%s: it was taken for the update lock", name)
		}
	}
}

func TestWithNoServiceTheBinaryIsReplacedAndNothingIsRestarted(t *testing.T) {
	public, private := newKey(t)
	release := publish(t, private, "0.4.0", fake(t, "", "Version=0.4.0"), nil)
	m := install(t, public, release)
	m.installer.Service = nil

	if err := m.installer.Install(t.Context(), release.url()); err != nil {
		t.Fatal(err)
	}
	if got := m.says(m.binary); !strings.HasPrefix(got, "6net 0.4.0 ") {
		t.Errorf("the installed binary says %q", got)
	}
	if m.restarts != 0 || !strings.Contains(m.out.String(), "no 6net service is installed here") {
		t.Errorf("%d restarts:\n%s", m.restarts, m.out)
	}
}

func TestCheckPlatformKnowsEachBuildFromTheOthers(t *testing.T) {
	platforms := []string{"linux/amd64", "linux/arm64", "darwin/amd64", "darwin/arm64"}
	dir := t.TempDir()
	for _, built := range platforms {
		path := filepath.Join(dir, strings.ReplaceAll(built, "/", "_"))
		if err := os.WriteFile(path, fake(t, built, "Version=0.4.0"), 0o755); err != nil {
			t.Fatal(err)
		}
		for _, claimed := range platforms {
			goos, goarch, _ := strings.Cut(claimed, "/")
			err := checkPlatform(path, goos, goarch)
			if (err == nil) != (built == claimed) {
				t.Errorf("a %s binary checked as %s: %v", built, claimed, err)
			}
		}
	}
	if err := checkPlatform(filepath.Join(dir, "linux_amd64"), "windows", "amd64"); err == nil {
		t.Error("a platform this client does not update on was accepted")
	}
}

func TestMayReplace(t *testing.T) {
	path := filepath.Join(t.TempDir(), "6net")
	if err := os.WriteFile(path, nil, 0o755); err != nil {
		t.Fatal(err)
	}
	me := os.Geteuid()
	if err := MayReplace(path, 0, true); err != nil {
		t.Errorf("root, with a service: %v", err)
	}
	if me != 0 {
		if err := MayReplace(path, me, false); err != nil {
			t.Errorf("the owner, with no service: %v", err)
		}
		if err := MayReplace(path, me, true); err == nil || !strings.Contains(err.Error(), "needs root") {
			t.Errorf("the owner, with a service to restart: %v", err)
		}
	}
	if err := MayReplace(path, me+1, false); err == nil || !strings.Contains(err.Error(), "belongs to another account") {
		t.Errorf("another account: %v", err)
	}
}

func TestManagedBy(t *testing.T) {
	dir := t.TempDir()
	marker := filepath.Join(dir, "installed-by")
	write := func(text string) {
		if err := os.WriteFile(marker, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	asked := 0
	nobody := func(string) (string, error) { asked++; return "", nil }

	if got, err := ManagedBy("/usr/bin/6net", marker, nobody); got != "" || err != nil || asked != 1 {
		t.Errorf("no marker: %q, %v, the package manager asked %d time(s)", got, err, asked)
	}
	for _, method := range []string{ByDeb, ByRPM} {
		write(method + " /usr/bin/6net\n")
		asked = 0
		if got, err := ManagedBy("/usr/bin/6net", marker, nobody); got != method || err != nil || asked != 0 {
			t.Errorf("%s marker: %q, %v, the package manager asked %d time(s)", method, got, err, asked)
		}
		// A copy placed elsewhere on the same machine is not the package's.
		if got, err := ManagedBy("/usr/local/bin/6net", marker, nobody); got != "" || err != nil {
			t.Errorf("%s marker, another path: %q, %v", method, got, err)
		}
	}
	write("image /usr/local/bin/6net\n")
	if got, err := ManagedBy("/usr/local/bin/6net", marker, nobody); got != ByImage || err != nil {
		t.Errorf("image marker: %q, %v", got, err)
	}

	// A marker that is there and does not say what a marker says: something
	// installed the client, and this binary cannot be called nobody's.
	for _, text := range []string{"", "deb", "snap /usr/bin/6net", "deb /usr/bin/6net extra"} {
		write(text)
		if got, err := ManagedBy("/usr/bin/6net", marker, nobody); got != "" || err == nil || !strings.Contains(err.Error(), "cannot be told") {
			t.Errorf("marker %q: %q, %v", text, got, err)
		}
	}
	// Nor can one that cannot be read.
	os.Remove(marker)
	if err := os.Mkdir(marker, 0o755); err != nil {
		t.Fatal(err)
	}
	if got, err := ManagedBy("/usr/bin/6net", marker, nobody); got != "" || err == nil || !strings.Contains(err.Error(), "cannot be read") {
		t.Errorf("a marker that is a directory: %q, %v", got, err)
	}
	os.Remove(marker)
	if os.Geteuid() != 0 {
		write("deb /usr/bin/6net\n")
		os.Chmod(marker, 0)
		if got, err := ManagedBy("/usr/bin/6net", marker, nobody); got != "" || err == nil || !strings.Contains(err.Error(), "cannot be read") {
			t.Errorf("a marker this account may not read: %q, %v", got, err)
		}
		os.Chmod(marker, 0o644)
	}
	os.Remove(marker)

	for _, path := range []string{"/opt/homebrew/Cellar/sixnet/0.3.4/bin/6net", "/usr/local/Cellar/sixnet/0.3.4/bin/6net"} {
		if got, err := ManagedBy(path, marker, nobody); got != ByHomebrew || err != nil {
			t.Errorf("%s: %q, %v", path, got, err)
		}
	}

	// The marker is gone and the package is not: the package manager says so.
	for _, by := range []string{ByDeb, ByRPM} {
		owned := func(path string) (string, error) {
			if path != "/usr/bin/6net" {
				t.Errorf("the package manager was asked about %s", path)
			}
			return by, nil
		}
		if got, err := ManagedBy("/usr/bin/6net", marker, owned); got != by || err != nil {
			t.Errorf("no marker, a %s that owns the binary: %q, %v", by, got, err)
		}
	}
	broken := func(string) (string, error) { return "", errors.New("the database is locked") }
	if got, err := ManagedBy("/usr/bin/6net", marker, broken); got != "" || err == nil {
		t.Errorf("a package manager that could not answer: %q, %v", got, err)
	}
}

// PackageOwner runs the machine's own dpkg-query and rpm, by the paths it is
// given and no others. Here they are scripts.
func TestPackageOwnerAsksThePackageManagersThatAreThere(t *testing.T) {
	bin := t.TempDir()
	tool := func(name string) string { return filepath.Join(bin, name) }
	script := func(name, body string) {
		if err := os.WriteFile(tool(name), []byte("#!/bin/sh\n"+body+"\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	const path = "/usr/bin/6net"

	if by, err := PackageOwner(tool)(path); by != "" || err != nil {
		t.Errorf("no package manager: %q, %v", by, err)
	}

	script("dpkg-query", `[ "$1" = --search ] && [ "$2" = /usr/bin/6net ] && exit 0; exit 1`)
	if by, err := PackageOwner(tool)(path); by != ByDeb || err != nil {
		t.Errorf("dpkg owns it: %q, %v", by, err)
	}
	if by, err := PackageOwner(tool)("/usr/local/bin/6net"); by != "" || err != nil {
		t.Errorf("dpkg owns another path: %q, %v", by, err)
	}

	// dpkg-query reads its argument as a pattern. A path that is one is not
	// asked about, and is not called nobody's either.
	asked := filepath.Join(bin, "asked")
	script("dpkg-query", "touch "+asked+"; exit 0")
	for _, pattern := range []string{"/usr/bin/6n?t", "/usr/bin/*", "/usr/bin/[6]net", `/usr/bin/6\net`} {
		if by, err := PackageOwner(tool)(pattern); by != "" || err == nil || !strings.Contains(err.Error(), "reads as a pattern") {
			t.Errorf("%s: %q, %v", pattern, by, err)
		}
	}
	if _, err := os.Stat(asked); err == nil {
		t.Error("dpkg-query was asked about a pattern")
	}

	script("dpkg-query", "exit 2")
	if by, err := PackageOwner(tool)(path); by != "" || err == nil {
		t.Errorf("dpkg could not answer: %q, %v", by, err)
	}

	script("dpkg-query", "exit 1")
	script("rpm", `[ "$1" = --query ] && [ "$2" = --file ] && [ "$3" = /usr/bin/6net ] && exit 0; exit 1`)
	if by, err := PackageOwner(tool)(path); by != ByRPM || err != nil {
		t.Errorf("rpm owns it: %q, %v", by, err)
	}
	script("rpm", "exit 1")
	if by, err := PackageOwner(tool)(path); by != "" || err != nil {
		t.Errorf("neither owns it: %q, %v", by, err)
	}
}
