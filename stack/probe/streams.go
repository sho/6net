// A TCP stream held open, for the scenarios that are about what happens to a
// connection that is open already when access to it is withdrawn.
//
// A request, as /fetch makes one, is a new connection each time, and says
// only whether a connection can be opened now. A held stream is opened once.
// Each end then sends a line a second and counts the lines that arrive, and
// writes what it sees to a file of its own as it happens: the last line, the
// longest it went without one, and the first error of reading and of writing
// with the time of each. The file
// is how a scenario tells a stream that flows from one that has gone quiet
// with neither end told, and from one that was closed, and when.
//
// A file and not an answer on the socket, because an end may be a device
// whose daemon has stopped by the time it is asked, or a program on this
// machine that has no socket.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
)

// streamEnd is one end of one stream, as its file has it. The times are
// seconds since 1970, to the millisecond.
type streamEnd struct {
	Name     string  `json:"name"`
	Side     string  `json:"side"` // "dial" or "listen"
	Local    string  `json:"local"`
	Remote   string  `json:"remote"`
	OpenedAt float64 `json:"opened_at"`
	// Rx and Tx count the lines that arrived and the lines sent.
	Rx       int64   `json:"rx"`
	Tx       int64   `json:"tx"`
	LastRxAt float64 `json:"last_rx_at"`
	LastTxAt float64 `json:"last_tx_at"`
	// LongestGap is the longest this end has gone between two lines that
	// arrived, in seconds. A stream that stalled and caught up has every line
	// it was sent, and this is what says that it stalled.
	LongestGap float64 `json:"longest_gap"`
	// The first error of each direction, as the connection gave it. An end
	// that was closed by the other says "EOF" here.
	ReadErr    string  `json:"read_err,omitempty"`
	ReadErrAt  float64 `json:"read_err_at,omitempty"`
	WriteErr   string  `json:"write_err,omitempty"`
	WriteErrAt float64 `json:"write_err_at,omitempty"`

	mu   sync.Mutex
	path string
}

func stamp() float64 { return float64(time.Now().UnixMilli()) / 1000 }

// note changes the record and writes the file again, whole, under another
// name first, so that a reader never has half of one.
func (e *streamEnd) note(change func()) {
	e.mu.Lock()
	defer e.mu.Unlock()
	change()
	data, _ := json.Marshal(e)
	tmp := e.path + ".tmp"
	if os.WriteFile(tmp, data, 0o600) == nil {
		_ = os.Rename(tmp, e.path)
	}
}

// holdStream is one end until both its directions have ended. It reads lines
// for as long as they come, and sends one a second until a write fails. Once
// reading has ended it sends for ten seconds more, so that the file says
// whether writing failed as well, and then closes.
func holdStream(conn net.Conn, reader *bufio.Reader, dir, name, side string) {
	end := &streamEnd{
		Name: name, Side: side,
		Local: conn.LocalAddr().String(), Remote: conn.RemoteAddr().String(),
		OpenedAt: stamp(), path: filepath.Join(dir, name+"."+side+".json"),
	}
	end.note(func() {})

	var readEnded atomic.Bool
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		for {
			if _, err := reader.ReadString('\n'); err != nil {
				readEnded.Store(true)
				end.note(func() { end.ReadErr, end.ReadErrAt = err.Error(), stamp() })
				return
			}
			end.note(func() {
				now := stamp()
				if end.Rx > 0 && now-end.LastRxAt > end.LongestGap {
					end.LongestGap = now - end.LastRxAt
				}
				end.Rx++
				end.LastRxAt = now
			})
		}
	}()
	go func() {
		defer wg.Done()
		defer conn.Close()
		after := 0
		for seq := 1; ; seq++ {
			if _, err := fmt.Fprintf(conn, "%s %d\n", side, seq); err != nil {
				end.note(func() { end.WriteErr, end.WriteErrAt = err.Error(), stamp() })
				return
			}
			end.note(func() { end.Tx++; end.LastTxAt = stamp() })
			if readEnded.Load() {
				if after++; after > 10 {
					return
				}
			}
			time.Sleep(time.Second)
		}
	}()
	wg.Wait()
}

// answerStreams accepts streams for as long as the listener lasts. The first
// line of each is the dialler's, and names the stream.
func answerStreams(listener net.Listener, dir string) {
	for {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		go func() {
			reader := bufio.NewReader(conn)
			_ = conn.SetReadDeadline(time.Now().Add(20 * time.Second))
			line, err := reader.ReadString('\n')
			name, named := strings.CutPrefix(strings.TrimSpace(line), "STREAM ")
			if err != nil || !named || name != filepath.Base(name) {
				conn.Close()
				return
			}
			_ = conn.SetReadDeadline(time.Time{})
			holdStream(conn, reader, dir, name, "listen")
		}()
	}
}

// openStream names the stream to the far end and holds this end.
func openStream(conn net.Conn, dir, name string) error {
	if _, err := fmt.Fprintf(conn, "STREAM %s\n", name); err != nil {
		conn.Close()
		return err
	}
	holdStream(conn, bufio.NewReader(conn), dir, name, "dial")
	return nil
}

// streamHandlers are what the harness asks of the device about streams:
//
//	POST /streams?addr=A&port=P&dir=D            accept streams on A:P of the overlay
//	POST /stream?from=A&to=[B]:P&name=N&dir=D    open one from A, and hold it
//
// D is the directory each end's file goes to, as N.listen.json and
// N.dial.json. /stream answers 200 once the connection is open, or 502 with
// why not.
func streamHandlers(mux *http.ServeMux, node *atomic.Pointer[tsnode.Node]) {
	up := func(w http.ResponseWriter) *tsnode.Node {
		n := node.Load()
		if n == nil {
			http.Error(w, "not joined yet", http.StatusServiceUnavailable)
		}
		return n
	}

	mux.HandleFunc("POST /streams", func(w http.ResponseWriter, r *http.Request) {
		n := up(w)
		if n == nil {
			return
		}
		at, err := netip.ParseAddrPort(net.JoinHostPort(r.FormValue("addr"), r.FormValue("port")))
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		listener, err := n.Listen(at.Addr(), at.Port())
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		go answerStreams(listener, r.FormValue("dir"))
	})

	mux.HandleFunc("POST /stream", func(w http.ResponseWriter, r *http.Request) {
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
		name := r.FormValue("name")
		if name == "" || name != filepath.Base(name) {
			http.Error(w, "a stream needs a name that is a file's name", http.StatusBadRequest)
			return
		}
		ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
		defer cancel()
		conn, err := n.DialBound(ctx, from, to)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		go openStream(conn, r.FormValue("dir"), name)
	})
}

// behind is the program behind a door: it is no device, knows nothing of
// 6net, and accepts streams on a unix socket. What reaches it was carried
// there by a device's forward, and nothing else can: the socket is a file in
// the run's directory.
func behind(ctx context.Context, socket, dir string) error {
	_ = os.Remove(socket)
	listener, err := net.Listen("unix", socket)
	if err != nil {
		return err
	}
	defer os.Remove(socket)
	go func() {
		<-ctx.Done()
		listener.Close()
	}()
	answerStreams(listener, dir)
	return nil
}

// leased is a program on this machine that is no device, and reaches a
// device's service the way such a program does: it asks the gateway for a
// lease, and connects to the address on this machine the gateway answers
// with. file is what the control plane answered when asked for the lease
// request: where the gateway is asked, the bearer to ask with and the
// service. It is read from a file because the bearer is a secret, and a
// command line is not the place for one. The stream is held until it ends.
func leased(ctx context.Context, file, name, dir string) error {
	if name == "" || name != filepath.Base(name) {
		return fmt.Errorf("a stream needs a name that is a file's name")
	}
	data, err := os.ReadFile(file)
	if err != nil {
		return err
	}
	var ask struct {
		URL     string `json:"url"`
		Bearer  string `json:"bearer"`
		Service string `json:"node_service_id"`
	}
	if err := json.Unmarshal(data, &ask); err != nil {
		return err
	}
	body, _ := json.Marshal(map[string]string{"node_service_id": ask.Service})
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, ask.URL, strings.NewReader(string(body)))
	if err != nil {
		return err
	}
	request.Header.Set("Authorization", "Bearer "+ask.Bearer)
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return fmt.Errorf("the gateway answered the lease %d", response.StatusCode)
	}
	var lease struct {
		Host string `json:"host"`
		Port int    `json:"port"`
	}
	if err := json.NewDecoder(response.Body).Decode(&lease); err != nil {
		return err
	}
	conn, err := net.DialTimeout("tcp", net.JoinHostPort(lease.Host, fmt.Sprint(lease.Port)), 10*time.Second)
	if err != nil {
		return err
	}
	return openStream(conn, dir, name)
}
