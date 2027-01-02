package supervise

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/user"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// fakeRunner is the exec seam standing still: it records the argv it was
// handed and fails whichever command the test says is missing. No test in this
// package ever runs launchctl, systemctl or useradd — most machines have at
// most one of them, and none of them belong in a unit test.
//
// It stands in for launchd's memory too: `launchctl print` fails, as it does
// for a label launchd has not loaded, unless the test says loaded.
type fakeRunner struct {
	calls [][]string
	// unstarted are the commands handed over on a context that had ended,
	// which were not run.
	unstarted [][]string
	fail      map[string]error
	loaded    bool
	// printed is what `launchctl print` answers for a loaded label — launchd's
	// page about the job, of which Install reads the job state alone.
	printed string
	// lingers is how many `launchctl print`s still find the label after a
	// bootout. launchd's bootout returns while the job it stopped is still
	// exiting, and until it has, launchd holds the label and refuses to
	// bootstrap it ("Bootstrap failed: 5: Input/output error").
	lingers int
}

// Run is a command as exec.CommandContext runs one: on a context that has
// ended it is not started, and the context's error is its failure. A runner
// that ran everything it was handed hid every mistake of the kind "a command
// on a context that had ended was read as an answer".
func (f *fakeRunner) Run(ctx context.Context, name string, args ...string) error {
	if err := ctx.Err(); err != nil {
		f.unstarted = append(f.unstarted, append([]string{name}, args...))
		return err
	}
	return f.run(name, args...)
}

// run is the command itself, once it has been started.
func (f *fakeRunner) run(name string, args ...string) error {
	f.calls = append(f.calls, append([]string{name}, args...))
	if name != "launchctl" || len(args) == 0 {
		return f.fail[name]
	}
	switch args[0] {
	case "bootout":
		if f.loaded && f.lingers == 0 {
			f.loaded = false
		}
	case "print":
		if f.loaded && f.lingers > 0 && f.booted() {
			f.lingers--
			if f.lingers == 0 {
				f.loaded = false
			}
			return nil
		}
		if !f.loaded {
			return errors.New("Could not find service in domain for port")
		}
	case "bootstrap":
		if f.loaded && f.booted() {
			return errors.New("Bootstrap failed: 5: Input/output error")
		}
	}
	return f.fail[name]
}

// booted says whether a bootout has run.
func (f *fakeRunner) booted() bool {
	for _, call := range f.calls {
		if len(call) > 1 && call[0] == "launchctl" && call[1] == "bootout" {
			return true
		}
	}
	return false
}

func (f *fakeRunner) Output(ctx context.Context, name string, args ...string) (string, error) {
	err := f.Run(ctx, name, args...)
	return f.printed, err
}

// argv renders the calls as one line each, which is what the assertions read.
func (f *fakeRunner) argv() []string {
	lines := make([]string, 0, len(f.calls))
	for _, call := range f.calls {
		lines = append(lines, strings.Join(call, " "))
	}
	return lines
}

func (f *fakeRunner) wants(t *testing.T, want ...string) {
	t.Helper()
	got := f.argv()
	if len(got) != len(want) {
		t.Fatalf("ran %d commands, want %d:\n got %v\nwant %v", len(got), len(want), got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("command %d = %q, want %q\n got %v\nwant %v", i, got[i], want[i], got, want)
		}
	}
}

// now is the instant every install in this file happens at. The enrollments
// below date themselves against it, so a test that means "expired" says so in
// the fixture rather than in the wall clock of whoever runs the suite.
var now = time.Date(2026, 9, 6, 11, 0, 0, 0, time.UTC)

// options is an installation whose every path is inside the test's own
// temporary directory, including the filesystem root the unit file lands
// under.
func options(t *testing.T, goos string) Options {
	t.Helper()
	dir := t.TempDir()
	// Nobody else's to write, whatever the umask of whoever runs the suite.
	if err := os.Chmod(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	look := ownDirectories(filepath.Dir(dir))
	if goos == "linux" {
		// What root's daemon would say of the directory at its start.
		t.Cleanup(state.AsRootOnLinux(look.owner))
	}
	return Options{
		// A machine systemd started: `install` writes a unit on no other.
		Booted:         func() bool { return true },
		GOOS:           goos,
		Root:           filepath.Join(dir, "root"),
		BinaryPath:     "/usr/local/bin/6net",
		StateDir:       filepath.Join(dir, "state"),
		LogDir:         filepath.Join(dir, "log"),
		SourceStateDir: filepath.Join(dir, "person"),
		Out:            io.Discard,
		Now:            func() time.Time { return now },
		// No join environment unless a test says so: an install that read the
		// shell it was run from would be an install whose tests pass or fail on
		// whether somebody had sourced an overlay recipe.
		LookupEnv: environment(nil),
		// Not root, whoever runs the suite: what root's install refuses is
		// asked for by name, by the tests that set Euid to 0.
		Euid: func() int { return 1000 },
		look: look,
		// The service user, whom a test's commands make or find.
		Account: func(context.Context, string) (int, int, error) { return serviceUID, serviceGID, nil },
		handing: toldOfGiving,
	}
}

// serviceUID and serviceGID are the service user's in these tests.
const serviceUID, serviceGID = 4242, 4243

// toldOfGiving has the runner told that the state directory is about to be
// given to an account, in its place among the commands: `give 6net <dir>`.
func toldOfGiving(ctx context.Context, runner Runner, to, dir string) error {
	return runner.Run(ctx, "give", to, dir)
}

// ownDirectories looks at a daemon's directories from top down, and takes the
// account that runs the test for root.
//
// What is given to an account is that account's from then on, and nothing on
// the disk is changed for it.
func ownDirectories(top string) *rootsLook {
	return &rootsLook{top: top, owner: func(at string, uid uint32) uint32 {
		if to, ok := givenTo(at); ok {
			return to
		}
		if int(uid) == os.Geteuid() {
			return 0
		}
		return uid
	}, give: func(f *os.File, uid, gid int) error {
		belongs(uint32(uid), f.Name())
		return nil
	}}
}

// given is whose a file has become, by its path and its inode.
var given = map[ownedFile]uint32{}

// givenTo is whose what is at a path has become. An enrollment may have been
// given by the name it had until it was whole.
func givenTo(path string) (uid uint32, ok bool) {
	is := fileAt(path)
	if uid, ok = given[is]; ok || filepath.Base(path) != "enrollment.json" {
		return uid, ok
	}
	for was, uid := range given {
		if was.ino == is.ino && strings.HasPrefix(was.path, filepath.Join(filepath.Dir(is.path), ".enrollment.json.")) {
			return uid, true
		}
	}
	return 0, false
}

type ownedFile struct {
	path string
	ino  uint64
}

func fileAt(path string) ownedFile {
	// By whatever links the directory it is in was reached.
	if dir, err := filepath.EvalSymlinks(filepath.Dir(path)); err == nil {
		path = filepath.Join(dir, filepath.Base(path))
	}
	var st unix.Stat_t
	if unix.Lstat(path, &st) != nil {
		return ownedFile{path: path}
	}
	return ownedFile{path, st.Ino}
}

// serviceUsers makes the state directory the service user's already, as one is
// that an earlier install gave it.
func serviceUsers(t *testing.T, opts Options) {
	t.Helper()
	if err := os.MkdirAll(opts.StateDir, 0o711); err != nil {
		t.Fatal(err)
	}
	belongs(serviceUID, opts.StateDir)
}

// homes is the passwd database standing still: a lookup that answers for the
// accounts a test invented and refuses every other name. No test in this
// package asks the machine it runs on who alice is.
func homes(m map[string]string) func(string) (*user.User, error) {
	return func(name string) (*user.User, error) {
		home, ok := m[name]
		if !ok {
			return nil, user.UnknownUserError(name)
		}
		return &user.User{Username: name, HomeDir: home}, nil
	}
}

func enrollment() state.Enrollment {
	return state.Enrollment{
		EnrollmentID: "enr_01",
		PreauthKey:   "tskey-auth-secret",
		Nonce:        "nonce-01",
		HeadURL:      "https://head.example",
		ExpiresAt:    "2026-09-06T12:00:00Z",
	}
}

// expiredEnrollment is what a preauth key's ten minutes look like an hour
// later: the same shape, a different id so an assertion can tell which one
// survived, and a fuse that burnt down before `now`.
func expiredEnrollment() state.Enrollment {
	e := enrollment()
	e.EnrollmentID = "enr_00"
	e.ExpiresAt = "2026-09-06T10:00:00Z"
	return e
}

func seedEnrollment(t *testing.T, dir string) {
	t.Helper()
	save(t, dir, enrollment())
}

func save(t *testing.T, dir string, e state.Enrollment) {
	t.Helper()
	if err := (&state.Store{Dir: dir}).SaveEnrollment(e); err != nil {
		t.Fatalf("seeding the enrollment in %s: %v", dir, err)
	}
}

func loadEnrollment(t *testing.T, dir string) state.Enrollment {
	t.Helper()
	e, err := (&state.Store{Dir: dir}).LoadEnrollment()
	if err != nil {
		t.Fatalf("LoadEnrollment from %s: %v", dir, err)
	}
	return e
}

// environment is the join environment standing still: the OVERLAY_* variables
// as a lookup rather than as the process's own environment, because a test that
// wrote the process environment would be a test every other test in the package
// raced with.
func environment(vars map[string]string) func(string) (string, bool) {
	return func(name string) (string, bool) {
		value, ok := vars[name]
		return value, ok
	}
}

// gatewayCA is the internal CA an operator hands over beside the trio: a
// certificate, as an install that gives root what the service user has kept asks.
// Nothing here uses it.
const gatewayCA = `-----BEGIN CERTIFICATE-----
MIIBaTCCARCgAwIBAgIUK5Ar6hZTY6TO89RY/3F2OpOfrKwwCgYIKoZIzj0EAwIw
GjEYMBYGA1UEAwwPNm5ldCBnYXRld2F5IENBMCAXDTI3MDEwMTE5MDY0MVoYDzIx
MjYxMjA4MTkwNjQxWjAaMRgwFgYDVQQDDA82bmV0IGdhdGV3YXkgQ0EwWTATBgcq
hkjOPQIBBggqhkjOPQMBBwNCAATizYA31HsBpdjTKF0SvW9YQEwMIMJLjpkCB0hg
26tVXwcJaYYECggIqxgBIYHZZmk1xwbyDW7Qq3rRI1g9iYtJozIwMDAdBgNVHQ4E
FgQU97irkrPsEy2sDIXX6tHTyc4lNxQwDwYDVR0TAQH/BAUwAwEB/zAKBggqhkjO
PQQDAgNHADBEAiBLPp+JkQrECjzsXQcF1SziVOgU0x+2+592PSm/LMQ5twIgfqCl
iJoHqdhnrg+ZFn+WoMNUGipnTr5a3myofzxpoMg=
-----END CERTIFICATE-----
`

// minted is what `net_machine_enroll` returns, as the unattended recipe
// exports it: the mint's payload in OVERLAY_* variables, with the CA in a file
// because that is what the variable names.
func minted(t *testing.T) map[string]string {
	t.Helper()
	ca := filepath.Join(t.TempDir(), "gateway-ca.pem")
	if err := os.WriteFile(ca, []byte(gatewayCA), 0o644); err != nil {
		t.Fatalf("writing the CA: %v", err)
	}
	return map[string]string{
		enroll.VarEnrollmentID: "enr_env",
		enroll.VarNonce:        "nonce-env",
		enroll.VarPreauthKey:   "tskey-auth-env",
		enroll.VarHeadURL:      "https://head.example",
		enroll.VarGatewayAddr:  "[fd06:6e7:0:1::9]:443",
		enroll.VarGatewayCA:    ca,
	}
}

// mintedEnrollment is what minted() has to become once it is staged: the
// address and the port apart, the CA as its PEM, and a fuse ten minutes out
// from `now` because the environment did not say.
func mintedEnrollment() state.Enrollment {
	return state.Enrollment{
		EnrollmentID: "enr_env",
		PreauthKey:   "tskey-auth-env",
		Nonce:        "nonce-env",
		HeadURL:      "https://head.example",
		ExpiresAt:    "2026-09-06T11:10:00Z",
		GatewayAddr:  "fd06:6e7:0:1::9",
		GatewayPort:  443,
		GatewayCA:    gatewayCA,
	}
}

// exchanged is a machine that already holds an identity, with both halves of it
// on disk: the credential that is ours and the node key that is tsnet's.
func exchanged(t *testing.T, dir string) state.Node {
	t.Helper()
	node := state.Node{
		NodeID:         "node_01",
		NodeCredential: "cred",
		LastRevision:   7,
		HeadURL:        "https://head.example",
		Hostname:       "shipyard",
	}
	store := &state.Store{Dir: dir}
	if err := store.SaveNode(node); err != nil {
		t.Fatalf("SaveNode: %v", err)
	}
	if err := store.SaveStatus(state.Status{WrittenAt: now, Revision: 7}); err != nil {
		t.Fatalf("SaveStatus: %v", err)
	}
	tsnet := filepath.Join(dir, state.TSNetDir)
	if err := os.MkdirAll(tsnet, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(tsnet, "tailscaled.state"), []byte(`{"_machinekey":"…"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	return node
}

func read(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	return string(b)
}

func TestInstallOnDarwinWritesThePlistAndBootstrapsIt(t *testing.T) {
	opts := options(t, "darwin")
	seedEnrollment(t, opts.SourceStateDir)
	runner := &fakeRunner{}

	var out bytes.Buffer
	opts.Out = &out
	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}

	plist := filepath.Join(opts.Root, "Library", "LaunchDaemons", "io.6net.connector.plist")
	want, err := RenderLaunchd(Unit{
		BinaryPath: opts.BinaryPath,
		StateDir:   opts.StateDir,
		Label:      DefaultLabel,
		LogDir:     opts.LogDir,
	})
	if err != nil {
		t.Fatalf("RenderLaunchd: %v", err)
	}
	if got := read(t, plist); got != want {
		t.Fatalf("plist =\n%s\nwant\n%s", got, want)
	}

	// launchd held no such label, so there was nothing to stop before the
	// enrollment was staged, and the bootstrap is the start.
	runner.wants(t,
		"launchctl print system/io.6net.connector",
		"launchctl bootstrap system "+plist,
	)

	if info, err := os.Stat(opts.LogDir); err != nil || !info.IsDir() {
		t.Fatalf("log dir %s: %v", opts.LogDir, err)
	}
	if !strings.Contains(out.String(), plist) {
		t.Fatalf("summary does not name the unit it wrote:\n%s", out.String())
	}
}

// The systemd unit names User=6net, so installing it is also promising
// that user exists. getent is the question and useradd is the answer. The
// directories it must write are then given to it.
func TestInstallOnLinuxCreatesTheServiceUserThenEnablesTheUnit(t *testing.T) {
	opts := options(t, "linux")
	seedEnrollment(t, opts.SourceStateDir)
	runner := &fakeRunner{fail: map[string]error{"getent": errors.New("no such user")}}

	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}

	unit := filepath.Join(opts.Root, "etc", "systemd", "system", "6net-connector.service")
	want, err := RenderSystemd(Unit{
		BinaryPath: opts.BinaryPath,
		StateDir:   opts.StateDir,
		Label:      DefaultLabel,
		LogDir:     opts.LogDir,
	})
	if err != nil {
		t.Fatalf("RenderSystemd: %v", err)
	}
	if got := read(t, unit); got != want {
		t.Fatalf("unit =\n%s\nwant\n%s", got, want)
	}

	runner.wants(t,
		"getent passwd 6net",
		"useradd --system --user-group --no-create-home --shell /usr/sbin/nologin 6net",
		// The enrollment is staged by then, as whoever runs the install, and is
		// given to the daemon's account before the daemon is started on it.
		"give 6net "+opts.StateDir,
		"systemctl daemon-reload",
		"systemctl enable --now 6net-connector",
	)
}

// An existing service user is left alone: useradd on a user that is already
// there is an error, and an install that reports one is an install nobody
// trusts the second time.
func TestInstallOnLinuxLeavesAnExistingServiceUserAlone(t *testing.T) {
	opts := options(t, "linux")
	seedEnrollment(t, opts.SourceStateDir)
	runner := &fakeRunner{}

	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}

	for _, line := range runner.argv() {
		if strings.HasPrefix(line, "useradd") {
			t.Fatalf("useradd ran for a user getent already found:\n%v", runner.argv())
		}
	}
}

// An interface install runs the daemon as root, so there is no service user
// to promise: getent and useradd would be work done for an account the unit
// never names. The state directory goes to root, with what is in it, so a root
// daemon never writes into a directory another account owns.
func TestInstallOnLinuxWithAnInterfaceRunsAsRootAndMakesNoServiceUser(t *testing.T) {
	opts := options(t, "linux")
	opts.Interface = true
	seedEnrollment(t, opts.SourceStateDir)
	runner := &fakeRunner{fail: map[string]error{"getent": errors.New("no such user")}}

	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}

	unit := filepath.Join(opts.Root, "etc", "systemd", "system", "6net-connector.service")
	want, err := RenderSystemd(Unit{
		BinaryPath: opts.BinaryPath,
		StateDir:   opts.StateDir,
		Label:      DefaultLabel,
		LogDir:     opts.LogDir,
		Interface:  true,
	})
	if err != nil {
		t.Fatalf("RenderSystemd: %v", err)
	}
	if got := read(t, unit); got != want {
		t.Fatalf("unit =\n%s\nwant\n%s", got, want)
	}

	runner.wants(t,
		"give root "+opts.StateDir,
		"systemctl daemon-reload",
		"systemctl enable --now 6net-connector",
	)
}

// writeUnit puts u's unit where opts's install would, as an earlier install
// would have left it.
func writeUnit(t *testing.T, opts Options, u Unit) string {
	t.Helper()
	p, err := platformFor(opts.withDefaults())
	if err != nil {
		t.Fatalf("platformFor: %v", err)
	}
	text, err := p.render(u)
	if err != nil {
		t.Fatalf("render: %v", err)
	}
	if err := os.MkdirAll(filepath.Dir(p.unitPath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p.unitPath, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
	return p.unitPath
}

// unitOf is the unit opts's install renders.
func unitOf(opts Options) Unit {
	return Unit{
		BinaryPath: opts.BinaryPath,
		StateDir:   opts.StateDir,
		Label:      DefaultLabel,
		LogDir:     opts.LogDir,
		Interface:  opts.Interface,
	}
}

// An enrolled machine switched to --interface stages nothing, so nothing about
// its material asks for a restart. Its unit changed, though: the process
// systemd is running was started as the 6net user under ProtectSystem=
// strict, and it stays that way until it is started again.
func TestInstallOnLinuxSwitchingAnEnrolledMachineToAnInterfaceRestartsIt(t *testing.T) {
	opts := options(t, "linux")
	exchanged(t, opts.StateDir)
	path := writeUnit(t, opts, unitOf(opts))
	opts.Interface = true
	runner := &fakeRunner{}

	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}

	want, err := RenderSystemd(unitOf(opts))
	if err != nil {
		t.Fatalf("RenderSystemd: %v", err)
	}
	if got := read(t, path); got != want {
		t.Fatalf("unit =\n%s\nwant\n%s", got, want)
	}
	runner.wants(t,
		"give root "+opts.StateDir,
		"systemctl daemon-reload",
		"systemctl enable --now 6net-connector",
		"systemctl restart 6net-connector",
	)
}

// launchd holds on to the plist it bootstrapped — kickstart restarts the old
// definition — so a changed plist is booted out before the new one goes in.
func TestInstallOnDarwinSwitchingAnEnrolledMachineToAnInterfaceBootsTheOldPlistOut(t *testing.T) {
	opts := options(t, "darwin")
	exchanged(t, opts.StateDir)
	path := writeUnit(t, opts, unitOf(opts))
	opts.Interface = true
	runner := &fakeRunner{}

	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}

	want, err := RenderLaunchd(unitOf(opts))
	if err != nil {
		t.Fatalf("RenderLaunchd: %v", err)
	}
	if got := read(t, path); got != want || !strings.Contains(got, "<string>--interface</string>") {
		t.Fatalf("plist =\n%s\nwant\n%s", got, want)
	}
	runner.wants(t,
		"launchctl bootout system/io.6net.connector",
		"launchctl print system/io.6net.connector",
		"launchctl bootstrap system "+path,
		"launchctl kickstart -k system/io.6net.connector",
	)
}

// A reinstall that changes nothing drops nothing: the daemon is healthy, its
// connections are live, and nothing it was started on has moved.
func TestInstallReinstallingTheSameUnitRestartsNothing(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts := options(t, goos)
			exchanged(t, opts.StateDir)
			writeUnit(t, opts, unitOf(opts))
			// An unchanged unit was installed before, so launchd has it loaded.
			runner := &fakeRunner{loaded: true}

			if err := Install(context.Background(), opts, runner); err != nil {
				t.Fatalf("Install: %v", err)
			}

			switch goos {
			case "linux":
				runner.wants(t,
					"getent passwd 6net",
					"give 6net "+opts.StateDir,
					"systemctl daemon-reload",
					"systemctl enable --now 6net-connector",
				)
			case "darwin":
				// Not bootstrap: launchd refuses to bootstrap a loaded label.
				runner.wants(t, "launchctl print system/io.6net.connector")
			}
		})
	}
}

// A darwin reinstall that has material to stage, on a label launchd already
// holds, boots the label out before it stages anything, waits for launchd to
// have let it go, and bootstraps it after. A kickstart would restart a daemon
// that had run on while its directory was changed.
func TestInstallOnDarwinBootsALoadedLabelOutBeforeItStages(t *testing.T) {
	opts := options(t, "darwin")
	writeUnit(t, opts, unitOf(opts))
	seedEnrollment(t, opts.SourceStateDir)
	runner := &fakeRunner{loaded: true}

	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}
	plist := filepath.Join(opts.Root, "Library", "LaunchDaemons", "io.6net.connector.plist")
	runner.wants(t,
		"launchctl print system/io.6net.connector",
		"launchctl bootout system/io.6net.connector",
		"launchctl print system/io.6net.connector",
		"launchctl bootstrap system "+plist,
	)
}

// A label launchd holds but cannot spawn is not a healthy daemon to leave
// alone: after a binary swap under a job registered with Background Task
// Management, launchd can refuse every respawn ("job state = spawn failed",
// exit 78) until the label is booted out and bootstrapped again. A kickstart
// repeats the refusal, so a reinstall onto an unchanged unit does the bootout
// and bootstrap instead.
func TestInstallOnDarwinRebootstrapsALabelLaunchdCannotSpawn(t *testing.T) {
	opts := options(t, "darwin")
	exchanged(t, opts.StateDir)
	path := writeUnit(t, opts, unitOf(opts))
	runner := &fakeRunner{loaded: true, printed: "system/io.6net.connector = {\n\tstate = spawn scheduled\n\truns = 2151\n\tlast exit code = 78: EX_CONFIG\n\tjob state = spawn failed\n}\n"}
	var out strings.Builder
	opts.Out = &out

	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}
	runner.wants(t,
		"launchctl print system/io.6net.connector",
		"launchctl bootout system/io.6net.connector",
		"launchctl print system/io.6net.connector",
		"launchctl bootstrap system "+path,
	)
	if !strings.Contains(out.String(), "spawn failed") {
		t.Fatalf("output says nothing about the job launchd could not spawn:\n%s", out.String())
	}
}

// The probe is skipped when the unit changed: the bootout before it has
// unloaded the label, so the bootstrap is owed whatever launchd held.
func TestInstallOnDarwinBootstrapsAChangedUnitEvenWhenLoaded(t *testing.T) {
	opts := options(t, "darwin")
	exchanged(t, opts.StateDir)
	path := writeUnit(t, opts, unitOf(opts))
	opts.Interface = true
	runner := &fakeRunner{loaded: true}

	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}
	runner.wants(t,
		"launchctl bootout system/io.6net.connector",
		"launchctl print system/io.6net.connector",
		"launchctl bootstrap system "+path,
		"launchctl kickstart -k system/io.6net.connector",
	)
}

// launchd's bootout returns while the job it stopped is still exiting, and a
// bootstrap in that window fails with exit 5 and leaves the label unloaded:
// no daemon, and nothing to bring one back. On 2026-11-10 a Connector update
// that changed the plist did exactly that to a Mac (T-450). Install waits for
// launchd to let go of the label before bootstrapping it.
func TestInstallOnDarwinWaitsForTheBootedOutJobBeforeBootstrapping(t *testing.T) {
	opts := options(t, "darwin")
	exchanged(t, opts.StateDir)
	path := writeUnit(t, opts, unitOf(opts))
	opts.Interface = true
	runner := &fakeRunner{loaded: true, lingers: 2}

	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}
	runner.wants(t,
		"launchctl bootout system/io.6net.connector",
		"launchctl print system/io.6net.connector",
		"launchctl print system/io.6net.connector",
		"launchctl print system/io.6net.connector",
		"launchctl bootstrap system "+path,
		"launchctl kickstart -k system/io.6net.connector",
	)
}

// `6net join --file` writes the enrollment into the person's state
// directory; the daemon runs against its own. Install is the only moment that
// can carry it across, and an install that does not is an install whose
// service comes up refusing to serve.
func TestInstallMovesTheEnrollmentIntoTheDaemonsStateDir(t *testing.T) {
	opts := options(t, "darwin")
	seedEnrollment(t, opts.SourceStateDir)

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}

	moved, err := (&state.Store{Dir: opts.StateDir}).LoadEnrollment()
	if err != nil {
		t.Fatalf("LoadEnrollment from the daemon's state dir: %v", err)
	}
	if moved != enrollment() {
		t.Fatalf("enrollment = %+v, want %+v", moved, enrollment())
	}

	if _, err := (&state.Store{Dir: opts.SourceStateDir}).LoadEnrollment(); !state.IsNoEnrollment(err) {
		t.Fatalf("the source still holds the enrollment: err = %v", err)
	}

	// One hour of two secrets deserves the same mode it was written with.
	info, err := os.Stat(filepath.Join(opts.StateDir, "enrollment.json"))
	if err != nil {
		t.Fatalf("stat the moved enrollment: %v", err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("moved enrollment is %v, want 0600", info.Mode().Perm())
	}
}

// A preauth key lives ten minutes. If the join did not happen inside them,
// `serve` says to log in again — and the documented recovery is exactly
// `6net join --file` then `sudo connector install`. An install that
// saw the dead material already staged and stopped there would keep the
// corpse, ignore the material the person just earned, and leave the service
// unable to join for good.
func TestInstallReplacesAnExpiredStagedEnrollmentWithTheFreshOne(t *testing.T) {
	opts := options(t, "darwin")
	save(t, opts.StateDir, expiredEnrollment())
	seedEnrollment(t, opts.SourceStateDir)
	var out bytes.Buffer
	opts.Out = &out

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}

	if got := loadEnrollment(t, opts.StateDir); got != enrollment() {
		t.Fatalf("staged enrollment = %+v, want the source's %+v", got, enrollment())
	}
	if _, err := (&state.Store{Dir: opts.SourceStateDir}).LoadEnrollment(); !state.IsNoEnrollment(err) {
		t.Fatalf("the source still holds the enrollment: err = %v", err)
	}
	if !strings.Contains(out.String(), opts.SourceStateDir) {
		t.Fatalf("summary does not say where the fresh enrollment came from:\n%s", out.String())
	}
}

// An expires_at this connector cannot read is material it does not
// understand, and staking the daemon's only join on it is worse than
// replacing it — `serve` refuses on the same reasoning.
func TestInstallReplacesAStagedEnrollmentWhoseExpiryIsUnreadable(t *testing.T) {
	opts := options(t, "darwin")
	unreadable := expiredEnrollment()
	unreadable.ExpiresAt = "in about an hour"
	save(t, opts.StateDir, unreadable)
	seedEnrollment(t, opts.SourceStateDir)

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}

	if got := loadEnrollment(t, opts.StateDir); got != enrollment() {
		t.Fatalf("staged enrollment = %+v, want the source's %+v", got, enrollment())
	}
}

// Dead material and nowhere fresh to take it from is the one case the install
// cannot rescue, so it says which of the two things is wrong and what to run
// — and it says it in the terminal rather than installing a service that will
// say it in a log nobody reads.
func TestInstallRefusesAnExpiredStagedEnrollmentWithNoFreshSource(t *testing.T) {
	opts := options(t, "darwin")
	save(t, opts.StateDir, expiredEnrollment())
	runner := &fakeRunner{}

	err := Install(context.Background(), opts, runner)
	if err == nil {
		t.Fatal("Install with only expired material = nil error, want a refusal")
	}
	for _, want := range []string{"expired", "2026-09-06T10:00:00Z", opts.SourceStateDir, "6net join", "6net join --file"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("Install error = %v, want it to mention %q", err, want)
		}
	}
	if got := loadEnrollment(t, opts.StateDir); got != expiredEnrollment() {
		t.Fatalf("a refused install disturbed the staged material: %+v", got)
	}
	if len(runner.calls) != 0 {
		t.Fatalf("a refused install ran commands: %v", runner.argv())
	}
	if _, err := os.Stat(opts.Root); !os.IsNotExist(err) {
		t.Fatalf("a refused install wrote under %s: %v", opts.Root, err)
	}
}

// A staged enrollment still inside its ten minutes and no newer material
// anywhere is a reinstall, not a re-login: leave it exactly where it is.
func TestInstallLeavesAFreshStagedEnrollmentAlone(t *testing.T) {
	opts := options(t, "darwin")
	seedEnrollment(t, opts.StateDir)

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}

	if got := loadEnrollment(t, opts.StateDir); got != enrollment() {
		t.Fatalf("staged enrollment = %+v, want it untouched %+v", got, enrollment())
	}
}

// The person's state directory can be the daemon's — an install run without
// sudo, or one pointed at itself. There is then nothing to carry across, and a
// handoff that carried anyway would clear the file it had just written.
func TestInstallKeepsAFreshEnrollmentWhenTheSourceIsTheDaemonsOwnDir(t *testing.T) {
	opts := options(t, "darwin")
	opts.SourceStateDir = opts.StateDir
	seedEnrollment(t, opts.StateDir)

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}

	if got := loadEnrollment(t, opts.StateDir); got != enrollment() {
		t.Fatalf("staged enrollment = %+v, want it untouched %+v", got, enrollment())
	}
}

// Both live: the person went and logged in again, on purpose, between the two
// commands. The newer material is the one they meant.
func TestInstallPrefersFreshSourceMaterialOverAFreshStagedOne(t *testing.T) {
	opts := options(t, "darwin")
	stale := enrollment()
	stale.EnrollmentID = "enr_earlier"
	stale.ExpiresAt = "2026-09-06T11:30:00Z"
	save(t, opts.StateDir, stale)
	seedEnrollment(t, opts.SourceStateDir)

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}

	if got := loadEnrollment(t, opts.StateDir); got != enrollment() {
		t.Fatalf("staged enrollment = %+v, want the source's %+v", got, enrollment())
	}
	if _, err := (&state.Store{Dir: opts.SourceStateDir}).LoadEnrollment(); !state.IsNoEnrollment(err) {
		t.Fatalf("the source still holds the enrollment: err = %v", err)
	}
}

// Dead material anywhere is nobody offering this machine anything: an
// exchanged node keeps the identity it earned, both directories are left as
// they are, and the install is a reinstall of the unit.
func TestInstallLeavesBothDirectoriesAloneWhenNothingFreshIsOnOffer(t *testing.T) {
	opts := options(t, "darwin")
	node := exchanged(t, opts.StateDir)
	save(t, opts.StateDir, expiredEnrollment())
	save(t, opts.SourceStateDir, expiredEnrollment())

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}

	if got := loadEnrollment(t, opts.StateDir); got != expiredEnrollment() {
		t.Fatalf("staged enrollment = %+v, want it untouched %+v", got, expiredEnrollment())
	}
	if got := loadEnrollment(t, opts.SourceStateDir); got != expiredEnrollment() {
		t.Fatalf("source enrollment = %+v, want it untouched %+v", got, expiredEnrollment())
	}
	if got, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); err != nil || got != node {
		t.Fatalf("node = %+v (%v), want it untouched %+v", got, err, node)
	}
}

// Fresh material for a machine that already has a node is somebody re-enrolling
// it, and that ends the node the mothership knows. The install will not decide
// it: it names the node that is at stake and what it was not told to do.
func TestInstallRefusesFreshSourceMaterialForANodeThatHasAlreadyExchanged(t *testing.T) {
	opts := options(t, "darwin")
	node := exchanged(t, opts.StateDir)
	seedEnrollment(t, opts.SourceStateDir)
	runner := &fakeRunner{}

	err := Install(context.Background(), opts, runner)
	if err == nil {
		t.Fatal("Install over an identity = nil error, want a refusal")
	}
	for _, want := range []string{node.NodeID, opts.SourceStateDir, "replace the identity"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("Install error = %v, want it to mention %q", err, want)
		}
	}
	if would := wouldReplace(t, err); would.StateDir != opts.StateDir || would.NodeID != node.NodeID || would.Offered != opts.SourceStateDir || would.ExpiresAt != enrollment().ExpiresAt {
		t.Fatalf("the refusal carries %+v, want the directory, the node, where the enrollment is and when it runs out", *would)
	}
	if got, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); err != nil || got != node {
		t.Fatalf("a refused install disturbed the identity: %+v (%v)", got, err)
	}
	if got := loadEnrollment(t, opts.SourceStateDir); got != enrollment() {
		t.Fatalf("a refused install disturbed the source material: %+v", got)
	}
	if len(runner.calls) != 0 {
		t.Fatalf("a refused install ran commands: %v", runner.argv())
	}
	if _, err := os.Stat(opts.Root); !os.IsNotExist(err) {
		t.Fatalf("a refused install wrote under %s: %v", opts.Root, err)
	}
}

// The unattended install: `net_machine_enroll` mints a trio, the recipe exports
// it, and `sudo -E connector install` stages what the environment carries.
// Nobody is at a browser and no directory holds anything.
func TestInstallStagesTheEnrollmentTheEnvironmentCarries(t *testing.T) {
	opts := options(t, "darwin")
	opts.LookupEnv = environment(minted(t))
	var out bytes.Buffer
	opts.Out = &out

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}

	if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
		t.Fatalf("staged enrollment = %+v, want %+v", got, mintedEnrollment())
	}
	for _, want := range []string{"enr_env", "OVERLAY_", opts.StateDir} {
		if !strings.Contains(out.String(), want) {
			t.Fatalf("summary does not say %q:\n%s", want, out.String())
		}
	}
}

// The environment is what an operator states at the moment of the install, and
// the directories hold whatever was left over from before it.
func TestInstallPrefersTheEnvironmentOverBothDirectories(t *testing.T) {
	opts := options(t, "darwin")
	opts.LookupEnv = environment(minted(t))
	save(t, opts.StateDir, enrollment())
	seedEnrollment(t, opts.SourceStateDir)

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}

	if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
		t.Fatalf("staged enrollment = %+v, want the environment's %+v", got, mintedEnrollment())
	}
}

// OVERLAY_EXPIRES_AT is the mint's own answer about its own window, and it is
// carried through unchanged rather than guessed at.
func TestInstallHonoursOverlayExpiresAt(t *testing.T) {
	opts := options(t, "darwin")
	vars := minted(t)
	vars[enroll.VarExpiresAt] = "2026-09-06T11:03:30Z"
	opts.LookupEnv = environment(vars)

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}

	want := mintedEnrollment()
	want.ExpiresAt = "2026-09-06T11:03:30Z"
	if got := loadEnrollment(t, opts.StateDir); got != want {
		t.Fatalf("staged enrollment = %+v, want %+v", got, want)
	}
}

// An expiry nobody can read is the one field the staging decisions are made on,
// so it is a refusal rather than a reason to fall back on ten minutes.
func TestInstallRefusesAnUnreadableOverlayExpiresAt(t *testing.T) {
	opts := options(t, "darwin")
	vars := minted(t)
	vars[enroll.VarExpiresAt] = "in about ten minutes"
	opts.LookupEnv = environment(vars)
	runner := &fakeRunner{}

	err := Install(context.Background(), opts, runner)
	if err == nil {
		t.Fatal("Install with an unreadable expiry = nil error, want a refusal")
	}
	for _, want := range []string{enroll.VarExpiresAt, "in about ten minutes", "RFC 3339"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("Install error = %v, want it to mention %q", err, want)
		}
	}
	if len(runner.calls) != 0 {
		t.Fatalf("a refused install ran commands: %v", runner.argv())
	}
}

// Three variables out of six is a recipe that went wrong, not a machine with no
// nonce. Falling through to the person's directory would install a service on
// material nobody meant it to have — and would say nothing about the export
// that failed.
func TestInstallRefusesAPartialEnvironmentNamingTheMissingVariable(t *testing.T) {
	opts := options(t, "darwin")
	vars := minted(t)
	delete(vars, enroll.VarNonce)
	opts.LookupEnv = environment(vars)
	// There IS material in the person's directory: the refusal has to be about
	// the environment even so.
	seedEnrollment(t, opts.SourceStateDir)
	runner := &fakeRunner{}

	err := Install(context.Background(), opts, runner)
	if err == nil {
		t.Fatal("Install with a partial environment = nil error, want a refusal")
	}
	if !strings.Contains(err.Error(), enroll.VarNonce) {
		t.Fatalf("Install error = %v, want it to name %s", err, enroll.VarNonce)
	}
	if _, err := (&state.Store{Dir: opts.StateDir}).LoadEnrollment(); !state.IsNoEnrollment(err) {
		t.Fatalf("a refused install staged something: err = %v", err)
	}
	if len(runner.calls) != 0 {
		t.Fatalf("a refused install ran commands: %v", runner.argv())
	}
	if _, err := os.Stat(opts.Root); !os.IsNotExist(err) {
		t.Fatalf("a refused install wrote under %s: %v", opts.Root, err)
	}
}

// The environment offering a trio to a machine that already has a node is the
// same refusal as the person's directory offering one, and names the same two
// things.
func TestInstallRefusesTheEnvironmentForAMachineThatAlreadyHasANode(t *testing.T) {
	opts := options(t, "darwin")
	opts.LookupEnv = environment(minted(t))
	node := exchanged(t, opts.StateDir)
	runner := &fakeRunner{}

	err := Install(context.Background(), opts, runner)
	if err == nil {
		t.Fatal("Install over an identity = nil error, want a refusal")
	}
	for _, want := range []string{node.NodeID, "OVERLAY_", "replace the identity"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("Install error = %v, want it to mention %q", err, want)
		}
	}
	if would := wouldReplace(t, err); would.NodeID != node.NodeID || !strings.Contains(would.Offered, "OVERLAY_") {
		t.Fatalf("the refusal carries %+v, want the node and the environment", *would)
	}
	if got, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); err != nil || got != node {
		t.Fatalf("a refused install disturbed the identity: %+v (%v)", got, err)
	}
	if _, err := os.Stat(filepath.Join(opts.StateDir, state.TSNetDir)); err != nil {
		t.Fatalf("a refused install disturbed the tsnet state: %v", err)
	}
	if len(runner.calls) != 0 {
		t.Fatalf("a refused install ran commands: %v", runner.argv())
	}
}

// --replace is the re-enrolment: the node the head no longer holds goes, both
// halves of it, and the machine comes up on the trio it was just handed.
func TestInstallWithReplaceDiscardsTheIdentityAndStagesTheEnvironments(t *testing.T) {
	opts := options(t, "darwin")
	opts.LookupEnv = environment(minted(t))
	opts.ReplaceIdentity = true
	node := exchanged(t, opts.StateDir)
	var out bytes.Buffer
	opts.Out = &out

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install --replace: %v", err)
	}

	if _, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); !state.IsNotEnrolled(err) {
		t.Fatalf("the identity survived --replace: err = %v", err)
	}
	if _, err := os.Stat(filepath.Join(opts.StateDir, state.TSNetDir)); !os.IsNotExist(err) {
		t.Fatalf("the tsnet state survived --replace: %v", err)
	}
	if _, err := (&state.Store{Dir: opts.StateDir}).LoadStatus(); !state.IsNoStatus(err) {
		t.Fatalf("the status snapshot survived --replace: err = %v", err)
	}
	if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
		t.Fatalf("staged enrollment = %+v, want %+v", got, mintedEnrollment())
	}
	// What was discarded and what was staged, both said out loud: this is the
	// only record an operator gets of a node that stopped existing.
	for _, want := range []string{node.NodeID, "discarded", "enr_env"} {
		if !strings.Contains(out.String(), want) {
			t.Fatalf("summary does not say %q:\n%s", want, out.String())
		}
	}
}

// The same, from the other source: a person who logged in again and means this
// machine to come back as a new node.
func TestInstallWithReplaceTakesTheFreshEnrollmentFromThePersonsDirectory(t *testing.T) {
	opts := options(t, "darwin")
	opts.ReplaceIdentity = true
	exchanged(t, opts.StateDir)
	seedEnrollment(t, opts.SourceStateDir)

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install --replace: %v", err)
	}

	if _, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); !state.IsNotEnrolled(err) {
		t.Fatalf("the identity survived --replace: err = %v", err)
	}
	if got := loadEnrollment(t, opts.StateDir); got != enrollment() {
		t.Fatalf("staged enrollment = %+v, want the source's %+v", got, enrollment())
	}
	if _, err := (&state.Store{Dir: opts.SourceStateDir}).LoadEnrollment(); !state.IsNoEnrollment(err) {
		t.Fatalf("the source still holds the enrollment: err = %v", err)
	}
}

// The documented flow is `6net join --file` as the person, then
// `sudo connector install` — and sudo resets HOME. An install that asked
// state.DefaultDir() where the enrollment was would be asking root's config
// directory about a file the person wrote, and would refuse a machine that is
// in fact enrolled. With no flags at all, it finds it.
func TestInstallWithNoFlagsTakesTheEnrollmentFromTheSudoInvoker(t *testing.T) {
	t.Setenv("SIXNET_STATE_DIR", "")
	t.Setenv("SUDO_USER", "alice")

	home := t.TempDir()
	person := filepath.Join(home, "Library", "Application Support", "6net")
	seedEnrollment(t, person)

	opts := options(t, "darwin")
	opts.SourceStateDir = ""
	opts.LookupUser = homes(map[string]string{"alice": home})
	var out bytes.Buffer
	opts.Out = &out

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}

	moved, err := (&state.Store{Dir: opts.StateDir}).LoadEnrollment()
	if err != nil {
		t.Fatalf("LoadEnrollment from the daemon's state dir: %v", err)
	}
	if moved != enrollment() {
		t.Fatalf("enrollment = %+v, want %+v", moved, enrollment())
	}
	if _, err := (&state.Store{Dir: person}).LoadEnrollment(); !state.IsNoEnrollment(err) {
		t.Fatalf("the person's state dir still holds the enrollment: err = %v", err)
	}
	if !strings.Contains(out.String(), person) {
		t.Fatalf("summary does not say where it took the enrollment from:\n%s", out.String())
	}
}

// The default source is the directory state.DefaultDir() would have computed
// for the person who typed sudo — the same precedence, rooted at their home.
func TestSourceStateDirIsTheSudoInvokersConfigDir(t *testing.T) {
	for _, c := range []struct{ goos, xdg, want string }{
		{"darwin", "", "/home/someone/Library/Application Support/6net"},
		// os.UserConfigDir reads $HOME on darwin and ignores XDG_CONFIG_HOME.
		{"darwin", "/xdg", "/home/someone/Library/Application Support/6net"},
		{"linux", "", "/home/someone/.config/6net"},
		{"linux", "/xdg", "/xdg/6net"},
	} {
		t.Run(c.goos+" XDG="+c.xdg, func(t *testing.T) {
			t.Setenv("SIXNET_STATE_DIR", "")
			t.Setenv("XDG_CONFIG_HOME", c.xdg)
			t.Setenv("SUDO_USER", "alice")

			opts := Options{GOOS: c.goos, LookupUser: homes(map[string]string{"alice": "/home/someone"})}
			got, err := sourceStateDir(opts.withDefaults())
			if err != nil {
				t.Fatalf("sourceStateDir: %v", err)
			}
			if got != c.want {
				t.Fatalf("sourceStateDir = %q, want %q", got, c.want)
			}
		})
	}
}

// No sudo, no invoker: the person running the install is the person who logged
// in, and their own state directory is the answer.
func TestSourceStateDirWithoutSudoIsThisAccountsOwn(t *testing.T) {
	t.Setenv("SUDO_USER", "")

	opts := Options{GOOS: "darwin", LookupUser: func(name string) (*user.User, error) {
		t.Fatalf("looked %q up with no $SUDO_USER set", name)
		return nil, nil
	}}
	got, err := sourceStateDir(opts.withDefaults())
	if err != nil {
		t.Fatalf("sourceStateDir: %v", err)
	}
	if want := state.DefaultDir(); got != want {
		t.Fatalf("sourceStateDir = %q, want %q", got, want)
	}
}

// --source-state-dir is the override, and an override that lost to a guess
// would be no override at all.
func TestSourceStateDirPrefersWhatTheFlagSaid(t *testing.T) {
	t.Setenv("SIXNET_STATE_DIR", "/env")
	t.Setenv("SUDO_USER", "alice")

	opts := Options{
		GOOS:           "darwin",
		SourceStateDir: "/explicit",
		LookupUser:     homes(map[string]string{"alice": "/home/someone"}),
	}
	got, err := sourceStateDir(opts.withDefaults())
	if err != nil {
		t.Fatalf("sourceStateDir: %v", err)
	}
	if got != "/explicit" {
		t.Fatalf("sourceStateDir = %q, want /explicit", got)
	}
}

// $SIXNET_STATE_DIR only reaches an install if someone passed it through
// sudo on purpose, so it is a statement of where the enrollment is and it
// outranks the guess made from $SUDO_USER.
func TestSourceStateDirHonoursAnExplicitStateDirEnv(t *testing.T) {
	t.Setenv("SIXNET_STATE_DIR", "/env/6net")
	t.Setenv("SUDO_USER", "alice")

	opts := Options{GOOS: "darwin", LookupUser: homes(map[string]string{"alice": "/home/someone"})}
	got, err := sourceStateDir(opts.withDefaults())
	if err != nil {
		t.Fatalf("sourceStateDir: %v", err)
	}
	if got != "/env/6net" {
		t.Fatalf("sourceStateDir = %q, want /env/6net", got)
	}
}

// A $SUDO_USER this machine has no account for is a question, not a fallback:
// quietly reading root's directory instead would report "not enrolled" about a
// directory nobody was ever going to look in.
func TestInstallRefusesASudoUserItCannotFind(t *testing.T) {
	t.Setenv("SIXNET_STATE_DIR", "")
	t.Setenv("SUDO_USER", "ghost")

	opts := options(t, "darwin")
	opts.SourceStateDir = ""
	opts.LookupUser = homes(map[string]string{"alice": "/home/someone"})
	runner := &fakeRunner{}

	err := Install(context.Background(), opts, runner)
	if err == nil {
		t.Fatal("Install with an unknown $SUDO_USER = nil error, want a refusal")
	}
	for _, want := range []string{"ghost", "SUDO_USER", "--source-state-dir"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("Install error = %v, want it to mention %q", err, want)
		}
	}
	if len(runner.calls) != 0 {
		t.Fatalf("a refused install ran commands: %v", runner.argv())
	}
	if _, err := os.Stat(opts.Root); !os.IsNotExist(err) {
		t.Fatalf("a refused install wrote under %s: %v", opts.Root, err)
	}
}

// A connector that has already exchanged holds its identity in node.json and
// consumed its enrollment long ago. Reinstalling it must not go looking for
// material that is meant to be gone.
func TestInstallLeavesAnAlreadyExchangedNodeAlone(t *testing.T) {
	opts := options(t, "darwin")
	node := state.Node{NodeID: "node_01", NodeCredential: "cred", LastRevision: 7}
	if err := (&state.Store{Dir: opts.StateDir}).SaveNode(node); err != nil {
		t.Fatalf("SaveNode: %v", err)
	}

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}

	loaded, err := (&state.Store{Dir: opts.StateDir}).LoadNode()
	if err != nil {
		t.Fatalf("LoadNode: %v", err)
	}
	if loaded != node {
		t.Fatalf("node = %+v, want %+v", loaded, node)
	}
	if _, err := (&state.Store{Dir: opts.StateDir}).LoadEnrollment(); !state.IsNoEnrollment(err) {
		t.Fatalf("Install invented an enrollment: err = %v", err)
	}
}

// Desk's Update 6net: the bundled connector's `install --interface
// --place-binary` as root through osascript, which sets no $SUDO_USER, and with
// no --source-state-dir. The person's directory is then whatever $HOME names —
// theirs, root's, or none at all — and with an identity in hand, nothing there
// is a reinstall that keeps it. Material left there is refused rather than
// traded for the identity, because Desk never asks for it to be replaced.
func TestRootsReinstallWithoutSudoKeepsTheIdentityWhateverHomeHolds(t *testing.T) {
	t.Setenv("SUDO_USER", "")
	t.Setenv("SIXNET_STATE_DIR", "")
	t.Setenv("XDG_CONFIG_HOME", "")
	rootInstall := func(t *testing.T) (Options, state.Node) {
		opts := options(t, "darwin")
		opts.SourceStateDir = ""
		opts.Euid = func() int { return 0 }
		return opts.withDefaults(), exchanged(t, opts.StateDir)
	}

	for _, home := range []string{"", t.TempDir()} {
		t.Setenv("HOME", home)
		opts, node := rootInstall(t)

		staged, err := settleEnrollment(opts)
		if err != nil || staged != nil {
			t.Fatalf("HOME=%q: settled on %+v, %v; want a reinstall with nothing staged", home, staged, err)
		}
		if got, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); err != nil || got != node {
			t.Fatalf("HOME=%q: the identity moved: %+v (%v)", home, got, err)
		}
	}

	t.Setenv("HOME", t.TempDir())
	opts, node := rootInstall(t)
	seedEnrollment(t, state.DefaultDir())
	_, err := settleEnrollment(opts)
	if err == nil {
		t.Fatal("handoff with material in $HOME's directory = nil error, want the refusal to replace the identity")
	}
	wouldReplace(t, err)
	if got, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); err != nil || got != node {
		t.Fatalf("a refused handoff disturbed the identity: %+v (%v)", got, err)
	}
}

// Installing a service that cannot serve is worse than not installing it: the
// supervisor restarts it forever and the person reads the refusal in a log
// rather than in the terminal they typed it into.
func TestInstallRefusesWhenNothingIsEnrolled(t *testing.T) {
	opts := options(t, "darwin")
	runner := &fakeRunner{}

	err := Install(context.Background(), opts, runner)
	if err == nil {
		t.Fatal("Install with nothing enrolled = nil error, want a refusal")
	}
	if !state.IsNoEnrollment(err) {
		t.Fatalf("Install error = %v, want it to be state.ErrNoEnrollment", err)
	}
	for _, want := range []string{"6net join", "6net join --file"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("Install error = %v, want it to name %q", err, want)
		}
	}
	if len(runner.calls) != 0 {
		t.Fatalf("a refused install ran commands: %v", runner.argv())
	}
	if _, err := os.Stat(opts.Root); !os.IsNotExist(err) {
		t.Fatalf("a refused install wrote under %s: %v", opts.Root, err)
	}
}

func TestInstallRefusesAnUnsupportedPlatform(t *testing.T) {
	opts := options(t, "windows")
	seedEnrollment(t, opts.SourceStateDir)
	runner := &fakeRunner{}

	err := Install(context.Background(), opts, runner)
	if err == nil {
		t.Fatal("Install on windows = nil error, want a refusal")
	}
	for _, want := range []string{"windows", "6net serve", "70"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("Install error = %v, want it to mention %q", err, want)
		}
	}
	if len(runner.calls) != 0 {
		t.Fatalf("a refused install ran commands: %v", runner.argv())
	}
	if _, err := os.Stat(opts.Root); !os.IsNotExist(err) {
		t.Fatalf("a refused install wrote under %s: %v", opts.Root, err)
	}
}

// Uninstall stops the supervision and nothing else. Running it twice is what a
// person does when the first one printed something they did not read.
func TestUninstallStopsTheServiceAndRemovesTheUnitTwice(t *testing.T) {
	opts := options(t, "darwin")
	seedEnrollment(t, opts.SourceStateDir)
	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}

	plist := filepath.Join(opts.Root, "Library", "LaunchDaemons", "io.6net.connector.plist")
	runner := &fakeRunner{}
	var out bytes.Buffer
	opts.Out = &out
	if err := Uninstall(context.Background(), opts, runner); err != nil {
		t.Fatalf("Uninstall: %v", err)
	}

	runner.wants(t, "launchctl bootout system/io.6net.connector", "launchctl print system/io.6net.connector")
	if _, err := os.Stat(plist); !os.IsNotExist(err) {
		t.Fatalf("the unit survived the uninstall: %v", err)
	}
	if !strings.Contains(out.String(), opts.StateDir) {
		t.Fatalf("summary does not say the state directory stays:\n%s", out.String())
	}

	// The identity is not the supervision: uninstalling stops the service, it
	// does not un-enrol the machine.
	if _, err := (&state.Store{Dir: opts.StateDir}).LoadEnrollment(); err != nil {
		t.Fatalf("uninstall took the enrollment with it: %v", err)
	}

	if err := Uninstall(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("second Uninstall: %v", err)
	}
}

// A stop the supervisor refused still finishes the uninstall, as it always
// has, and is returned as a *StopError so a caller that cares can tell.
func TestUninstallReturnsAStopErrorWhenTheStopFails(t *testing.T) {
	opts := options(t, "darwin")
	plist := writeUnit(t, opts, unitOf(opts))
	var out bytes.Buffer
	opts.Out = &out

	// launchd holds the label for as long as it is asked.
	grace(t, 300*time.Millisecond)
	err := Uninstall(context.Background(), opts, &fakeRunner{loaded: true, lingers: 1000, fail: map[string]error{"launchctl": errors.New("Boot-out failed: 5: Input/output error")}})

	var stop *StopError
	if !errors.As(err, &stop) || !strings.Contains(stop.Error(), "Boot-out failed") {
		t.Fatalf("Uninstall = %v, want a StopError carrying the supervisor's answer", err)
	}
	if _, err := os.Stat(plist); !os.IsNotExist(err) {
		t.Fatalf("the unit survived the uninstall: %v", err)
	}
	if !strings.Contains(out.String(), "note: Boot-out failed") {
		t.Fatalf("the note is gone from the summary:\n%s", out.String())
	}
}

// Only an interface unit owes the resolver cleanup.
func TestUnitIsInterfaceReadsTheInstalledUnit(t *testing.T) {
	for _, goos := range []string{"darwin", "linux"} {
		t.Run(goos, func(t *testing.T) {
			opts := options(t, goos)
			if UnitIsInterface(goos, opts.Root, DefaultLabel) {
				t.Fatal("no unit read as an interface unit")
			}
			writeUnit(t, opts, unitOf(opts))
			if UnitIsInterface(goos, opts.Root, DefaultLabel) {
				t.Fatal("a userspace unit read as an interface unit")
			}
			opts.Interface = true
			writeUnit(t, opts, unitOf(opts))
			if !UnitIsInterface(goos, opts.Root, DefaultLabel) {
				t.Fatal("an interface unit did not read as one")
			}
		})
	}
}

func TestUninstallOnLinuxDisablesTheService(t *testing.T) {
	opts := options(t, "linux")
	seedEnrollment(t, opts.SourceStateDir)
	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}

	runner := &fakeRunner{}
	if err := Uninstall(context.Background(), opts, runner); err != nil {
		t.Fatalf("Uninstall: %v", err)
	}
	runner.wants(t, "systemctl stop 6net-connector", "systemctl disable 6net-connector", "systemctl daemon-reload")

	unit := filepath.Join(opts.Root, "etc", "systemd", "system", "6net-connector.service")
	if _, err := os.Stat(unit); !os.IsNotExist(err) {
		t.Fatalf("the unit survived the uninstall: %v", err)
	}
}

// watching is a runner that is told of each command as it is run.
type watching struct {
	fakeRunner
	saw func(argv []string)
}

func (w *watching) Run(ctx context.Context, name string, args ...string) error {
	w.saw(append([]string{name}, args...))
	return w.fakeRunner.Run(ctx, name, args...)
}

// systemd keeps a unit it has loaded until it reads its units again, and one
// that had failed for longer: with the file gone and nothing reread, the name
// still answers as a loaded service. So an uninstall has systemd reread, and
// does it after the file is gone, which is the only order that drops it.
func TestUninstallOnLinuxHasSystemdForgetTheUnit(t *testing.T) {
	install := func(t *testing.T) (Options, string) {
		t.Helper()
		opts := options(t, "linux")
		seedEnrollment(t, opts.SourceStateDir)
		if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
			t.Fatalf("Install: %v", err)
		}
		return opts, filepath.Join(opts.Root, "etc", "systemd", "system", "6net-connector.service")
	}

	t.Run("after the unit's file is removed", func(t *testing.T) {
		opts, unit := install(t)
		there := map[string]bool{}
		runner := &watching{saw: func(argv []string) {
			_, err := os.Stat(unit)
			there[strings.Join(argv, " ")] = err == nil
		}}
		if err := Uninstall(context.Background(), opts, runner); err != nil {
			t.Fatalf("Uninstall: %v", err)
		}
		if !there["systemctl stop 6net-connector"] || !there["systemctl disable 6net-connector"] {
			t.Error("the unit was removed before the service was stopped")
		}
		if gone, ran := there["systemctl daemon-reload"]; !ran || gone {
			t.Errorf("systemd was told to reread while the unit was still there (ran %t)", ran)
		}
	})

	t.Run("when the file was gone already", func(t *testing.T) {
		// A run that removed the file and stopped before the reload, or a
		// client from before it made one.
		opts, unit := install(t)
		if err := os.Remove(unit); err != nil {
			t.Fatal(err)
		}
		runner := &fakeRunner{}
		var out strings.Builder
		opts.Out = &out
		if err := Uninstall(context.Background(), opts, runner); err != nil {
			t.Fatalf("Uninstall: %v", err)
		}
		// Nothing is stopped by its name when no file says what it runs.
		runner.wants(t, "systemctl daemon-reload")
		if !strings.Contains(out.String(), "no service is installed, so nothing was stopped") {
			t.Errorf("an uninstall with no unit does not say so:\n%s", out.String())
		}
	})

	t.Run("when the stop was refused", func(t *testing.T) {
		opts, _ := install(t)
		var out strings.Builder
		opts.Out = &out
		runner := &fakeRunner{fail: map[string]error{"systemctl": errors.New("Failed to connect to bus")}}
		err := Uninstall(context.Background(), opts, runner)
		var stop *StopError
		if !errors.As(err, &stop) || len(stop.Failures) != 1 {
			// The reload that failed is no stop that was refused: what a
			// caller reads in a StopError is that a daemon may still run.
			t.Fatalf("Uninstall = %v, want a StopError for the one stop", err)
		}
		runner.wants(t, "systemctl stop 6net-connector", "systemctl disable 6net-connector", "systemctl daemon-reload")
		if got := strings.Count(out.String(), "note: "); got != 3 {
			t.Errorf("%d notes, want one each for the stop, the disable and the reload:\n%s", got, out.String())
		}
	})

	t.Run("and a reload that fails by itself is a note", func(t *testing.T) {
		opts, unit := install(t)
		var out strings.Builder
		opts.Out = &out
		runner := &only{fails: "daemon-reload"}
		if err := Uninstall(context.Background(), opts, runner); err != nil {
			t.Fatalf("Uninstall = %v, want the reload's failure passed over", err)
		}
		if !strings.Contains(out.String(), "note: ") || !strings.Contains(out.String(), "daemon-reload") {
			t.Errorf("the failed reload was not said:\n%s", out.String())
		}
		if _, err := os.Stat(unit); !os.IsNotExist(err) {
			t.Errorf("the unit survived: %v", err)
		}
	})

	t.Run("launchd has nothing to reread", func(t *testing.T) {
		opts := options(t, "darwin")
		seedEnrollment(t, opts.SourceStateDir)
		if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
			t.Fatalf("Install: %v", err)
		}
		runner := &fakeRunner{loaded: true}
		if err := Uninstall(context.Background(), opts, runner); err != nil {
			t.Fatalf("Uninstall: %v", err)
		}
		runner.wants(t, "launchctl bootout system/io.6net.connector", "launchctl print system/io.6net.connector")
	})
}

// only is a runner that fails the commands with one word among theirs.
type only struct {
	fakeRunner
	fails string
}

func (o *only) Run(ctx context.Context, name string, args ...string) error {
	if err := o.fakeRunner.Run(ctx, name, args...); err != nil {
		return err
	}
	if slices.Contains(args, o.fails) {
		return fmt.Errorf("%s %s: exit status 1", name, strings.Join(args, " "))
	}
	return nil
}

// The launchd label is reverse-DNS and the systemd unit name is not; the
// derivation is what keeps the golden file's name honest.
func TestServiceNameDropsTheReverseDNSPrefix(t *testing.T) {
	for _, c := range []struct{ label, want string }{
		{"io.6net.connector", "6net-connector"},
		{"io.6net.connector.staging", "6net-connector-staging"},
		{"connector", "connector"},
		{"6net.connector", "6net-connector"},
	} {
		if got := serviceName(c.label); got != c.want {
			t.Errorf("serviceName(%q) = %q, want %q", c.label, got, c.want)
		}
	}
}

// --replace is not a wipe. With nothing fresh on offer there is nothing to
// replace the identity with, so the flag does nothing at all and the install is
// the reinstall it would have been without it — a machine left with neither an
// identity nor material to earn one is a machine somebody has to drive to.
func TestInstallWithReplaceAndNothingOnOfferLeavesTheIdentityAlone(t *testing.T) {
	opts := options(t, "darwin")
	opts.ReplaceIdentity = true
	node := exchanged(t, opts.StateDir)
	save(t, opts.SourceStateDir, expiredEnrollment())

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install --replace: %v", err)
	}

	if got, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); err != nil || got != node {
		t.Fatalf("node = %+v (%v), want it untouched %+v", got, err, node)
	}
	if _, err := os.Stat(filepath.Join(opts.StateDir, state.TSNetDir)); err != nil {
		t.Fatalf("--replace with nothing on offer removed the tsnet state: %v", err)
	}
}

// The wreck the flag is really for: a state directory that has lost node.json
// and kept tsnet's node key. That half alone is what a head which has forgotten
// this node answers by asking for an interactive login — the refused rejoin —
// and a join on the new trio would hit the same refusal until it is gone.
func TestInstallWithReplaceClearsATsnetStateLeftWithoutANode(t *testing.T) {
	opts := options(t, "darwin")
	opts.LookupEnv = environment(minted(t))
	opts.ReplaceIdentity = true
	exchanged(t, opts.StateDir)
	if err := (&state.Store{Dir: opts.StateDir}).ClearNode(); err != nil {
		t.Fatal(err)
	}

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install --replace: %v", err)
	}

	if _, err := os.Stat(filepath.Join(opts.StateDir, state.TSNetDir)); !os.IsNotExist(err) {
		t.Fatalf("the stale tsnet state survived --replace: %v", err)
	}
	if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
		t.Fatalf("staged enrollment = %+v, want %+v", got, mintedEnrollment())
	}
}

// A reinstall of the unit alone stages nothing, and restarting a healthy daemon
// for it would drop every connection this machine is carrying for no reason at
// all.
func TestInstallDoesNotRestartADaemonItStagedNothingFor(t *testing.T) {
	opts := options(t, "linux")
	exchanged(t, opts.StateDir)
	runner := &fakeRunner{}
	var out bytes.Buffer
	opts.Out = &out

	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}

	for _, line := range runner.argv() {
		if strings.Contains(line, "restart") || strings.Contains(line, "kickstart") {
			t.Fatalf("a reinstall restarted the daemon: %v", runner.argv())
		}
	}
	if strings.Contains(out.String(), "restarted") {
		t.Fatalf("summary claims a restart that did not happen:\n%s", out.String())
	}
}

func TestUnitInstalledLooksForTheUnitFileUnderRoot(t *testing.T) {
	for _, tc := range []struct {
		goos string
		path string
	}{
		{"darwin", "Library/LaunchDaemons/" + DefaultLabel + ".plist"},
		{"linux", "etc/systemd/system/6net-connector.service"},
	} {
		t.Run(tc.goos, func(t *testing.T) {
			root := t.TempDir()
			if UnitInstalled(tc.goos, root, DefaultLabel) {
				t.Fatalf("UnitInstalled = true with no unit file under %s", root)
			}

			unit := filepath.Join(root, tc.path)
			if err := os.MkdirAll(filepath.Dir(unit), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(unit, []byte("unit"), 0o644); err != nil {
				t.Fatal(err)
			}
			if !UnitInstalled(tc.goos, root, DefaultLabel) {
				t.Fatalf("UnitInstalled = false with %s present", unit)
			}
		})
	}

	if UnitInstalled("plan9", t.TempDir(), DefaultLabel) {
		t.Fatal("UnitInstalled = true on a goos with no supervisor")
	}
}

// placing is an install that copies its own binary to /usr/local/bin under the
// test's root, the way Desk asks for one: the running binary is a file the test
// wrote, so the bytes that land can be checked against it.
func placing(t *testing.T, opts Options, content string) Options {
	t.Helper()
	source := filepath.Join(t.TempDir(), "6net")
	if err := os.WriteFile(source, []byte(content), 0o700); err != nil {
		t.Fatal(err)
	}
	opts.BinaryPath = ""
	opts.PlaceBinary = "/usr/local/bin/6net"
	opts.Executable = func() (string, error) { return source, nil }
	return opts
}

// Desk runs install from inside its own bundle, which the person owns. A root
// daemon started from there is a root daemon that person can rewrite, so the
// binary is copied somewhere root owns and the unit names the copy.
func TestInstallPlaceBinaryCopiesThisBinaryAndRunsTheDaemonFromThere(t *testing.T) {
	opts := placing(t, options(t, "darwin"), "connector v1")
	exchanged(t, opts.StateDir)
	runner := &fakeRunner{}

	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}

	placed := filepath.Join(opts.Root, "usr", "local", "bin", "6net")
	if got := read(t, placed); got != "connector v1" {
		t.Fatalf("placed binary = %q, want the running binary's bytes", got)
	}
	info, err := os.Stat(placed)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o755 {
		t.Fatalf("placed binary mode = %v, want 0755", info.Mode().Perm())
	}

	plist := filepath.Join(opts.Root, "Library", "LaunchDaemons", "io.6net.connector.plist")
	want, err := RenderLaunchd(Unit{
		BinaryPath: "/usr/local/bin/6net",
		StateDir:   opts.StateDir,
		Label:      DefaultLabel,
		LogDir:     opts.LogDir,
	})
	if err != nil {
		t.Fatalf("RenderLaunchd: %v", err)
	}
	if got := read(t, plist); got != want {
		t.Fatalf("plist =\n%s\nwant\n%s", got, want)
	}
}

// Joining again with the same Desk places the same bytes, which is no reason to
// cut a healthy daemon's connections; an updated Desk places new ones, and the
// daemon still running the old binary is restarted onto them.
func TestInstallPlaceBinaryRestartsOnlyWhenTheBytesChanged(t *testing.T) {
	opts := placing(t, options(t, "darwin"), "connector v1")
	exchanged(t, opts.StateDir)
	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("first Install: %v", err)
	}

	var out bytes.Buffer
	opts.Out = &out
	same := &fakeRunner{loaded: true}
	if err := Install(context.Background(), opts, same); err != nil {
		t.Fatalf("second Install: %v", err)
	}
	same.wants(t, "launchctl print system/io.6net.connector")
	if strings.Contains(out.String(), "placed") || strings.Contains(out.String(), "restarted") {
		t.Fatalf("an install placing the same bytes reports a replacement:\n%s", out.String())
	}

	opts = placing(t, opts, "connector v2")
	out.Reset()
	changed := &fakeRunner{loaded: true}
	if err := Install(context.Background(), opts, changed); err != nil {
		t.Fatalf("third Install: %v", err)
	}
	changed.wants(t,
		"launchctl print system/io.6net.connector",
		"launchctl kickstart -k system/io.6net.connector",
	)
	if got := read(t, filepath.Join(opts.Root, "usr", "local", "bin", "6net")); got != "connector v2" {
		t.Fatalf("placed binary = %q, want the new bytes", got)
	}
	if !strings.Contains(out.String(), "placed") {
		t.Fatalf("summary does not report the replacement:\n%s", out.String())
	}
}

// --binary names a connector to supervise where it is; --place-binary copies
// this one. Asked for both, an install would have to pick, so it refuses.
func TestInstallRefusesBinaryWithPlaceBinary(t *testing.T) {
	opts := placing(t, options(t, "darwin"), "connector v1")
	opts.BinaryPath = "/usr/local/bin/6net"
	seedEnrollment(t, opts.SourceStateDir)
	runner := &fakeRunner{}

	err := Install(context.Background(), opts, runner)
	if !errors.Is(err, ErrBinaryAndPlaceBinary) {
		t.Fatalf("Install error = %v, want ErrBinaryAndPlaceBinary", err)
	}
	if len(runner.calls) != 0 {
		t.Fatalf("a refused install ran commands: %v", runner.argv())
	}
	if _, err := os.Stat(opts.Root); !os.IsNotExist(err) {
		t.Fatalf("a refused install wrote under %s: %v", opts.Root, err)
	}
	if _, err := os.Stat(opts.StateDir); !os.IsNotExist(err) {
		t.Fatalf("a refused install staged into %s: %v", opts.StateDir, err)
	}
}

// A root daemon's binary is only as trustworthy as every directory above it:
// whoever can write to one of them can rename the binary away and put their
// own in its place. sshd's StrictModes asks the same of authorized_keys.
func TestTrustedForRootRefusesAnyDirectoryAnotherAccountCanWrite(t *testing.T) {
	root := func(path string, mode fs.FileMode) dirOwner { return dirOwner{path: path, uid: 0, mode: mode} }
	for _, tc := range []struct {
		name    string
		chain   []dirOwner
		refuses string
	}{
		{"all root and 0755", []dirOwner{root("/usr/local/bin", 0o755), root("/usr/local", 0o755), root("/usr", 0o755), root("/", 0o755)}, ""},
		{"a group-writable ancestor", []dirOwner{root("/usr/local/bin", 0o755), root("/usr/local", 0o775), root("/usr", 0o755), root("/", 0o755)}, "/usr/local"},
		{"an other-writable parent", []dirOwner{root("/tmp/bin", 0o757), root("/tmp", 0o755), root("/", 0o755)}, "/tmp/bin"},
		{"a sticky world-writable parent", []dirOwner{root("/tmp", 0o777|fs.ModeSticky), root("/", 0o755)}, "/tmp"},
		{"a symlinked ancestor", []dirOwner{root("/Users/someone/bin", 0o755|fs.ModeSymlink), root("/Users/someone", 0o755), root("/Users", 0o755), root("/", 0o755)}, "/Users/someone/bin"},
		{"a non-root-owned ancestor", []dirOwner{root("/usr/local/bin", 0o755), {path: "/usr/local", uid: 501, mode: 0o755}, root("/usr", 0o755), root("/", 0o755)}, "/usr/local"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			err := trustedForRoot(tc.chain)
			if tc.refuses == "" {
				if err != nil {
					t.Fatalf("trustedForRoot = %v, want nil", err)
				}
				return
			}
			if err == nil {
				t.Fatalf("trustedForRoot = nil, want a refusal naming %s", tc.refuses)
			}
			if !strings.Contains(err.Error(), tc.refuses+":") {
				t.Fatalf("trustedForRoot = %v, want it to name %s", err, tc.refuses)
			}
		})
	}
}

// The directory a binary is placed into may not exist yet; what MkdirAll will
// create is root's, so the chain starts at the first directory that does. The
// chain is the path as written, every parent in turn, with a symlink reported
// as one rather than followed: the unit runs the path as written.
func TestAncestryWalksEveryParentOfThePathAsWritten(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(t.TempDir(), filepath.Join(dir, "link")); err != nil {
		t.Fatal(err)
	}

	chain, err := ancestry(filepath.Join(dir, "link", "usr", "local", "bin"))
	if err != nil {
		t.Fatalf("ancestry: %v", err)
	}
	want := []string{filepath.Join(dir, "link")}
	for p := dir; ; p = filepath.Dir(p) {
		want = append(want, p)
		if p == "/" {
			break
		}
	}
	if len(chain) != len(want) {
		t.Fatalf("chain has %d entries, want %d: %+v", len(chain), len(want), chain)
	}
	for i, p := range want {
		if chain[i].path != p {
			t.Fatalf("chain[%d] = %s, want %s", i, chain[i].path, p)
		}
	}
	if chain[0].mode&fs.ModeSymlink == 0 {
		t.Fatalf("chain[0] = %+v, want it reported as a symlink", chain[0])
	}
	if chain[1].mode&fs.ModeSymlink != 0 || chain[1].uid != uint32(os.Getuid()) {
		t.Fatalf("chain[1] = %+v, want a directory owned by uid %d", chain[1], os.Getuid())
	}
	if last := chain[len(chain)-1]; last.uid != 0 {
		t.Fatalf("chain ends at %+v, want / owned by root", last)
	}
}

// A path left at the target by someone else — here a symlink back into the
// bundle the person owns — is replaced by a file root owns, not mistaken for
// the binary already being in place.
func TestInstallPlaceBinaryReplacesASymlinkAtTheTarget(t *testing.T) {
	opts := placing(t, options(t, "darwin"), "connector v1")
	exchanged(t, opts.StateDir)
	source, err := opts.Executable()
	if err != nil {
		t.Fatal(err)
	}
	placed := filepath.Join(opts.Root, "usr", "local", "bin", "6net")
	if err := os.MkdirAll(filepath.Dir(placed), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(source, placed); err != nil {
		t.Fatal(err)
	}

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}
	info, err := os.Lstat(placed)
	if err != nil {
		t.Fatal(err)
	}
	if !info.Mode().IsRegular() || info.Mode().Perm() != 0o755 {
		t.Fatalf("placed = %v, want a regular 0755 file", info.Mode())
	}
	if got := read(t, placed); got != "connector v1" {
		t.Fatalf("placed binary = %q, want the source's bytes", got)
	}
}

// The unit runs PlaceBinary as written, so it is refused unless it is
// absolute and already clean: a path with a .. in it names a directory the
// ancestry walk did not.
func TestInstallRefusesAPlaceBinaryThatIsNotAbsoluteAndClean(t *testing.T) {
	for _, path := range []string{"usr/local/bin/6net", "/usr/local/../local/bin/6net", "/usr/local/bin/"} {
		t.Run(path, func(t *testing.T) {
			opts := placing(t, options(t, "darwin"), "connector v1")
			opts.PlaceBinary = path
			seedEnrollment(t, opts.SourceStateDir)

			if err := Install(context.Background(), opts, &fakeRunner{}); !errors.Is(err, ErrPlaceBinaryPath) {
				t.Fatalf("Install error = %v, want ErrPlaceBinaryPath", err)
			}
			if _, err := os.Stat(opts.Root); !os.IsNotExist(err) {
				t.Fatalf("a refused install wrote under %s: %v", opts.Root, err)
			}
		})
	}
}

// Run as root, an install whose target sits under a directory anyone can write
// refuses before it writes anything at all.
func TestInstallAsRootRefusesAnUnsafeDirectoryAndWritesNothing(t *testing.T) {
	opts := placing(t, options(t, "darwin"), "connector v1")
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	opts.Root = root
	opts.Euid = func() int { return 0 }
	seedEnrollment(t, opts.SourceStateDir)
	bin := filepath.Join(root, "usr", "local", "bin")
	if err := os.MkdirAll(bin, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(bin, 0o777); err != nil {
		t.Fatal(err)
	}
	runner := &fakeRunner{}

	err = Install(context.Background(), opts, runner)
	if err == nil || !strings.Contains(err.Error(), bin+":") {
		t.Fatalf("Install error = %v, want a refusal naming %s", err, bin)
	}
	if len(runner.calls) != 0 {
		t.Fatalf("a refused install ran commands: %v", runner.argv())
	}
	for _, path := range []string{
		filepath.Join(bin, "6net"),
		filepath.Join(root, "Library"),
		opts.StateDir,
		opts.LogDir,
	} {
		if _, err := os.Lstat(path); !os.IsNotExist(err) {
			t.Fatalf("a refused install wrote %s: %v", path, err)
		}
	}
}

// Material whose ten minutes are gone cannot join anything, so staging it
// would install a unit the supervisor never restarts. The install refuses
// before it stages or writes anything, names the command that earns fresh
// material, and leaves the person's file where it is.
func TestInstallRefusesExpiredSourceMaterial(t *testing.T) {
	opts := options(t, "linux")
	opts.Interface = true
	save(t, opts.SourceStateDir, expiredEnrollment())
	runner := &fakeRunner{}

	err := Install(context.Background(), opts, runner)
	if err == nil {
		t.Fatal("Install with expired source material = nil error, want a refusal")
	}
	for _, want := range []string{"expired at 2026-09-06T10:00:00Z", opts.SourceStateDir, "6net join", "6net join --file"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("Install error = %v, want it to mention %q", err, want)
		}
	}
	if len(runner.calls) != 0 {
		t.Fatalf("a refused install ran commands: %v", runner.argv())
	}
	if _, err := os.Stat(opts.Root); !os.IsNotExist(err) {
		t.Fatalf("a refused install wrote under %s: %v", opts.Root, err)
	}
	if _, err := (&state.Store{Dir: opts.StateDir}).LoadEnrollment(); !state.IsNoEnrollment(err) {
		t.Fatalf("a refused install staged material: err = %v", err)
	}
	if got := loadEnrollment(t, opts.SourceStateDir); got != expiredEnrollment() {
		t.Fatalf("a refused install disturbed the source: %+v", got)
	}
}

// personsBinary is a connector in a directory the test's own account owns,
// which is what `./6net` in a home directory is to root.
func personsBinary(t *testing.T) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "6net")
	if err := os.WriteFile(path, []byte("connector"), 0o755); err != nil {
		t.Fatal(err)
	}
	// Run as root, the file just written is root's, and is no person's
	// binary until it is given to one.
	if os.Geteuid() == 0 {
		if err := os.Chown(path, 65534, 65534); err != nil {
			t.Fatal(err)
		}
	}
	return path
}

// rootsBinary is a binary only root can change.
func rootsBinary(t *testing.T) string {
	t.Helper()
	// Ubuntu may link env to a shared coreutils executable.
	path, err := filepath.EvalSymlinks("/usr/bin/env")
	if err != nil {
		t.Fatal(err)
	}
	return path
}

// A refusal for a directory says what the directory is as `ls -l` shows it:
// /tmp with its kind and its sticky bit, and not as a file everybody may
// write.
func TestARefusedDirectoryIsShownAsItIsListed(t *testing.T) {
	for want, mode := range map[string]fs.FileMode{
		"drwxrwxrwt": fs.ModeDir | fs.ModeSticky | 0o777,
		"drwxrwxrwT": fs.ModeDir | fs.ModeSticky | 0o776,
		"drwxrwsr-x": fs.ModeDir | fs.ModeSetgid | 0o775,
		"drwxrwSr-x": fs.ModeDir | fs.ModeSetgid | 0o765,
		"-rwsrwxr-x": fs.ModeSetuid | 0o775,
		"-rwxrwxr-x": 0o775,
		"drwxrwxr-x": fs.ModeDir | 0o775,
		"lrwxrwxrwx": fs.ModeSymlink | 0o777,
	} {
		if got := listed(mode); got != want {
			t.Errorf("listed(%v) = %q, want %q", mode, got, want)
		}
	}
	err := trustedForRoot([]dirOwner{
		{path: "/tmp/x", uid: 0, mode: fs.ModeDir | 0o755},
		{path: "/tmp", uid: 0, mode: fs.ModeDir | fs.ModeSticky | 0o777},
	})
	if err == nil || !strings.Contains(err.Error(), "/tmp: it is drwxrwxrwt, writable by accounts other than root") {
		t.Fatalf("the refusal for /tmp is %v", err)
	}
}

// asRoots are the installs whose daemon runs as root: every one on macOS, where
// launchd runs a system daemon as root, and one with an interface on Linux.
var asRoots = []struct {
	name, goos string
	iface      bool
}{
	{"an interface daemon on Linux", "linux", true},
	{"an interface daemon on macOS", "darwin", true},
	{"a server's daemon on macOS", "darwin", false},
}

// Run from a path the person can rewrite, a daemon that runs as root is root
// running whatever that person puts there next, so root's install refuses
// before it writes anything and names the way round it that every program has:
// a copy root owns. Not every program has a join, so none is named.
func TestInstallAsRootRefusesARootDaemonOnABinaryRootDoesNotOwn(t *testing.T) {
	for _, tc := range asRoots {
		t.Run(tc.name, func(t *testing.T) {
			opts := options(t, tc.goos)
			opts.Interface = tc.iface
			opts.BinaryPath = personsBinary(t)
			opts.Euid = func() int { return 0 }
			seedEnrollment(t, opts.SourceStateDir)
			runner := &fakeRunner{}

			err := Install(context.Background(), opts, runner)
			if !errors.Is(err, ErrUntrustedBinary) {
				t.Fatalf("Install error = %v, want ErrUntrustedBinary", err)
			}
			for _, want := range []string{opts.BinaryPath, "the daemon this installs runs as root", "pass --place-binary /usr/local/bin/6net to have it run a copy root owns"} {
				if !strings.Contains(err.Error(), want) {
					t.Fatalf("Install error = %v, want it to mention %q", err, want)
				}
			}
			if strings.Contains(err.Error(), "join") {
				t.Fatalf("Install error = %v, want no command that a program may not have", err)
			}
			if len(runner.calls) != 0 {
				t.Fatalf("a refused install ran commands: %v", runner.argv())
			}
			if _, err := os.Stat(opts.Root); !os.IsNotExist(err) {
				t.Fatalf("a refused install wrote under %s: %v", opts.Root, err)
			}
			if _, err := (&state.Store{Dir: opts.StateDir}).LoadEnrollment(); !state.IsNoEnrollment(err) {
				t.Fatalf("a refused install staged material: err = %v", err)
			}
		})
	}
}

// A symlink is refused even when it points at a binary root owns: the unit
// runs the link, and the check would have seen only what it points at today.
// The refusal names the way round it a symlink has that a binary does not.
func TestInstallAsRootRefusesAnInterfaceDaemonOnASymlinkedBinary(t *testing.T) {
	opts := options(t, "linux")
	opts.Interface = true
	opts.BinaryPath = filepath.Join(t.TempDir(), "6net")
	if err := os.Symlink("/usr/bin/env", opts.BinaryPath); err != nil {
		t.Fatal(err)
	}
	opts.Euid = func() int { return 0 }
	seedEnrollment(t, opts.SourceStateDir)
	runner := &fakeRunner{}

	err := Install(context.Background(), opts, runner)
	if !errors.Is(err, ErrUntrustedBinary) {
		t.Fatalf("Install error = %v, want ErrUntrustedBinary", err)
	}
	for _, want := range []string{opts.BinaryPath, "symlink", "pass the path it resolves to", "--place-binary /usr/local/bin/6net"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("Install error = %v, want it to mention %q", err, want)
		}
	}
	if len(runner.calls) != 0 {
		t.Fatalf("a refused install ran commands: %v", runner.argv())
	}
}

// A binary that is not there is not a question of trust: it is reported as
// missing, once, not refused as untrusted.
func TestInstallAsRootReportsAMissingBinaryAsMissing(t *testing.T) {
	opts := options(t, "linux")
	opts.Interface = true
	opts.BinaryPath = filepath.Join(t.TempDir(), "6net")
	opts.Euid = func() int { return 0 }
	seedEnrollment(t, opts.SourceStateDir)
	runner := &fakeRunner{}

	err := Install(context.Background(), opts, runner)
	if !errors.Is(err, fs.ErrNotExist) || errors.Is(err, ErrUntrustedBinary) {
		t.Fatalf("Install error = %v, want a missing binary and no ErrUntrustedBinary", err)
	}
	if !strings.Contains(err.Error(), opts.BinaryPath) || strings.Count(err.Error(), "supervise:") != 1 {
		t.Fatalf("Install error = %v, want it to name the binary under one supervise: prefix", err)
	}
	if len(runner.calls) != 0 {
		t.Fatalf("a refused install ran commands: %v", runner.argv())
	}
}

// The same binary run as itself is fine wherever root's install would not
// question it: a root-owned binary on a root-owned path, a server's daemon on
// Linux (which runs as the service user, not root), and an install that is not
// root's (a test's).
func TestInstallRunsTheBinaryWhereItIsWhenRootHasNothingToFear(t *testing.T) {
	binary := rootsBinary(t)
	for _, tc := range []struct {
		name, goos string
		adjust     func(*Options)
	}{
		{"a binary root owns", "linux", func(o *Options) { o.BinaryPath = binary }},
		{"a binary root owns, on macOS", "darwin", func(o *Options) { o.BinaryPath = binary }},
		{"a binary root owns, for a server's daemon on macOS", "darwin", func(o *Options) { o.Interface, o.BinaryPath = false, binary }},
		{"a server's daemon", "linux", func(o *Options) { o.Interface = false }},
		{"an install that is not root's", "linux", func(o *Options) { o.Euid = func() int { return 1000 } }},
		{"an install that is not root's, of a server's daemon on macOS", "darwin", func(o *Options) { o.Interface, o.Euid = false, func() int { return 1000 } }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			opts := options(t, tc.goos)
			opts.Interface = true
			opts.BinaryPath = personsBinary(t)
			opts.Euid = func() int { return 0 }
			tc.adjust(&opts)
			seedEnrollment(t, opts.SourceStateDir)

			if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
				t.Fatalf("Install: %v", err)
			}
		})
	}
}

// --place-binary is the fix the refusal names, so it is not refused for the
// binary's sake: the copy root owns is what the daemon runs. Root's install
// still asks the placed path's own directories, which under a test's root are
// the test's, and that is the only refusal left.
func TestInstallAsRootWithPlaceBinaryDoesNotAskAfterTheSourceBinary(t *testing.T) {
	for _, tc := range asRoots {
		t.Run(tc.name, func(t *testing.T) {
			opts := placing(t, options(t, tc.goos), "connector v1")
			opts.Interface = tc.iface
			opts.Euid = func() int { return 0 }
			seedEnrollment(t, opts.SourceStateDir)

			err := Install(context.Background(), opts, &fakeRunner{})
			if errors.Is(err, ErrUntrustedBinary) {
				t.Fatalf("Install error = %v, want no question about the binary being placed", err)
			}
			if err == nil || !strings.Contains(err.Error(), "refusing to place the binary under") {
				t.Fatalf("Install error = %v, want only the placed path's own refusal", err)
			}
		})
	}
}

// With no path named, the binary is the program itself, and where it is, with
// its links followed, is what is asked about and what the plist names.
func TestInstallAsRootAsksAboutThisBinaryWhenNoneIsNamed(t *testing.T) {
	for _, tc := range asRoots {
		t.Run(tc.name, func(t *testing.T) {
			link := filepath.Join(t.TempDir(), "link")
			for _, at := range []struct {
				binary  string
				refused bool
			}{{personsBinary(t), true}, {rootsBinary(t), false}} {
				if err := os.Symlink(at.binary, link); err != nil {
					t.Fatal(err)
				}
				opts := options(t, tc.goos)
				opts.Interface, opts.BinaryPath = tc.iface, ""
				opts.Executable = func() (string, error) { return link, nil }
				opts.Euid = func() int { return 0 }
				opts.CheckIngress = func(string) error { return nil }
				seedEnrollment(t, opts.SourceStateDir)
				runner := &fakeRunner{}
				err := Install(t.Context(), opts, runner)
				if got := errors.Is(err, ErrUntrustedBinary); got != at.refused || !at.refused && err != nil {
					t.Errorf("Install of %s = %v, want refused %t", at.binary, err, at.refused)
				}
				if at.refused && err != nil && (!strings.Contains(err.Error(), at.binary) || len(runner.calls) != 0) {
					t.Errorf("the refusal is %v, after %v, want it to name %s and run nothing", err, runner.argv(), at.binary)
				}
				if err := os.Remove(link); err != nil {
					t.Fatal(err)
				}
			}
		})
	}
}

// With a copy to place, no binary is asked about where it stands: neither the
// program that is copied nor what is at the path the copy goes to, which on a
// first install is nothing. What is asked is who can change the directories
// above that path. Here they pass, and the install gets as far as the copy.
func TestInstallAsRootWithPlaceBinaryGoesOnToTheCopy(t *testing.T) {
	// Not there, so what is asked is the directory it would be made in: /.
	const nowhere = "/6net-test-of-a-root-that-is-not-there"
	if _, err := os.Lstat(nowhere); !os.IsNotExist(err) {
		t.Fatalf("%s is there (%v)", nowhere, err)
	}
	noCopy := errors.New("the program is not handed over")
	for _, tc := range asRoots {
		t.Run(tc.name, func(t *testing.T) {
			opts := options(t, tc.goos)
			opts.Root, opts.BinaryPath, opts.PlaceBinary = nowhere, "", "/usr/local/bin/6net-that-is-not-there"
			opts.Interface = tc.iface
			opts.Euid = func() int { return 0 }
			opts.CheckIngress = func(string) error { return nil }
			opts.Executable = func() (string, error) { return "", noCopy }
			seedEnrollment(t, opts.SourceStateDir)
			if err := Install(t.Context(), opts, &fakeRunner{}); !errors.Is(err, noCopy) {
				t.Errorf("Install = %v, want it to end at the copy", err)
			}
		})
	}
}

// The file may be root's alone and still be reached through a directory that
// is not to be trusted. The one every test can find is a link: /bin on a Linux
// that keeps its programs in /usr/bin, and /etc on macOS.
func TestInstallAsRootAsksAboutTheDirectoriesAboveTheBinary(t *testing.T) {
	binary, dir := "", ""
	for _, path := range []string{"/bin/bash", "/bin/dash", "/etc/hosts"} {
		info, err := os.Lstat(path)
		if err == nil && info.Mode().IsRegular() && isLink(filepath.Dir(path)) {
			binary, dir = path, filepath.Dir(path)
			break
		}
	}
	if binary == "" {
		t.Skip("no file of root's behind a linked directory here")
	}
	for _, tc := range asRoots {
		t.Run(tc.name, func(t *testing.T) {
			opts := options(t, tc.goos)
			opts.Interface, opts.BinaryPath = tc.iface, binary
			opts.Euid = func() int { return 0 }
			seedEnrollment(t, opts.SourceStateDir)
			runner := &fakeRunner{}
			err := Install(t.Context(), opts, runner)
			if !errors.Is(err, ErrUntrustedBinary) || !strings.Contains(err.Error(), dir+": it is a symlink") || len(runner.calls) != 0 {
				t.Errorf("Install of %s = %v, after %v, want %s refused and nothing run", binary, err, runner.argv(), dir)
			}
		})
	}
}

// Root reads the person's staged material only out of a real directory only
// its owner can write, only when it is a regular file that same account owns,
// and never through a symlink: a link there would have root read, and then
// remove, whatever file it named. No sudo environment is consulted — Desk
// elevates through osascript, which sets none.
func TestInstallAsRootReadsOnlyThePersonsOwnStagedFile(t *testing.T) {
	rootInstall := func(t *testing.T) Options {
		opts := options(t, "linux")
		opts.Euid = func() int { return 0 }
		return opts
	}
	staged := func(t *testing.T, opts Options) {
		t.Helper()
		if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
			t.Fatalf("Install: %v", err)
		}
		if got := loadEnrollment(t, opts.StateDir); got.EnrollmentID != enrollment().EnrollmentID {
			t.Fatalf("staged %+v, want the person's material", got)
		}
	}
	refused := func(t *testing.T, opts Options, want string) {
		t.Helper()
		err := Install(context.Background(), opts, &fakeRunner{})
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Fatalf("Install error = %v, want one saying %q", err, want)
		}
		if _, err := (&state.Store{Dir: opts.StateDir}).LoadEnrollment(); !state.IsNoEnrollment(err) {
			t.Fatalf("staged something from a refused source: %v", err)
		}
	}

	t.Run("no SUDO_UID: the person's own directory and file are staged", func(t *testing.T) {
		opts := rootInstall(t)
		seedEnrollment(t, opts.SourceStateDir)
		staged(t, opts)
	})

	// Desk's Join: osascript's administrator privileges make the install root
	// with no SUDO_* variables at all, reading the person's 0700 directory and
	// 0600 file.
	t.Run("Desk's osascript elevation is staged", func(t *testing.T) {
		opts := rootInstall(t)
		seedEnrollment(t, opts.SourceStateDir)
		if err := os.Chmod(opts.SourceStateDir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(filepath.Join(opts.SourceStateDir, "enrollment.json"), 0o600); err != nil {
			t.Fatal(err)
		}
		staged(t, opts)
	})

	t.Run("a symlinked file is refused", func(t *testing.T) {
		opts := rootInstall(t)
		elsewhere := t.TempDir()
		seedEnrollment(t, elsewhere)
		if err := os.MkdirAll(opts.SourceStateDir, 0o700); err != nil {
			t.Fatal(err)
		}
		target := filepath.Join(elsewhere, "enrollment.json")
		if err := os.Symlink(target, filepath.Join(opts.SourceStateDir, "enrollment.json")); err != nil {
			t.Fatal(err)
		}
		refused(t, opts, "not a regular file")
		if _, err := os.Stat(target); err != nil {
			t.Fatalf("the file the link named was touched: %v", err)
		}
	})

	t.Run("a symlinked directory is refused", func(t *testing.T) {
		opts := rootInstall(t)
		elsewhere := t.TempDir()
		seedEnrollment(t, elsewhere)
		if err := os.Symlink(elsewhere, opts.SourceStateDir); err != nil {
			t.Fatal(err)
		}
		refused(t, opts, "not a directory")
		if _, err := os.Stat(filepath.Join(elsewhere, "enrollment.json")); err != nil {
			t.Fatalf("the file the link led to was touched: %v", err)
		}
	})

	t.Run("a group-writable directory is refused", func(t *testing.T) {
		opts := rootInstall(t)
		seedEnrollment(t, opts.SourceStateDir)
		if err := os.Chmod(opts.SourceStateDir, 0o770); err != nil {
			t.Fatal(err)
		}
		// Shown as it is listed: a directory, and not a file with those bits.
		refused(t, opts, "accounts other than its owner can write to it (drwxrwx---)")
	})

	t.Run("a FIFO is refused without blocking", func(t *testing.T) {
		opts := rootInstall(t)
		if err := os.MkdirAll(opts.SourceStateDir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := syscall.Mkfifo(filepath.Join(opts.SourceStateDir, "enrollment.json"), 0o600); err != nil {
			t.Fatal(err)
		}
		refused(t, opts, "not a regular file")
	})
}

// A file owned by another account than the directory it sits in is refused —
// root's included, since on macOS a person can hardlink a root-owned file into
// their own directory. A test cannot chown, so the owners are stated.
func TestOwnedByRefusesAFileAnotherAccountThanTheDirectorysOwns(t *testing.T) {
	const person = 501
	if err := ownedBy("enrollment.json", ownedInfo{uid: person}, person); err != nil {
		t.Fatalf("ownedBy the directory's own account = %v, want nil", err)
	}
	for _, uid := range []uint32{0, person + 1} {
		err := ownedBy("enrollment.json", ownedInfo{uid: uid}, person)
		if err == nil || !strings.Contains(err.Error(), "whose directory it is in") {
			t.Fatalf("ownedBy a file of uid %d = %v, want a refusal", uid, err)
		}
	}
}

// ownedInfo is a regular file's metadata naming the owner a test says.
type ownedInfo struct{ uid uint32 }

func (ownedInfo) Name() string       { return "enrollment.json" }
func (ownedInfo) Size() int64        { return 0 }
func (ownedInfo) Mode() fs.FileMode  { return 0o600 }
func (ownedInfo) ModTime() time.Time { return time.Time{} }
func (ownedInfo) IsDir() bool        { return false }
func (i ownedInfo) Sys() any         { return &syscall.Stat_t{Uid: i.uid} }

// CheckPlacement is what `net join` asks before it fetches anything: a
// directory the person owns above the placed path is refused, by metadata
// alone, and root's own directories pass.
func TestCheckPlacementRefusesADirectoryAnotherAccountOwns(t *testing.T) {
	if err := CheckPlacement("/usr/bin/6net-not-there"); err != nil {
		t.Fatalf("CheckPlacement under /usr/bin = %v, want nil", err)
	}
	if os.Getuid() == 0 {
		t.Skip("root owns the temporary directory")
	}
	err := CheckPlacement(filepath.Join(t.TempDir(), "bin", "6net"))
	if err == nil || !strings.Contains(err.Error(), "refusing to place the binary under") {
		t.Fatalf("CheckPlacement under the test's directory = %v, want a refusal", err)
	}
}

// A path the supervisor's unit cannot hold, or will not start a program from,
// is refused by install before anything is written or run: the unit is
// rendered first.
func TestInstallRefusesAPathTheUnitCannotHold(t *testing.T) {
	for _, tc := range []struct {
		name, goos string
		set        func(*Options)
		wants      []string
	}{
		{"a line break in the state directory", "linux", func(o *Options) { o.StateDir = filepath.Join(filepath.Dir(o.StateDir), "new\nline") }, []string{"the state directory", "line break"}},
		{"a line break in the log directory", "linux", func(o *Options) { o.LogDir = filepath.Join(filepath.Dir(o.LogDir), "cr\rhere") }, []string{"the log directory", "line break"}},
		{"a quote in the binary's path", "linux", func(o *Options) { o.BinaryPath = `/opt/"six"/6net` }, []string{"the binary's path", `a double quote (")`}},
		{"an apostrophe in the binary's path", "linux", func(o *Options) { o.BinaryPath = "/opt/it's/6net" }, []string{"the binary's path", "a single quote (')"}},
		{"a backslash in the binary's path", "linux", func(o *Options) { o.BinaryPath = `/opt/back\slash/6net` }, []string{"the binary's path", `a backslash (\)`}},
		{"a dollar sign in the binary's path", "linux", func(o *Options) { o.BinaryPath = "/opt/$x/6net" }, []string{"the binary's path", "a dollar sign ($)"}},
		{"a tab in the binary's path", "linux", func(o *Options) { o.BinaryPath = "/opt/tab\there/6net" }, []string{"the binary's path", `a control character ('\t')`}},
		{"a quote in the path the binary is placed at", "linux", func(o *Options) { o.BinaryPath, o.PlaceBinary = "", "/opt/it's/6net" }, []string{"the binary's path", "a single quote (')"}},
		{"a state directory that is not UTF-8", "linux", func(o *Options) { o.StateDir = filepath.Join(filepath.Dir(o.StateDir), "not\xffutf8") }, []string{"the state directory", "is not UTF-8"}},
		{"a log directory that is not UTF-8", "linux", func(o *Options) { o.LogDir = filepath.Join(filepath.Dir(o.LogDir), "half\xe3\x83") }, []string{"the log directory", "is not UTF-8"}},
		{"a binary's path that is not UTF-8", "linux", func(o *Options) { o.BinaryPath = "/opt/not\xffutf8/6net" }, []string{"the binary's path", "is not UTF-8"}},
		{"a line break in the state directory", "darwin", func(o *Options) { o.StateDir = filepath.Join(filepath.Dir(o.StateDir), "new\nline") }, []string{"the state directory", `a control character in it ('\n')`}},
		{"a tab in the state directory", "darwin", func(o *Options) { o.StateDir = filepath.Join(filepath.Dir(o.StateDir), "tab\there") }, []string{"the state directory", `a control character in it ('\t')`}},
		{"a state directory that is not UTF-8", "darwin", func(o *Options) { o.StateDir = filepath.Join(filepath.Dir(o.StateDir), "not\xffutf8") }, []string{"the state directory", "is not UTF-8"}},
		{"a control character in the binary's path", "darwin", func(o *Options) { o.BinaryPath = "/opt/one\x01/6net" }, []string{"the binary's path", `a control character in it ('\x01')`}},
		{"a log directory that is not UTF-8", "darwin", func(o *Options) { o.LogDir = filepath.Join(filepath.Dir(o.LogDir), "half\xe3\x83") }, []string{"the log directory", "is not UTF-8"}},
	} {
		t.Run(tc.goos+", "+tc.name, func(t *testing.T) {
			opts := options(t, tc.goos)
			tc.set(&opts)
			seedEnrollment(t, opts.SourceStateDir)
			runner := &fakeRunner{}

			err := Install(context.Background(), opts, runner)
			if err == nil {
				t.Fatal("Install = nil, want a refusal")
			}
			for _, want := range tc.wants {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("the refusal does not say %q: %v", want, err)
				}
			}
			if len(runner.calls) != 0 {
				t.Fatalf("Install refused, and ran %v", runner.calls)
			}
			for _, path := range []string{opts.Root, opts.StateDir, opts.LogDir} {
				if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("Install refused, and %q is there: %v", path, err)
				}
			}
		})
	}
}

// Install writes the state directory into the unit by its plain path, however
// it was handed one: that is the path the daemon keeps its identity by, and
// the one a unit is read back as.
func TestInstallWritesTheStateDirectoryByItsPlainPath(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts := options(t, goos)
			plain := opts.StateDir
			opts.StateDir = filepath.Dir(plain) + "/./x/../" + filepath.Base(plain) + "/"
			opts.SourceStateDir = filepath.Dir(opts.SourceStateDir) + "//" + filepath.Base(opts.SourceStateDir) + "/."
			seedEnrollment(t, filepath.Clean(opts.SourceStateDir))

			if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
				t.Fatalf("Install = %v", err)
			}
			got, err := UnitStateDir(asLoaded(opts))
			if err != nil || got != plain {
				t.Fatalf("the unit names %q, %v: want %q", got, err, plain)
			}
			if _, err := os.Lstat(filepath.Join(filepath.Dir(plain), "x")); err == nil {
				t.Fatal("install made the directory the path went through")
			}
			if _, err := os.Stat(filepath.Join(plain, "enrollment.json")); err != nil {
				t.Fatalf("the enrollment was not handed to %s: %v", plain, err)
			}
		})
	}
}

// The directory an install takes the enrollment out of is a state directory
// too, and is a plain path as any other is.
func TestSourceStateDirIsAPlainPath(t *testing.T) {
	opts := Options{GOOS: "linux", StateDir: "/var/lib/6net", SourceStateDir: "/home/alice//.config/x/../6net/"}
	got, err := sourceStateDir(opts.withDefaults())
	if err != nil || got != "/home/alice/.config/6net" {
		t.Fatalf("sourceStateDir = %q, %v, want /home/alice/.config/6net", got, err)
	}
}

// An install on a state directory in /tmp writes a unit with no private
// /tmp, says so, and the unit reads back as that directory. One anywhere
// else keeps its private /tmp and is told nothing.
func TestInstallOnAStateDirectoryInTmpSaysTheServiceHasNoPrivateTmp(t *testing.T) {
	inTmp, err := os.MkdirTemp("/tmp", "sixnet-supervise-test-")
	if err != nil {
		t.Skipf("no /tmp to make a directory in: %v", err)
	}
	t.Cleanup(func() { os.RemoveAll(inTmp) })
	elsewhere := t.TempDir()
	if within(elsewhere, "/tmp") || within(elsewhere, "/var/tmp") {
		// Where the tests' own directories are in /tmp, the root's is too.
		elsewhere = ""
	}
	const says = "the service runs without a private /tmp"

	for _, tc := range []struct {
		name, goos, dir string
		told            bool
	}{
		{"linux, in /tmp", "linux", filepath.Join(inTmp, "state"), true},
		{"linux, elsewhere", "linux", elsewhere, false},
		{"darwin, in /tmp", "darwin", filepath.Join(inTmp, "state-darwin"), false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if tc.dir == "" {
				t.Skip("this machine keeps its temporary directories in /tmp")
			}
			opts := options(t, tc.goos)
			opts.StateDir = filepath.Join(tc.dir, "6net")
			var out bytes.Buffer
			opts.Out = &out
			seedEnrollment(t, opts.SourceStateDir)
			serviceUsers(t, opts)

			if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
				t.Fatalf("Install = %v", err)
			}
			if got := strings.Contains(out.String(), says); got != tc.told {
				t.Fatalf("told %t, want %t:\n%s", got, tc.told, out.String())
			}
			if tc.told && !strings.Contains(out.String(), opts.StateDir) {
				t.Fatalf("the line does not name the state directory:\n%s", out.String())
			}
			p, err := platformFor(opts.withDefaults())
			if err != nil {
				t.Fatal(err)
			}
			unit, err := os.ReadFile(p.unitPath)
			if err != nil {
				t.Fatal(err)
			}
			if tc.goos == "linux" && strings.Contains(string(unit), "\nPrivateTmp=") == tc.told {
				t.Fatalf("PrivateTmp in the unit: %t\n%s", !tc.told, unit)
			}
			if got, err := UnitStateDir(asLoaded(opts)); err != nil || got != opts.StateDir {
				t.Fatalf("the unit reads back as %q, %v", got, err)
			}
		})
	}
}

// A unit a client before this one wrote for a state directory in /tmp has a
// private /tmp in it, and its daemon keeps nothing in the directory it
// names. It is refused, the refusal says to install again, and that puts it
// right.
func TestAUnitWithAPrivateTmpOverItsStateDirectoryIsRefusedUntilInstalledAgain(t *testing.T) {
	inTmp, err := os.MkdirTemp("/tmp", "sixnet-supervise-test-")
	if err != nil {
		t.Skipf("no /tmp to make a directory in: %v", err)
	}
	t.Cleanup(func() { os.RemoveAll(inTmp) })
	opts := options(t, "linux")
	opts.StateDir = filepath.Join(inTmp, "6net")
	seedEnrollment(t, opts.SourceStateDir)
	serviceUsers(t, opts)
	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install = %v", err)
	}
	p, err := platformFor(opts.withDefaults())
	if err != nil {
		t.Fatal(err)
	}
	written, err := os.ReadFile(p.unitPath)
	if err != nil {
		t.Fatal(err)
	}
	older := strings.Replace(string(written), "NoNewPrivileges=true\n", "NoNewPrivileges=true\nPrivateTmp=true\n", 1)
	if older == string(written) {
		t.Fatalf("the unit has no NoNewPrivileges line to put PrivateTmp after:\n%s", written)
	}
	if err := os.WriteFile(p.unitPath, []byte(older), 0o644); err != nil {
		t.Fatal(err)
	}

	got, err := UnitStateDir(asLoaded(opts))
	if err == nil {
		t.Fatalf("UnitStateDir = %q for a unit whose daemon has a /tmp of its own", got)
	}
	for _, want := range []string{"PrivateTmp=yes", opts.StateDir, p.unitPath, "`install` run again, as root, with this state directory writes the unit without PrivateTmp"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("the refusal does not say %q: %v", want, err)
		}
	}
	if runs, err := RunsStateDir(asLoaded(opts)); runs || err == nil {
		t.Fatalf("RunsStateDir = %t, %v", runs, err)
	}

	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install again = %v", err)
	}
	if got, err := UnitStateDir(asLoaded(opts)); err != nil || got != opts.StateDir {
		t.Fatalf("after install again the unit reads back as %q, %v", got, err)
	}
}

// A unit is rendered knowing where its state directory is found as well as
// how it is named: a directory reached through a link into /tmp is in /tmp
// for systemd, whatever its path says.
func TestAUnitKnowsItsStateDirectoryThroughItsLinks(t *testing.T) {
	target, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(target, "link")
	if err := os.Mkdir(filepath.Join(target, "real"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("real", link); err != nil {
		t.Fatal(err)
	}
	opts := options(t, "linux")
	opts.StateDir = filepath.Join(link, "6net")
	u, err := opts.withDefaults().unit()
	if err != nil {
		t.Fatal(err)
	}
	if want := filepath.Join(target, "real", "6net"); u.StateDir != opts.StateDir || u.StateDirFound != want {
		t.Fatalf("the unit is for %q, found at %q: want it found at %q", u.StateDir, u.StateDirFound, want)
	}
	// And the renderer goes by where it is found.
	u.StateDir, u.StateDirFound = "/srv/link/6net", "/var/tmp/real/6net"
	text, err := RenderSystemd(u)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(text, "PrivateTmp") {
		t.Fatalf("a state directory found in /var/tmp was given a private one:\n%s", text)
	}

	opts.StateDir = filepath.Join(target, "real", "6net")
	if u, err = opts.withDefaults().unit(); err != nil || u.StateDirFound != "" {
		t.Fatalf("a directory with no link in its path is found at %q, %v", u.StateDirFound, err)
	}
}

// And knowing where /tmp and /var/tmp lead, when either is itself a link: a
// private /var/tmp is mounted where the link leads, so a state directory
// there would be the daemon's own empty one. `install` writes that unit
// without PrivateTmp, and says so, as it does for a directory named in /tmp,
// and the unit it wrote reads back.
func TestAUnitKnowsWhereTmpLeads(t *testing.T) {
	const says = "the service runs without a private /tmp"
	// By names that are in no /tmp on any machine: the suite's own temporary
	// directories are in /tmp on Linux, where every one of them is a
	// directory the unit is right to give no private /tmp.
	const base = "/sixnet-test-nowhere"
	leads := filepath.Join(base, "realtmp")
	for name, c := range map[string]struct {
		dir     string
		private bool
	}{
		"where /var/tmp leads":         {filepath.Join(leads, "6net"), false},
		"the place it leads to itself": {leads, false},
		"beside where it leads":        {filepath.Join(base, "realtmp.d", "6net"), true},
		"above where it leads":         {base, true},
		"somewhere else":               {filepath.Join(base, "lib", "6net"), true},
	} {
		t.Run(name, func(t *testing.T) {
			opts := options(t, "linux")
			opts.Interface = true
			opts.StateDir = c.dir
			asked := map[string]bool{}
			opts.Found = func(place string) string {
				asked[place] = true
				if place == "/var/tmp" {
					return leads
				}
				return place
			}
			u, err := opts.withDefaults().unit()
			if err != nil {
				t.Fatal(err)
			}
			if !asked["/tmp"] || !asked["/var/tmp"] {
				t.Fatalf("asked where %v lead, and not about both /tmp and /var/tmp", asked)
			}
			unit, err := RenderSystemd(u)
			if err != nil {
				t.Fatal(err)
			}
			if got := strings.Contains(unit, "\nPrivateTmp=true\n"); got != c.private {
				t.Fatalf("PrivateTmp written: %t, want %t\n%s", got, c.private, unit)
			}
		})
	}

	// And `install` itself, on a directory that is there: it asks where
	// both lead, writes the unit without the setting, says so, and the unit
	// reads back.
	t.Run("install says so", func(t *testing.T) {
		real, err := filepath.EvalSymlinks(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		opts := options(t, "linux")
		opts.Interface = true
		opts.StateDir = filepath.Join(real, "realtmp", "6net")
		if err := os.Chmod(real, 0o755); err != nil {
			t.Fatal(err)
		}
		opts.look.top = real
		asked := map[string]bool{}
		opts.Found = func(place string) string {
			asked[place] = true
			if place == "/var/tmp" {
				return filepath.Join(real, "realtmp")
			}
			return place
		}
		var out strings.Builder
		opts.Out = &out
		seedEnrollment(t, opts.SourceStateDir)
		if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
			t.Fatalf("Install = %v", err)
		}
		if !asked["/tmp"] || !asked["/var/tmp"] {
			t.Fatalf("install asked where %v lead, and not about both /tmp and /var/tmp", asked)
		}
		p, err := platformFor(opts.withDefaults())
		if err != nil {
			t.Fatal(err)
		}
		unit, err := os.ReadFile(p.unitPath)
		if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(string(unit), "PrivateTmp") {
			t.Fatalf("PrivateTmp written for a directory where /var/tmp leads:\n%s", unit)
		}
		if !strings.Contains(out.String(), says) {
			t.Fatalf("not told that the service has no private /tmp:\n%s", out.String())
		}
		if got, err := UnitStateDir(asLoaded(opts)); err != nil || got != opts.StateDir {
			t.Fatalf("the unit reads back as %q, %v", got, err)
		}
	})

	// On a machine where neither is a link the unit knows of none.
	opts := options(t, "linux")
	opts.Found = func(place string) string { return place }
	if u, err := opts.withDefaults().unit(); err != nil || len(u.TmpFound) != 0 {
		t.Fatalf("TmpFound = %v, %v", u.TmpFound, err)
	}
}

// Where the overlay ingress filter cannot be installed, an interface install
// for a machine that has yet to join refuses before anything is written: the
// daemon would be refused its first join and exit for good, after the install
// had said it was supervised. The enrollment is left as it was, and the
// refusal names the mode that works.
func TestInstallRefusesAnInterfaceDaemonThatWouldBeRefusedItsFirstJoin(t *testing.T) {
	opts := options(t, "linux")
	opts.Interface = true
	seedEnrollment(t, opts.SourceStateDir)
	var asked []string
	opts.CheckIngress = func(tun string) error {
		asked = append(asked, tun)
		return errors.New("the overlay ingress filter cannot be installed: listing nftables tables: invalid argument")
	}
	runner := &fakeRunner{}

	err := Install(context.Background(), opts, runner)
	if code, _ := exitcodes.Of(err); !errors.Is(err, ErrNoIngressFilter) || code != exitcodes.Usage {
		t.Fatalf("Install = %v (exit %d), want ErrNoIngressFilter as a usage error", err, code)
	}
	for _, want := range []string{"invalid argument", "Nothing was installed and the head was not asked", "6net serve --userspace"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("the refusal does not say %q: %v", want, err)
		}
	}
	if len(asked) != 1 || asked[0] != "6net0" {
		t.Fatalf("the filter was asked about for %q, want 6net0", asked)
	}
	if _, err := os.Stat(filepath.Join(opts.Root, "etc", "systemd", "system", "6net-connector.service")); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("a refused install wrote a unit: %v", err)
	}
	if _, err := os.Stat(opts.StateDir); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("a refused install made the daemon's state directory: %v", err)
	}
	if got := loadEnrollment(t, opts.SourceStateDir); got != enrollment() {
		t.Fatalf("a refused install changed the staged enrollment: %+v", got)
	}
	runner.wants(t)
}

// Nor is one installed for a machine that has yet to join and whose IPv6 cannot be
// used: the install refuses before the filter is asked about and before anything is
// written, and the enrollment stays as it is. A daemon that has its identity
// is installed, and comes up once there is IPv6.
func TestInstallRefusesAFirstJoinWithoutIPv6(t *testing.T) {
	off := func() error { return errors.New("this system's IPv6 cannot be used: disable_ipv6 is set") }
	opts := options(t, "linux")
	opts.Interface, opts.CheckIPv6 = true, off
	opts.CheckIngress = func(string) error { t.Error("the filter was asked about"); return nil }
	seedEnrollment(t, opts.SourceStateDir)
	runner := &fakeRunner{}

	err := Install(t.Context(), opts, runner)
	if code, _ := exitcodes.Of(err); !errors.Is(err, ErrNoIPv6) || code != exitcodes.Usage {
		t.Fatalf("Install = %v (exit %d), want ErrNoIPv6 as a usage error", err, code)
	}
	for _, want := range []string{"disable_ipv6 is set", "Nothing was installed and the head was not asked", "make this system's IPv6 usable and install again", "`6net serve --userspace`"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("the refusal does not say %q: %v", want, err)
		}
	}
	for _, path := range []string{filepath.Join(opts.Root, "etc", "systemd", "system", "6net-connector.service"), opts.StateDir} {
		if _, err := os.Lstat(path); !errors.Is(err, fs.ErrNotExist) {
			t.Errorf("a refused install left %s: %v", path, err)
		}
	}
	if got := loadEnrollment(t, opts.SourceStateDir); got != enrollment() {
		t.Errorf("a refused install changed the staged enrollment: %+v", got)
	}
	runner.wants(t)

	joined := options(t, "linux")
	joined.Interface, joined.CheckIPv6 = true, off
	joined.CheckIngress = func(string) error { return nil }
	exchanged(t, joined.StateDir)
	if err := Install(t.Context(), joined, &fakeRunner{}); err != nil {
		t.Errorf("an install for a node that has joined = %v", err)
	}
	// One that is to join anew in its place has its first join before it.
	joined.ReplaceIdentity = true
	if err := Install(t.Context(), joined, &fakeRunner{}); !errors.Is(err, ErrNoIPv6) {
		t.Errorf("an install that replaces the identity = %v, want ErrNoIPv6", err)
	}
	// Userspace mode asks nothing.
	plain := options(t, "linux")
	plain.CheckIPv6 = func() error { t.Error("IPv6 was asked about for userspace mode"); return nil }
	seedEnrollment(t, plain.SourceStateDir)
	if err := Install(t.Context(), plain, &fakeRunner{}); err != nil {
		t.Errorf("an install in userspace mode = %v", err)
	}
}

// An install that is given no check of IPv6 asks the system, for root alone.
func TestAnInstallAsksTheSystemAboutIPv6ForRootAlone(t *testing.T) {
	wasUID, was := processUID, systemIPv6
	t.Cleanup(func() { processUID, systemIPv6 = wasUID, was })
	off := errors.New("turned off by the test")
	systemIPv6 = func() error { return off }
	check := Options{}.withDefaults().CheckIPv6
	for uid, want := range map[int]error{0: off, 501: nil} {
		processUID = func() int { return uid }
		if err := check(); err != want {
			t.Errorf("for the user %d the check answers %v, want %v", uid, err, want)
		}
	}
}

// A daemon that last ran in interface mode is not refused its start, so its
// install is not refused either: it goes ahead and says the filter is
// missing. What says it ran there is the mode the daemon wrote down, or, where
// there is no mode file, its last status naming the interface.
func TestInstallWarnsForAnInterfaceDaemonThatLastRanInInterfaceMode(t *testing.T) {
	for what, ran := range map[string]func(*state.Store, state.Node){
		"the mode it wrote down": func(store *state.Store, node state.Node) {
			if err := store.SaveMode(state.Mode{Interface: "6net0", NodeID: node.NodeID, At: now}); err != nil {
				t.Fatal(err)
			}
		},
		"no mode file, and its last status": func(store *state.Store, _ state.Node) {
			if err := store.SaveStatus(state.Status{WrittenAt: now, Revision: 7, Interface: "6net0"}); err != nil {
				t.Fatal(err)
			}
		},
	} {
		opts := options(t, "linux")
		ran(&state.Store{Dir: opts.StateDir}, exchanged(t, opts.StateDir))
		opts.Interface = true
		opts.CheckIngress = func(string) error { return errors.New("operation not permitted") }
		var out strings.Builder
		opts.Out = &out

		if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
			t.Fatalf("%s: Install: %v", what, err)
		}
		for _, want := range []string{"WARNING", "operation not permitted", "last ran in interface mode", "6net0", "every interface", "is now supervised"} {
			if !strings.Contains(out.String(), want) {
				t.Errorf("%s: the install does not say %q:\n%s", what, want, out.String())
			}
		}
	}
}

// Having an identity is not having run in interface mode. A daemon that has
// its identity and has been running in userspace mode is not installed onto a
// kernel interface where the filter cannot be: it is refused before anything
// is written, with the command that runs it as it has run until now.
func TestInstallRefusesAnInterfaceDaemonThatRanInUserspaceMode(t *testing.T) {
	type record struct {
		write func(*state.Store, state.Node)
		found string
	}
	for what, ran := range map[string]record{
		"nothing but its identity and a status with no interface": {func(*state.Store, state.Node) {},
			"no mode.json, and status.json names no interface"},
		"the mode it wrote down, over an older status on an interface": {func(store *state.Store, node state.Node) {
			if err := store.SaveStatus(state.Status{WrittenAt: now, Revision: 7, Interface: "6net0"}); err != nil {
				t.Fatal(err)
			}
			if err := store.SaveMode(state.Mode{NodeID: node.NodeID, At: now}); err != nil {
				t.Fatal(err)
			}
		}, "it last came up in userspace mode, on "},
		// A record that is there and cannot be read is not passed over for
		// an older status that names the interface, and the refusal says
		// that this is why.
		"a mode it cannot read, over an older status on an interface": {func(store *state.Store, _ state.Node) {
			if err := store.SaveStatus(state.Status{WrittenAt: now, Revision: 7, Interface: "6net0"}); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(store.Dir, "mode.json"), []byte("{"), 0o600); err != nil {
				t.Fatal(err)
			}
		}, "its last status has it on 6net0, which is not taken in place of a record that is there and unreadable"},
	} {
		opts := options(t, "linux")
		node := exchanged(t, opts.StateDir)
		ran.write(&state.Store{Dir: opts.StateDir}, node)
		opts.Interface = true
		opts.CheckIngress = func(string) error { return errors.New("operation not permitted") }
		var out strings.Builder
		opts.Out = &out
		runner := &fakeRunner{}

		err := Install(context.Background(), opts, runner)
		if code, _ := exitcodes.Of(err); !errors.Is(err, ErrNoIngressFilter) || code != exitcodes.Usage {
			t.Fatalf("%s: Install = %v (exit %d), want ErrNoIngressFilter as a usage error", what, err, code)
		}
		// What the check said, what was found, both remedies in their
		// order, and last the switch that installs it regardless.
		at := -1
		for _, want := range []string{
			"operation not permitted",
			"nothing says io.6net.connector last ran in interface mode: ",
			ran.found,
			"Nothing was installed",
			"If it has run in userspace mode, run it that way, with `6net serve --userspace`",
			"If it did run in interface mode, mend what the check names and install again",
			"`6net install --allow-unfiltered-interface` installs it to start in interface mode without the filter",
		} {
			next := strings.Index(err.Error(), want)
			if next < 0 {
				t.Errorf("%s: the refusal does not say %q: %v", what, want, err)
			} else if next < at {
				t.Errorf("%s: the refusal says %q out of its order: %v", what, want, err)
			}
			at = max(at, next)
		}
		if !strings.HasSuffix(err.Error(), "without the filter") {
			t.Errorf("%s: the switch is not what the refusal names last: %v", what, err)
		}
		if strings.Contains(out.String(), "WARNING") {
			t.Errorf("%s: a refused install warned as one that goes ahead:\n%s", what, out.String())
		}
		if _, err := os.Stat(filepath.Join(opts.Root, "etc", "systemd", "system", "6net-connector.service")); !errors.Is(err, fs.ErrNotExist) {
			t.Fatalf("%s: a refused install wrote a unit: %v", what, err)
		}
		if got, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); err != nil || got != node {
			t.Fatalf("%s: a refused install disturbed the identity: %+v (%v)", what, got, err)
		}
		runner.wants(t)
	}
}

// Where a missing filter is to be fatal, the install is refused where the
// filter could not be installed even for a daemon that last ran in interface
// mode; and where it could, the unit runs the daemon with the same switch.
func TestInstallWithARequiredFilter(t *testing.T) {
	opts := options(t, "linux")
	node := exchanged(t, opts.StateDir)
	if err := (&state.Store{Dir: opts.StateDir}).SaveMode(state.Mode{Interface: "6net0", NodeID: node.NodeID, At: now}); err != nil {
		t.Fatal(err)
	}
	opts.Interface, opts.RequireIngressFilter = true, true
	opts.CheckIngress = func(string) error { return errors.New("operation not permitted") }
	err := Install(context.Background(), opts, &fakeRunner{})
	if code, _ := exitcodes.Of(err); !errors.Is(err, ErrNoIngressFilter) || code != exitcodes.Usage || !strings.Contains(err.Error(), "--require-ingress-filter") {
		t.Fatalf("Install = %v (exit %d), want it refused for the required filter", err, code)
	}
	unit := filepath.Join(opts.Root, "etc", "systemd", "system", "6net-connector.service")
	if _, err := os.Stat(unit); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("a refused install wrote a unit: %v", err)
	}

	opts.CheckIngress = func(string) error { return nil }
	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}
	text, err := os.ReadFile(unit)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(text), "--interface --require-ingress-filter\n") {
		t.Fatalf("the unit does not run the daemon with the switch:\n%s", text)
	}

	// Without it, the unit is as it was.
	plain := options(t, "linux")
	exchanged(t, plain.StateDir)
	plain.Interface = true
	plain.CheckIngress = func(string) error { return nil }
	if err := Install(context.Background(), plain, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}
	text, err = os.ReadFile(filepath.Join(plain.Root, "etc", "systemd", "system", "6net-connector.service"))
	if err != nil || strings.Contains(string(text), "require-ingress-filter") {
		t.Fatalf("a unit installed without the switch has it (%v):\n%s", err, text)
	}
}

// The switch that decides, whatever the record says: an install told to
// starts a daemon that has joined in interface mode without the filter,
// whatever is known of how it last ran. It warns, the unit carries the
// switch, and the install says so. It installs nothing for a machine that has
// yet to join, and is refused beside the switch that says the opposite.
func TestInstallAllowedToStartWithoutTheFilter(t *testing.T) {
	opts := options(t, "linux")
	exchanged(t, opts.StateDir)
	opts.Interface, opts.AllowUnfilteredInterface = true, true
	opts.CheckIngress = func(string) error { return errors.New("operation not permitted") }
	var out strings.Builder
	opts.Out = &out
	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}
	unit := filepath.Join(opts.Root, "etc", "systemd", "system", "6net-connector.service")
	text, err := os.ReadFile(unit)
	if err != nil || !strings.Contains(string(text), "--interface --allow-unfiltered-interface\n") {
		t.Fatalf("the unit does not run the daemon with the switch (%v):\n%s", err, text)
	}
	for _, want := range []string{
		"WARNING: supervise: this system cannot keep overlay traffic to the overlay's own interface: operation not permitted",
		"is installed to start whatever is known of how it last ran (--allow-unfiltered-interface)",
		"WARNING: the unit starts the node in interface mode without the overlay ingress filter where it cannot be installed",
		"the unit does not require the overlay ingress filter (--require-ingress-filter is off)",
		"is now supervised",
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("the install does not say %q:\n%s", want, out.String())
		}
	}

	// Installed again without it, the switch is gone from the unit, and the
	// install says so.
	opts.AllowUnfilteredInterface = false
	opts.CheckIngress = func(string) error { return nil }
	out.Reset()
	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}
	if text, err := os.ReadFile(unit); err != nil || strings.Contains(string(text), "allow-unfiltered-interface") {
		t.Fatalf("a unit installed without the switch has it (%v):\n%s", err, text)
	}
	if !strings.Contains(out.String(), "the unit this replaces had --allow-unfiltered-interface, and this one does not") {
		t.Errorf("the install does not say the switch is gone:\n%s", out.String())
	}

	// A machine that has yet to join is not joined by it.
	first := options(t, "linux")
	first.Interface, first.AllowUnfilteredInterface = true, true
	seedEnrollment(t, first.SourceStateDir)
	first.CheckIngress = func(string) error { return errors.New("operation not permitted") }
	err = Install(context.Background(), first, &fakeRunner{})
	if code, _ := exitcodes.Of(err); !errors.Is(err, ErrNoIngressFilter) || code != exitcodes.Usage || !strings.Contains(err.Error(), "Nothing was installed and the head was not asked") {
		t.Fatalf("a first join told to start without the filter: Install = %v (exit %d), want it refused all the same", err, code)
	}

	// Both switches: refused whether or not the filter could be installed,
	// before the kernel is asked and before anything is written.
	both := options(t, "linux")
	exchanged(t, both.StateDir)
	both.Interface, both.AllowUnfilteredInterface, both.RequireIngressFilter = true, true, true
	both.CheckIngress = func(string) error { t.Error("the kernel was asked"); return nil }
	err = Install(context.Background(), both, &fakeRunner{})
	if code, _ := exitcodes.Of(err); err == nil || code != exitcodes.Usage || !strings.Contains(err.Error(), "and not both") {
		t.Fatalf("both switches: Install = %v (exit %d), want a usage error", err, code)
	}
	if _, err := os.Stat(filepath.Join(both.Root, "etc", "systemd", "system", "6net-connector.service")); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("a refused install wrote a unit: %v", err)
	}
}

// An install says whether the unit it wrote runs the node only behind the
// filter, and says so loudly when it has just replaced a unit that did with
// one that does not: a unit is written whole from the command's flags.
func TestInstallSaysWhetherTheStrictSwitchIsOn(t *testing.T) {
	opts := options(t, "linux")
	exchanged(t, opts.StateDir)
	opts.Interface, opts.RequireIngressFilter = true, true
	opts.CheckIngress = func(string) error { return nil }
	var out strings.Builder
	opts.Out = &out
	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}
	if got := out.String(); !strings.Contains(got, "the unit runs the node only behind the overlay ingress filter (--require-ingress-filter)") || strings.Contains(got, "WARNING") {
		t.Fatalf("an install with the switch says:\n%s", got)
	}

	// The same again: still on, and nothing to warn of.
	out.Reset()
	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}
	if got := out.String(); !strings.Contains(got, "the unit runs the node only behind the overlay ingress filter") || strings.Contains(got, "WARNING") {
		t.Fatalf("a second install with the switch says:\n%s", got)
	}

	// Without the flag: the unit loses it, and the install warns.
	opts.RequireIngressFilter = false
	out.Reset()
	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}
	text, err := os.ReadFile(filepath.Join(opts.Root, "etc", "systemd", "system", "6net-connector.service"))
	if err != nil || strings.Contains(string(text), "require-ingress-filter") {
		t.Fatalf("a unit installed without the switch has it (%v):\n%s", err, text)
	}
	if got := out.String(); !strings.Contains(got, "WARNING: the unit this replaces ran the node only behind the overlay ingress filter (--require-ingress-filter), and this one does not") {
		t.Fatalf("an install that turned the switch off says:\n%s", got)
	}

	// And again without it: off, said plainly, with nothing to warn of.
	out.Reset()
	if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("Install: %v", err)
	}
	if got := out.String(); !strings.Contains(got, "the unit does not require the overlay ingress filter (--require-ingress-filter is off)") || strings.Contains(got, "WARNING") {
		t.Fatalf("an install without the switch says:\n%s", got)
	}

	// A userspace daemon, and one on a system with no such filter, have no
	// switch to speak of.
	for name, set := range map[string]func(*Options){
		"linux, userspace":  func(o *Options) {},
		"darwin, interface": func(o *Options) { o.GOOS, o.Interface = "darwin", true },
	} {
		other := options(t, "linux")
		set(&other)
		exchanged(t, other.StateDir)
		var said strings.Builder
		other.Out = &said
		if err := Install(context.Background(), other, &fakeRunner{}); err != nil {
			t.Fatalf("%s: Install: %v", name, err)
		}
		if strings.Contains(said.String(), "ingress filter") {
			t.Errorf("%s: the install speaks of the filter:\n%s", name, said.String())
		}
	}
}

// Nothing is asked of the kernel for a daemon with no interface, or on a
// system with no such filter.
func TestInstallAsksAboutTheFilterOnlyForALinuxInterface(t *testing.T) {
	for name, set := range map[string]func(*Options){
		"linux, userspace":  func(o *Options) {},
		"darwin, interface": func(o *Options) { o.GOOS, o.Interface = "darwin", true },
	} {
		opts := options(t, "linux")
		set(&opts)
		seedEnrollment(t, opts.SourceStateDir)
		opts.CheckIngress = func(string) error { t.Errorf("%s: the filter was asked about", name); return nil }
		if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
			t.Fatalf("%s: Install: %v", name, err)
		}
	}
}

// An install that is to replace the identity joins the machine again, so it is
// refused as a first join is, whatever mode the node it replaces last ran in.
func TestInstallThatReplacesTheIdentityIsRefusedWithoutTheFilter(t *testing.T) {
	opts := options(t, "linux")
	node := exchanged(t, opts.StateDir)
	store := &state.Store{Dir: opts.StateDir}
	if err := store.SaveMode(state.Mode{Interface: "6net0", NodeID: node.NodeID, At: now}); err != nil {
		t.Fatal(err)
	}
	seedEnrollment(t, opts.SourceStateDir)
	opts.Interface, opts.ReplaceIdentity = true, true
	opts.CheckIngress = func(string) error { return errors.New("operation not permitted") }
	err := Install(context.Background(), opts, &fakeRunner{})
	if code, _ := exitcodes.Of(err); !errors.Is(err, ErrNoIngressFilter) || code != exitcodes.Usage || !strings.Contains(err.Error(), "Nothing was installed and the head was not asked") {
		t.Fatalf("Install = %v (exit %d), want it refused", err, code)
	}
	if kept, err := store.LoadNode(); err != nil || kept.NodeID != node.NodeID {
		t.Errorf("the identity after a refused install: %+v, %v", kept, err)
	}
}
