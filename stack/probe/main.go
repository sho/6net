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
// It holds the state directory for as long as it runs, as the daemon does
// (sixnet.Client.Run). That lock is how a `6net` command tells that a daemon
// is running: `6net login` on a device that is on 6net already leaves the
// enrolment for the daemon to present when the directory is held, and brings
// the node up a second time itself when it is not.
//
// It is not part of the client. stack/run compiles it into the client module
// with `go build -overlay`, so it is built against whichever client and
// engine are under test and nothing in client/ is touched.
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
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/serve"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/sixnet"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	code := run(ctx)
	stop()
	os.Exit(code)
}

func run(ctx context.Context) int {
	var dir, socket, origin, file, hostname, answer, say string
	var leave bool
	flag.StringVar(&dir, "state-dir", "", "device state directory (absolute)")
	flag.StringVar(&socket, "control", "", "unix socket the harness drives this device through")
	flag.StringVar(&origin, "origin", "", "trusted control origin, for a first join")
	flag.StringVar(&file, "file", "", "private enrollment file, for a first join")
	flag.StringVar(&hostname, "hostname", "", "name to join under")
	flag.BoolVar(&leave, "leave", false, "withdraw the device in --state-dir, as `6net leave` does, and stop")
	flag.StringVar(&answer, "answer", "", "be a program on this machine and no device: serve HTTP on this address")
	flag.StringVar(&say, "say", "", "what --answer answers")
	flag.Parse()
	if answer != "" {
		return fail(local(ctx, answer, say))
	}
	if leave && dir != "" {
		return withdraw(ctx, dir)
	}
	if dir == "" || socket == "" || (file == "") != (origin == "") {
		fmt.Fprintln(os.Stderr, "stackprobe: need --state-dir and --control, and --origin with --file")
		return exitcodes.Usage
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
	deps.Join = func(ctx context.Context, env enroll.Env) (serve.Session, error) {
		session, err := join(ctx, env)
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

	return fail(state.Exclusive(dir, func(store *state.Store) error {
		return serve.Run(ctx, serve.Options{StateDir: store.Dir, Hostname: hostname, Product: p}, deps)
	}))
}

// withdraw is `6net leave` without its first step, which is about the
// machine's installed 6net service: the command uninstalls one that uses this
// state directory, and stops there when one uses another. The machine a stack
// runs on may be a 6net device, so the harness never runs the command. This
// calls what the command calls next.
func withdraw(ctx context.Context, dir string) int {
	p := sixnet.DefaultProduct()
	p.StateDir = dir
	c := sixnet.Client{Product: p}
	c.Log = log.New(os.Stdout, "", 0).Printf
	return fail(c.Leave(ctx))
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

	return mux
}
