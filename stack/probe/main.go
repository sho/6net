// Command stackprobe is a 6net device the stack harness can send traffic
// through.
//
// `6net serve --userspace`, as it starts by default, joins the overlay and
// opens no door a test can use: it binds no listener for a shared port and
// gives no program a way to dial out. So this runs the same daemon, serve.Run
// with serve.Default, as `6net serve --userspace` does, and adds a control
// socket beside it that listens on, and dials from, the node the daemon
// brought up. Joining, the exchange, the config channel, presence and what a
// revocation does are the client's own code, unchanged.
//
// The doors the command does have, --socks5 and --forward-shares, are tested
// with the command itself and not with this (scenarios k and l).
//
// One door only a product built on the client has: --forward, which carries
// the one service the control plane marks to a socket on this machine, as a
// runner's host does (client/internal/forward). It is the daemon's own option
// (serve.Options.Forward), set here as such a product sets it, and the program
// behind the socket is this command again with --door (scenario w).
//
// It holds the state directory for as long as it runs, as the daemon does
// (sixnet.Client.Run), and with it the lock that says a daemon takes
// enrolments. Those are how a `6net` command tells that a daemon is running:
// `6net login` on a device that is on 6net already leaves the enrolment for
// the daemon to present when both are held, and brings the node up a second
// time itself when the directory is free.
//
// It is not part of the client. stack/run compiles it, this file and
// streams.go, into the client module with `go build -overlay`, so it is built
// against whichever client and engine are under test and nothing in client/
// is touched.
package main

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/serve"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise/systemdtest"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/sixnet"
	"github.com/sho/6net/client/sixnet/supervise"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	code := run(ctx)
	stop()
	os.Exit(code)
}

func run(ctx context.Context) int {
	var dir, socket, origin, file, hostname, answer, say, lease, name, streams, carries, door string
	var leave, writeUnit bool
	var serviceRoot, ask string
	var every time.Duration
	flag.StringVar(&dir, "state-dir", "", "device state directory (absolute)")
	flag.StringVar(&socket, "control", "", "unix socket the harness drives this device through")
	flag.StringVar(&origin, "origin", "", "trusted control origin, for a first join")
	flag.StringVar(&file, "file", "", "private enrollment file, for a first join")
	flag.StringVar(&hostname, "hostname", "", "name to join under")
	flag.BoolVar(&leave, "leave", false, "withdraw the device in --state-dir, as `6net leave` does, and stop")
	flag.StringVar(&serviceRoot, "service-root", "", "a directory that stands for / where the machine's installed service is looked for")
	flag.BoolVar(&writeUnit, "write-unit", false, "write under --service-root the unit `6net install` writes for --state-dir, start nothing, and stop")
	flag.StringVar(&answer, "answer", "", "be a program on this machine and no device: serve HTTP on this address")
	flag.StringVar(&say, "say", "", "what --answer answers")
	flag.StringVar(&lease, "lease", "", "be a program on this machine and no device: hold a stream through the gateway lease this file asks for")
	flag.StringVar(&name, "name", "", "the name of --lease's stream")
	flag.StringVar(&streams, "streams", "", "the directory --lease's or --door's end of the stream is written to")
	flag.StringVar(&carries, "forward", "", "carry the one service of this kind that the control plane marks to this socket, for the home organization's gateway or the named one's: <kind>[@<organization>]=<socket>")
	flag.StringVar(&door, "door", "", "be a program on this machine and no device: accept streams on this unix socket, as the program behind a door")
	flag.StringVar(&ask, "ask", "", "be a program on this machine and no device: ask this URL again and again, with no credential, until stopped")
	flag.DurationVar(&every, "every", 20*time.Millisecond, "how long --ask waits between one answer and its next question")
	flag.Parse()
	if answer != "" {
		return fail(local(ctx, answer, say))
	}
	if ask != "" {
		return fail(asking(ctx, ask, every))
	}
	if lease != "" {
		return fail(leased(ctx, lease, name, streams))
	}
	if door != "" {
		return fail(behind(ctx, door, streams))
	}
	if writeUnit && dir != "" && serviceRoot != "" {
		return fail(writeUnitUnder(serviceRoot, dir))
	}
	if leave && dir != "" {
		return withdraw(ctx, dir, serviceRoot)
	}
	if dir == "" || socket == "" || (file == "") != (origin == "") {
		fmt.Fprintln(os.Stderr, "stackprobe: need --state-dir and --control, and --origin with --file")
		return exitcodes.Usage
	}

	// Read as `serve --forward` reads it, before anything is joined.
	var forwards sixnet.ForwardSpec
	if carries != "" {
		spec, err := sixnet.ParseForward(carries)
		if err != nil {
			return fail(err)
		}
		forwards = spec
	}

	p := sixnet.DefaultProduct()
	p.StateDir = dir
	if file != "" {
		if err := stage(p, file, origin); err != nil {
			return fail(err)
		}
	}

	logger := log.New(os.Stderr, "6net: ", log.LstdFlags)
	debug := os.Getenv(p.NetDebugEnv) == "1"
	logf := func(format string, args ...any) {
		if debug || !strings.HasPrefix(format, "overlay: ") {
			logger.Printf(format, args...)
		}
	}

	// The one thing added to the daemon: keep hold of the node it joins with.
	var node atomic.Pointer[tsnode.Node]
	deps := serve.Default(logf)
	join := deps.Join
	deps.Join = func(ctx context.Context, env enroll.Env, noAddress func(context.Context) bool) (serve.Session, error) {
		// And one thing the daemon has no flag for: a node told to leave a
		// connection open when access to it is withdrawn, as a program that
		// uses the library can tell it.
		env.LeaveWithdrawnOpen = os.Getenv("STACK_LEAVE_WITHDRAWN_OPEN") == "1"
		session, err := join(ctx, env, noAddress)
		if err == nil {
			node.Store(session.Node)
		}
		return session, err
	}

	_ = os.Remove(socket)
	listener, err := net.Listen("unix", socket)
	if err != nil {
		return fail(err)
	}
	defer os.Remove(socket)
	control := &http.Server{Handler: handler(&node)}
	go control.Serve(listener)
	defer control.Close()

	// Held as the daemon holds it, and by the same name: the path is made
	// plain by the client's own code before the directory is taken, as
	// `6net serve` has it made plain before anything else. A path given with
	// `x/..` in it is then the directory beside x for the lock, the identity
	// and the unit alike (scenario n starts a device by such a path).
	return fail(state.Exclusive(p.Resolve().StateDir, func(store *state.Store) error {
		// And it says that it takes an enrolment a command leaves, as the
		// daemon does for as long as it holds the directory: a command
		// leaves one only for a program that says so.
		// A client older than that lock (--client-ref) has none to take,
		// and its commands ask for none.
		if watch, ok := any(store).(interface{ LockWatch() (func(), error) }); ok {
			release, err := watch.LockWatch()
			if err != nil {
				return err
			}
			defer release()
		}
		return serve.Run(ctx, serve.Options{StateDir: store.Dir, Hostname: hostname, Product: p, Forward: forwards}, deps)
	}))
}

// withdraw is `6net leave` on a machine whose installed service, if it has
// one, is the unit under root.
//
// The command looks at the machine's own service first, and the harness never
// runs it: the machine a stack runs on may be a 6net device itself. So the
// service here is a unit file in a directory of the run's, written by
// writeUnitUnder, and read by the client's own code (supervise.RunsStateDir).
// What is done about it is the client's own decision too (sixnet.Release),
// and then the device is withdrawn as the command withdraws it
// (sixnet.Departure.Leave): the directory is opened once, as the command
// opens it, and the service is asked about what was opened. With no root
// there is no service to look at, and only the last of those is done.
//
// Nothing is ever uninstalled. A unit that names the directory being left is
// one the command would stop and remove, and here that is refused, which is
// how a scenario sees that the decision was to uninstall.
func withdraw(ctx context.Context, dir, root string) int {
	p := sixnet.DefaultProduct()
	p.StateDir = dir
	c := sixnet.Client{Product: p}
	c.Log = log.New(os.Stdout, "", 0).Printf
	// The directory is opened once, as the command opens it, and the
	// service is asked about what was opened.
	departure := c.Depart()
	defer departure.Close()
	if root != "" {
		held, absent := departure.Directory()
		if _, err := sixnet.Release(ctx, departure, pretended{root: root, product: p, held: held, absent: absent}, os.Stdout); err != nil {
			return fail(err)
		}
	}
	return fail(departure.Leave(ctx))
}

// pretended is a machine's installed service that exists only as a unit file
// under root, asked about the state directory a departure holds.
type pretended struct {
	root    string
	product sixnet.ProductConfig
	held    os.FileInfo
	absent  bool
}

func (s pretended) Installed() bool {
	return supervise.UnitInstalled(runtime.GOOS, s.root, s.product.Label)
}

// unit is the service's unit as the client reads it. On Linux the client
// also asks systemd what it runs, and no systemd has loaded a unit that is a
// file under a directory of the run's: what answers is a systemd that has
// loaded that file just as it is written (systemdtest.AsWritten).
func (s pretended) unit() supervise.Options {
	return supervise.Options{Product: s.product, Root: s.root, Show: systemdtest.AsWritten(s.root), Held: s.held, Absent: s.absent}
}

func (s pretended) Supervises() (bool, error) {
	if !s.Installed() {
		return false, supervise.NoUnitElsewhere(s.unit())
	}
	return supervise.RunsStateDir(s.unit())
}

func (s pretended) Uninstall(context.Context) error {
	return errors.New("the installed service runs on this state directory and would be uninstalled: the harness uninstalls nothing")
}

// writeUnitUnder writes the unit `6net install` writes for a daemon on dir,
// where this machine's supervisor keeps it, under root. It is rendered by the
// client, so it is the file the client will later be asked to read.
func writeUnitUnder(root, dir string) error {
	p := sixnet.DefaultProduct()
	// The path made plain, as install makes it before it writes a unit.
	unit := supervise.Unit{Product: p, BinaryPath: "/usr/local/bin/6net", StateDir: filepath.Clean(dir), Label: p.Label, LogDir: p.LogDir, Interface: true}
	var path, text string
	var err error
	switch runtime.GOOS {
	case "darwin":
		path = filepath.Join(root, "Library/LaunchDaemons", p.Label+".plist")
		text, err = supervise.RenderLaunchd(unit)
	default:
		path = filepath.Join(root, "etc/systemd/system/6net-connector.service")
		text, err = supervise.RenderSystemd(unit)
	}
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	return os.WriteFile(path, []byte(text), 0o644)
}

// local is a program on this machine that knows nothing of 6net: what a port
// shared by a device with no interface is carried to.
func local(ctx context.Context, address, say string) error {
	listener, err := net.Listen("tcp", address)
	if err != nil {
		return err
	}
	server := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		io.WriteString(w, say)
	})}
	go func() {
		<-ctx.Done()
		server.Close()
	}()
	if err := server.Serve(listener); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

// asking is a program on this machine that holds no credential and asks one
// URL until it is stopped: one question at a time, with a wait of --every after
// each answer. It says when it is first told to slow down (429), and when it is
// stopped it says how often it was given each answer.
func asking(ctx context.Context, url string, every time.Duration) error {
	client := &http.Client{Timeout: 3 * time.Second}
	answers := map[string]int{}
	slowed := false
	for ctx.Err() == nil {
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
		if err != nil {
			return err
		}
		answer := "none"
		if response, err := client.Do(request); err == nil {
			io.Copy(io.Discard, response.Body)
			response.Body.Close()
			answer = fmt.Sprint(response.StatusCode)
			if response.StatusCode == http.StatusTooManyRequests && !slowed {
				slowed = true
				fmt.Println("refused")
			}
		}
		answers[answer]++
		select {
		case <-ctx.Done():
		case <-time.After(every):
		}
	}
	for _, answer := range []string{"200", "401", "404", "409", "429", "none"} {
		fmt.Printf("answered %s %d\n", answer, answers[answer])
		delete(answers, answer)
	}
	for answer, times := range answers {
		fmt.Printf("answered %s %d\n", answer, times)
	}
	return nil
}

// fail turns the daemon's error into the exit code `6net` gives for it.
func fail(err error) int {
	if err == nil {
		return exitcodes.OK
	}
	fmt.Fprintln(os.Stderr, "6net:", err)
	if code, ok := exitcodes.Of(err); ok {
		return code
	}
	return 1
}

func stage(p sixnet.ProductConfig, file, origin string) error {
	f, err := os.Open(file)
	if err != nil {
		return errors.New("cannot open the enrollment file")
	}
	defer f.Close()
	e, err := sixnet.DecodeEnrollment(f, origin)
	if err != nil {
		return err
	}
	return sixnet.Client{Product: p}.Stage(e)
}

// handler is what the harness asks of the device:
//
//	GET  /addresses                   the overlay addresses the node holds
//	GET  /paths                       how the node reaches each peer: direct, or by which relay
//	POST /listen?addr=A&port=P&say=T  serve HTTP on A:P of the overlay, answering T
//	GET  /fetch?from=A&to=[B]:P       GET http://[B]:P/ over the overlay from A
//	POST /verify?from=A&to=[B]:P      a TLS handshake with B:P from A, checked against the roots in the body
//
// /fetch answers 200 with the body the peer sent, or 502 with why not. It
// gives up after timeout=, four seconds unless said.
//
// The two that hold a stream open, /streams and /stream, are in streams.go.
//
// /verify is what control/README.md has an operator do with openssl s_client
// to see which root signed the certificate a gateway serves: the roots are
// PEM, and the certificate has to verify under them alone, for the address
// dialled, as the client's own hop to the gateway checks it. It answers 200
// with the SHA-256 of the root the chain ended at, or 502 with why not.
func handler(node *atomic.Pointer[tsnode.Node]) http.Handler {
	mux := http.NewServeMux()
	up := func(w http.ResponseWriter) *tsnode.Node {
		n := node.Load()
		if n == nil {
			http.Error(w, "not joined yet", http.StatusServiceUnavailable)
		}
		return n
	}

	mux.HandleFunc("GET /addresses", func(w http.ResponseWriter, r *http.Request) {
		n := up(w)
		if n == nil {
			return
		}
		addresses, err := n.Addresses(r.Context())
		if err != nil {
			http.Error(w, err.Error(), http.StatusServiceUnavailable)
			return
		}
		json.NewEncoder(w).Encode(addresses)
	})

	mux.HandleFunc("GET /paths", func(w http.ResponseWriter, r *http.Request) {
		n := up(w)
		if n == nil {
			return
		}
		seen, err := n.Status(r.Context())
		if err != nil {
			http.Error(w, err.Error(), http.StatusServiceUnavailable)
			return
		}
		json.NewEncoder(w).Encode(seen.PeerPaths)
	})

	mux.HandleFunc("POST /listen", func(w http.ResponseWriter, r *http.Request) {
		n := up(w)
		if n == nil {
			return
		}
		at, err := netip.ParseAddrPort(net.JoinHostPort(r.FormValue("addr"), r.FormValue("port")))
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		ln, err := n.Listen(at.Addr(), at.Port())
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		say := r.FormValue("say")
		go http.Serve(ln, http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			io.WriteString(w, say)
		}))
	})

	mux.HandleFunc("GET /fetch", func(w http.ResponseWriter, r *http.Request) {
		n := up(w)
		if n == nil {
			return
		}
		from, err := netip.ParseAddr(r.FormValue("from"))
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		to, err := netip.ParseAddrPort(r.FormValue("to"))
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		timeout, err := time.ParseDuration(r.FormValue("timeout"))
		if err != nil {
			timeout = 4 * time.Second
		}
		ctx, cancel := context.WithTimeout(r.Context(), timeout)
		defer cancel()
		client := &http.Client{Transport: &http.Transport{
			DisableKeepAlives: true,
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return n.DialBound(ctx, from, to)
			},
		}}
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, "http://"+to.String()+"/", nil)
		resp, err := client.Do(req)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		io.Copy(w, io.LimitReader(resp.Body, 4096))
	})

	mux.HandleFunc("POST /verify", func(w http.ResponseWriter, r *http.Request) {
		n := up(w)
		if n == nil {
			return
		}
		from, err := netip.ParseAddr(r.FormValue("from"))
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		to, err := netip.ParseAddrPort(r.FormValue("to"))
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		pem, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		roots := x509.NewCertPool()
		if !roots.AppendCertsFromPEM(pem) {
			http.Error(w, "no certificate in the roots given", http.StatusBadRequest)
			return
		}
		ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
		defer cancel()
		conn, err := n.DialBound(ctx, from, to)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		defer conn.Close()
		session := tls.Client(conn, &tls.Config{RootCAs: roots, ServerName: to.Addr().String()})
		if err := session.HandshakeContext(ctx); err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		chain := session.ConnectionState().VerifiedChains[0]
		sum := sha256.Sum256(chain[len(chain)-1].Raw)
		io.WriteString(w, hex.EncodeToString(sum[:]))
	})

	streamHandlers(mux, node)
	return mux
}
