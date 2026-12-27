// Command 6net runs the standalone network client.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/version"
	"github.com/sho/6net/client/sixnet"
	"golang.org/x/sys/unix"
)

const usage = `6net login [--label NAME] [--accounts-origin URL] [--no-browser]
6net orgs [--json]
6net accept
6net devices [--json]
6net share PORT --org SLUG --kind ssh|desk|api
6net unshare PORT --org SLUG
6net policy get|validate|set|clear --org SLUG [FILE|-]
6net tag set|clear --org SLUG NODE_ID [TAG...]
6net link list|offer|accept|revoke --org SLUG [TARGET]
6net logout
6net join --origin https://control.example [--stage] [--file] PATH|-
6net serve [--userspace [--socks5 ADDR [--socks5-password-file PATH]] [--forward-shares]]
6net status [--json]
6net update [--check] [--pre]
6net net check [--json] [--endpoints]
6net install [--place-binary /usr/local/bin/6net]
6net uninstall
6net leave
6net version

Login signs in to a 6net account and joins this device. Accept reads an invite
link or token from stdin (never as an argument). Logout removes this device in
all organizations and deletes local credentials after confirmation.
Join runs in the foreground. Use --stage then install for a system daemon.
Use a private enrollment file or pipe it on stdin with -. Supply the trusted
control origin separately. Leave revokes this device across ALL organizations.
Status says when the control plane advertises a newer release. Update installs
it once its signed manifest verifies, restarts the service, and puts the old
binary back if the service does not come up; --check only reports.
SIXNET_UPDATE=off silences the notice.
Serve --userspace sets up no routes. With it, --socks5 127.0.0.1:PORT (or
[::1]:PORT, or unix:/absolute/socket) gives programs on this machine a SOCKS5
proxy into 6net and nowhere else, and --forward-shares carries each port this
device shares to the same port on this machine.
State defaults to /var/lib/6net. Override with SIXNET_STATE_DIR.
Accounts origin defaults to https://login.6net.io. Override with SIXNET_ACCOUNTS_ORIGIN.
`

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	code := run(ctx, os.Args[1:], os.Stdin, os.Stdout, os.Stderr)
	stop()
	os.Exit(code)
}

func stateDir(explicit string) string {
	if explicit != "" {
		return explicit
	}
	p := sixnet.DefaultProduct()
	if dir := os.Getenv(p.StateDirEnv); dir != "" {
		return dir
	}
	return p.StateDir
}

func help(out io.Writer, name string, f *flag.FlagSet) int {
	fmt.Fprintln(out, name)
	f.SetOutput(out)
	f.PrintDefaults()
	return 0
}

func run(ctx context.Context, args []string, in io.Reader, out, stderr io.Writer) int {
	return runWithDeps(ctx, args, in, out, stderr, sixnet.Service.CheckOwner, defaultAccountDeps(stderr))
}

func runWithDeps(ctx context.Context, args []string, in io.Reader, out, stderr io.Writer, checkOwner func(sixnet.Service) error, acctDeps accountDeps) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "--help" {
		fmt.Fprint(out, usage)
		return 0
	}
	if len(args) >= 2 && args[0] == "net" && args[1] == "check" {
		return netCheck(args[2:], out, stderr)
	}
	var err error
	if isAccountCommand(args[0]) {
		err = runAccountCommand(ctx, args, in, out, stderr, acctDeps)
	} else {
		err = command(ctx, args, in, out, stderr, checkOwner)
	}
	if err == nil {
		return 0
	}
	fmt.Fprintln(stderr, "6net:", err)
	if code, ok := exitcodes.Of(err); ok {
		return code
	}
	return 1
}

func command(ctx context.Context, args []string, in io.Reader, out, stderr io.Writer, checkOwner func(sixnet.Service) error) error {
	cmd := args[0]
	f := flag.NewFlagSet(cmd, flag.ContinueOnError)
	f.SetOutput(io.Discard)
	var path, origin, dir, place, proxy, proxyPassword string
	var stage, userspace, iface, asJSON, check, pre, shares bool
	bad := exitcodes.Wrap(exitcodes.Usage, errors.New("invalid command or arguments, see 6net --help"))
	switch cmd {
	case "join":
		f.StringVar(&path, "file", "", "private enrollment file or - for stdin")
		f.StringVar(&origin, "origin", "", "trusted origin for device revocation (required)")
		f.BoolVar(&stage, "stage", false, "save enrollment for serve or install")
		f.BoolVar(&userspace, "userspace", false, "run without a system interface")
	case "cleanup":
		f.BoolVar(&iface, "interface", false, "restore system resolver after a daemon exit")
	case "serve", "daemon":
		f.BoolVar(&iface, "interface", false, "use a system interface (default)")
		f.BoolVar(&userspace, "userspace", false, "run without a system interface")
		f.StringVar(&proxy, "socks5", "", "with --userspace: let programs on this machine reach 6net through a SOCKS5 proxy at 127.0.0.1:PORT, [::1]:PORT or unix:/absolute/socket")
		f.StringVar(&proxyPassword, "socks5-password-file", "", "with --socks5: a private file holding the password a program must give, as user 6net")
		f.BoolVar(&shares, "forward-shares", false, "with --userspace: carry each port this device shares to the same port on this machine")
	case "status":
		f.BoolVar(&asJSON, "json", false, "emit JSON")
	case "update":
		f.BoolVar(&check, "check", false, "report whether a newer release exists, and install nothing")
		f.BoolVar(&pre, "pre", false, "install a pre-release too")
	case "install":
		f.StringVar(&place, "place-binary", "", "install a root-owned copy at this absolute path")
	case "leave", "uninstall", "version":
	default:
		return bad
	}
	if cmd != "version" {
		f.StringVar(&dir, "state-dir", "", "device state directory")
	}
	if err := f.Parse(args[1:]); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			help(out, "6net "+cmd, f)
			return nil
		}
		return bad
	}
	if cmd == "join" && f.NArg() == 1 && path == "" {
		path = f.Arg(0)
	} else if f.NArg() != 0 {
		return bad
	}
	if iface && userspace {
		return bad
	}
	p := sixnet.DefaultProduct()
	p.StateDir = stateDir(dir)
	if !filepath.IsAbs(p.StateDir) || filepath.Clean(p.StateDir) == "/" {
		return errors.New("use an absolute, dedicated state directory")
	}
	svc := sixnet.Service{Product: p, Output: stderr}
	c := sixnet.Client{Product: p, Interface: !userspace, Socks5: proxy, Socks5PasswordFile: proxyPassword, ForwardShares: shares}
	switch cmd {
	case "version":
		fmt.Fprintln(out, version.String())
		return nil
	case "status":
		status, err := c.Status()
		if err != nil {
			return err
		}
		if asJSON {
			return json.NewEncoder(out).Encode(status)
		}
		_, err = fmt.Fprint(out, sixnet.RenderStatus(status), updateNotice(status))
		return err
	case "update":
		return update(ctx, out, p, c, check, pre)
	case "cleanup":
		if !iface {
			return bad
		}
		return svc.Cleanup()
	case "install":
		return svc.Install(ctx, place)
	case "uninstall":
		return svc.Uninstall(ctx)
	case "leave":
		if svc.Installed() {
			if err := svc.Uninstall(ctx); err != nil {
				return err
			}
		}
		c.Log = log.New(out, "", 0).Printf
		return c.Leave(ctx)
	}
	// A userspace session does not claim host routes or DNS.
	if !stage && c.Interface {
		if err := checkOwner(svc); err != nil {
			return err
		}
	}
	if cmd == "join" {
		if path == "" || origin == "" {
			return errors.New("join requires --origin and a private file or - for stdin")
		}
		if !stage && svc.Installed() {
			return errors.New("6net already installed, use status or leave")
		}
		if path != "-" {
			file, err := openPrivate(path)
			if err != nil {
				return err
			}
			defer file.Close()
			in = file
		}
		e, err := sixnet.DecodeEnrollment(in, origin)
		if err != nil {
			return err
		}
		if !stage && !userspace && os.Geteuid() != 0 {
			return errors.New("system interface requires root, or use --userspace")
		}
		if err := c.Stage(e); err != nil {
			return err
		}
		if stage {
			fmt.Fprintln(out, "Enrollment staged. Run 6net install or 6net serve before it expires.")
			return nil
		}
	}
	logger := log.New(stderr, "6net: ", log.LstdFlags)
	debug := os.Getenv(p.NetDebugEnv) == "1"
	c.Log = func(format string, args ...any) {
		if debug || !strings.HasPrefix(format, "overlay: ") {
			logger.Printf(format, args...)
		}
	}
	return c.Run(ctx)
}

// Open first, then check that same descriptor. A path supplied by mistake
// might itself contain a secret, so never echo it in a diagnostic.
func openPrivate(path string) (*os.File, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil, errors.New("cannot open private enrollment file")
	}
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 {
		f.Close()
		return nil, errors.New("enrollment must be a private regular file (chmod 600)")
	}
	return f, nil
}
