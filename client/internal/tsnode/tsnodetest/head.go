package tsnodetest

import (
	"cmp"
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/netip"
	"net/url"
	"path/filepath"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"golang.org/x/net/http2"
	"tailscale.com/control/controlhttp/controlhttpserver"
	"tailscale.com/control/ts2021"
	"tailscale.com/ipn/ipnlocal/netmapcache"
	"tailscale.com/net/netmon"
	"tailscale.com/net/netns"
	"tailscale.com/net/tsdial"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
)

// Head is a local head for one node, whose answer to a map poll a test can
// change. The answer travels the way the real head's does, inside the node's
// Noise session: Head ends that session itself, and passes what it does not
// answer to testcontrol over a session of its own.
type Head struct {
	URL string
	// DERP is the relay map the head gives its nodes: one relay, on loopback.
	DERP *tailcfg.DERPMap

	control   *testcontrol.Server
	noAddress atomic.Bool
	asked     atomic.Int64

	mu      sync.Mutex
	answer  http.HandlerFunc
	changed context.Context // ends when the answer changes
	change  context.CancelFunc
	polls   chan struct{}
}

// NodeNotFound is the head's answer to a poll from a node it does not hold,
// exactly as headscale's PollNetMapHandler writes it.
func NodeNotFound(w http.ResponseWriter, _ *http.Request) {
	http.Error(w, "node not found", http.StatusNotFound)
}

// LateNodeNotFound is NodeNotFound from a head that takes its time, which
// leaves a node that would come up without the head's answer long enough to.
func LateNodeNotFound(w http.ResponseWriter, r *http.Request) {
	select {
	case <-time.After(3 * time.Second):
	case <-r.Context().Done():
	}
	NodeNotFound(w, r)
}

// NewHead starts a head that holds its node.
func NewHead(t *testing.T) *Head {
	t.Helper()
	netns.SetEnabled(false)
	t.Cleanup(func() { netns.SetEnabled(true) })

	control := &testcontrol.Server{
		DERPMap: snapshotDERP(t), AllOnline: true, Logf: logger.Discard,
		// The library writes a netmap cache for our own head only when the home
		// DERP changes. Asked for, it writes one every time. See Enroll.
		DefaultNodeCapabilities: &tailcfg.NodeCapMap{tailcfg.NodeAttrCacheNetworkMaps: nil},
	}
	control.HTTPTestServer = httptest.NewServer(control)
	t.Cleanup(control.HTTPTestServer.Close)

	h := &Head{control: control, polls: make(chan struct{}, 1024), DERP: control.DERPMap}
	h.changed, h.change = context.WithCancel(context.Background())
	private := key.NewMachine()
	pass := passTo(t, control.HTTPTestServer.URL)

	session := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h.asked.Add(1)
		if r.URL.Path != "/machine/map" {
			pass.ServeHTTP(w, r)
			return
		}
		if h.noAddress.Load() {
			h.queueNoAddress()
		}
		h.mu.Lock()
		answer, changed := h.answer, h.changed
		h.mu.Unlock()
		if answer != nil {
			defer func() { // an answer may abort the stream by panicking
				select {
				case h.polls <- struct{}{}:
				default:
				}
			}()
			answer(w, r)
			return
		}
		// A held poll ends when the answer changes, as a removed node's does.
		ctx, cancel := context.WithCancel(r.Context())
		defer cancel()
		defer context.AfterFunc(changed, cancel)()
		pass.ServeHTTP(w, r.WithContext(ctx))
	})

	mux := http.NewServeMux()
	mux.HandleFunc("/key", func(w http.ResponseWriter, _ *http.Request) {
		json.NewEncoder(w).Encode(tailcfg.OverTLSPublicKeyResponse{PublicKey: private.Public()})
	})
	mux.HandleFunc("/ts2021", func(w http.ResponseWriter, r *http.Request) {
		conn, err := controlhttpserver.AcceptHTTP(r.Context(), w, r, private, nil)
		if err != nil {
			return
		}
		defer conn.Close()
		(&http2.Server{}).ServeConn(conn, &http2.ServeConnOpts{Context: r.Context(), Handler: session})
	})
	server := httptest.NewServer(mux)
	t.Cleanup(server.Close)
	h.URL = server.URL
	return h
}

// passTo forwards a request to the testcontrol server at target. Its streams
// end with the request's context, without a word in the test's log.
func passTo(t *testing.T, target string) http.Handler {
	t.Helper()
	response, err := http.Get(target + "/key?v=1")
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	var keys tailcfg.OverTLSPublicKeyResponse
	if err := json.NewDecoder(response.Body).Decode(&keys); err != nil {
		t.Fatal(err)
	}
	client, err := ts2021.NewClient(ts2021.ClientOpts{
		ServerURL: target, PrivKey: key.NewMachine(), ServerPubKey: keys.PublicKey,
		Dialer: tsdial.NewDialer(netmon.NewStatic()), Logf: logger.Discard,
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { client.Close() })
	to, err := url.Parse(target)
	if err != nil {
		t.Fatal(err)
	}
	to.Scheme = "https" // what the Noise transport dials by
	return &httputil.ReverseProxy{
		Rewrite:       func(r *httputil.ProxyRequest) { r.SetURL(to) },
		Transport:     client.Transport,
		FlushInterval: -1,
		ErrorHandler:  func(w http.ResponseWriter, _ *http.Request, _ error) { w.WriteHeader(http.StatusBadGateway) },
	}
}

// Answer makes the head answer every poll with fn, and ends the poll it is
// holding. Nil holds the node again.
func (h *Head) Answer(fn http.HandlerFunc) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.answer = fn
	h.change()
	h.changed, h.change = context.WithCancel(context.Background())
}

// Asked is how many requests the node has made of the head, of every kind:
// registrations, map polls and what it sends beside them.
func (h *Head) Asked() int64 { return h.asked.Load() }

// Resolves makes the head give its nodes a resolver configuration, as the
// real head does: names under the overlay's own suffix, answered by the
// engine. A node in interface mode then writes the machine's resolver
// configuration. Call it before a node joins.
func (h *Head) Resolves() {
	h.control.DNSConfig = &tailcfg.DNSConfig{Proxied: true, Domains: []string{"overlay.example"}}
}

// RequiresKey makes the head refuse a node that registers without the key that
// Up joins with. Call it before a node joins.
func (h *Head) RequiresKey() { h.control.RequireAuthKey = "test" }

// NoAddress makes every netmap the head sends its node from now on give the
// node no address, which is what the real head sends a node that is in no
// organization. The node is still the head's, and its poll is answered.
func (h *Head) NoAddress() { h.noAddress.Store(true) }

// Address undoes NoAddress: the head sends its node a netmap with its address
// on the poll the node is holding, as the real head does when a node is given
// a place. It fails the test where the node holds no poll to be answered on.
func (h *Head) Address(t *testing.T) {
	t.Helper()
	h.noAddress.Store(false)
	for _, node := range h.control.AllNodes() {
		netmap, err := h.control.MapResponse(&tailcfg.MapRequest{NodeKey: node.Key})
		if err != nil || netmap == nil {
			t.Fatalf("the head has no netmap for its node: %v", err)
		}
		if !h.control.AddRawMapResponse(node.Key, netmap) {
			t.Fatal("the node holds no poll for the head to answer")
		}
	}
}

// Give gives the head's first node these addresses in place of the ones it had,
// and tells every other node the head holds that it has them. Each is told on
// the poll it is holding.
func (h *Head) Give(t *testing.T, addresses ...netip.Addr) {
	t.Helper()
	nodes := h.control.AllNodes()
	if len(nodes) == 0 {
		t.Fatal("the head has no node to give an address")
	}
	first := slices.MinFunc(nodes, func(a, b *tailcfg.Node) int { return cmp.Compare(a.ID, b.ID) }).ID
	for _, node := range nodes {
		netmap, err := h.control.MapResponse(&tailcfg.MapRequest{NodeKey: node.Key})
		if err != nil || netmap == nil {
			t.Fatalf("the head has no netmap for its node: %v", err)
		}
		for _, told := range append(netmap.Peers, netmap.Node) {
			if told.ID != first {
				continue
			}
			told.Addresses = nil
			for _, address := range addresses {
				told.Addresses = append(told.Addresses, netip.PrefixFrom(address, address.BitLen()))
			}
			told.AllowedIPs = told.Addresses
		}
		if !h.control.AddRawMapResponse(node.Key, netmap) {
			t.Fatal("the node holds no poll for the head to answer")
		}
	}
}

// TakeAddress is NoAddress for a node that is up already: the head sends it,
// on the poll it is holding, a netmap with no address, as the real head does
// when a node loses its last place.
func (h *Head) TakeAddress(t *testing.T) {
	t.Helper()
	h.noAddress.Store(true)
	if len(h.control.AllNodes()) == 0 {
		t.Fatal("the head has no node to take an address from")
	}
	h.queueNoAddress()
}

// queueNoAddress has testcontrol make the netmap it would send and sends it
// without the addresses. Once it has been given a netmap to send, testcontrol
// sends that node no other of its own, so none with an address follows.
func (h *Head) queueNoAddress() {
	for _, node := range h.control.AllNodes() {
		netmap, err := h.control.MapResponse(&tailcfg.MapRequest{NodeKey: node.Key})
		if err != nil || netmap == nil {
			continue
		}
		netmap.Node.Addresses, netmap.Node.AllowedIPs = nil, nil
		h.control.AddRawMapResponse(node.Key, netmap)
	}
}

// Fails makes the head answer every poll with fn until the node has polled
// and been answered n times.
func (h *Head) Fails(t *testing.T, n int, fn http.HandlerFunc) {
	t.Helper()
	for len(h.polls) > 0 {
		<-h.polls
	}
	h.Answer(fn)
	for range n {
		select {
		case <-h.polls:
		case <-time.After(30 * time.Second):
			t.Fatal("the node stopped polling its head")
		}
	}
}

// Outages are answers to a poll that say nothing about the node: what a head
// that is restarting, or a proxy in front of one, sends.
func Outages() map[string]http.HandlerFunc {
	status := func(code int, body string) http.HandlerFunc {
		return func(w http.ResponseWriter, _ *http.Request) { http.Error(w, body, code) }
	}
	return map[string]http.HandlerFunc{
		"502":                     status(http.StatusBadGateway, "Bad Gateway"),
		"503 with the same words": status(http.StatusServiceUnavailable, "node not found"),
		"a proxy's 404":           http.NotFound,
		"a dropped stream":        func(http.ResponseWriter, *http.Request) { panic(http.ErrAbortHandler) },
	}
}

// Enroll joins the head once from dir, the library's own state directory, and
// goes down again. What is left is what a later start rejoins on, and always
// has a netmap in the library's cache: a start that came up on that one would
// not notice that the head no longer holds the node.
func (h *Head) Enroll(t *testing.T, ctx context.Context, dir string) {
	t.Helper()
	cached := func() {
		t.Helper()
		for !CachedNetmap(t, dir) {
			select {
			case <-ctx.Done():
				t.Fatal("the library left no cached netmap")
			case <-time.After(10 * time.Millisecond):
			}
		}
	}
	node := h.Up(t, ctx, dir, nil)
	cached()
	Close(t, node)
	// The last netmap may have been taken on since, and has to be whole.
	cached()
}

// CachedNetmap reports whether dir holds a netmap the library would start on.
func CachedNetmap(t *testing.T, dir string) bool {
	t.Helper()
	caches, err := filepath.Glob(filepath.Join(dir, "profile-data", "*", "netmap-cache"))
	if err != nil {
		t.Fatal(err)
	}
	for _, cache := range caches {
		if nm, err := netmapcache.NewCache(netmapcache.FileStore(cache)).Load(t.Context()); err == nil && nm.SelfNode.Valid() {
			return true
		}
	}
	return false
}

// Device joins another node to the head and answers what dials from it. It is the
// library's own, held to no rule of this client's: what a dial meets is the far end.
func (h *Head) Device(t *testing.T, ctx context.Context) func(ctx context.Context, to netip.AddrPort) (net.Conn, error) {
	t.Helper()
	device := &tsnet.Server{
		Dir: t.TempDir(), Hostname: "another-device", ControlURL: h.URL,
		AuthKey: "test", Logf: logger.Discard, UserLogf: logger.Discard,
	}
	t.Cleanup(func() { device.Close() })
	if _, err := device.Up(ctx); err != nil {
		t.Fatal(err)
	}
	return func(ctx context.Context, to netip.AddrPort) (net.Conn, error) {
		return device.Dial(ctx, "tcp", to.String())
	}
}

// Up brings a node up against the head, through tsnode.Up as the connector
// does.
func (h *Head) Up(t *testing.T, ctx context.Context, dir string, logf func(string, ...any)) *tsnode.Node {
	t.Helper()
	node, err := tsnode.Up(ctx, tsnode.Options{ControlURL: h.URL, AuthKey: "test", Hostname: "device", Dir: dir, Logf: logf})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { Close(t, node) })
	return node
}
