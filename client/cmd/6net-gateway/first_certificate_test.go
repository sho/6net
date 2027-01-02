package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/traffic"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

var (
	low    = netip.MustParseAddr("fd06:6e7:0:1::a")
	middle = netip.MustParseAddr("fd06:6e7:0:2::a")
	high   = netip.MustParseAddr("fd06:6e7:0:3::a")
)

// waits sets how long a gateway waits to ask again, whatever it waits for, and how
// often it says so.
func waits(t *testing.T, again, still time.Duration) {
	t.Helper()
	was := []time.Duration{certAgain, controlFirst, controlMost, certStill}
	t.Cleanup(func() { certAgain, controlFirst, controlMost, certStill = was[0], was[1], was[2], was[3] })
	certAgain, controlFirst, controlMost, certStill = again, again, again, still
}

// pauses has every wait end at once, and answers how long each was to be.
func pauses(t *testing.T) *[]time.Duration {
	t.Helper()
	t.Cleanup(func() { waited = time.After })
	var all []time.Duration
	waited = func(d time.Duration) <-chan time.Time {
		all = append(all, d)
		return time.After(0)
	}
	return &all
}

// declines is a control plane's refusal to issue, and issues a certificate for
// those of the addresses asked for that knows holds, and for all where it is nil.
func declines(status int, reason string) func(*testing.T, http.ResponseWriter, []netip.Addr) {
	return func(_ *testing.T, w http.ResponseWriter, _ []netip.Addr) {
		w.WriteHeader(status)
		fmt.Fprintf(w, `{"error":%q}`, reason)
	}
}

func issues(knows ...netip.Addr) func(*testing.T, http.ResponseWriter, []netip.Addr) {
	return func(t *testing.T, w http.ResponseWriter, asked []netip.Addr) {
		if knows != nil {
			asked = slices.DeleteFunc(slices.Clone(asked), func(a netip.Addr) bool { return !slices.Contains(knows, a) })
		}
		json.NewEncoder(w).Encode(selfSigned(t, asked))
	}
}

var (
	unknown = declines(http.StatusUnprocessableEntity, "invalid_address")
	// A control plane that is not up: nothing in it answers, or what stands before it does.
	absent = func(*testing.T, http.ResponseWriter, []netip.Addr) { panic(http.ErrAbortHandler) }
	down   = declines(http.StatusServiceUnavailable, "")
)

// controlPlane answers the requests for a certificate in turn, and the last of
// its answers from then on. asked is what each request named.
type controlPlane struct {
	*httptest.Server
	mu    sync.Mutex
	asked [][]netip.Addr
}

func (c *controlPlane) requests() [][]netip.Addr {
	c.mu.Lock()
	defer c.mu.Unlock()
	return slices.Clone(c.asked)
}

func answering(t *testing.T, answers ...func(*testing.T, http.ResponseWriter, []netip.Addr)) *controlPlane {
	t.Helper()
	c := &controlPlane{}
	c.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Addresses []netip.Addr `json:"addresses"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil || r.URL.Path != gateway.CertPath {
			t.Errorf("%s: %v", r.URL.Path, err)
		}
		c.mu.Lock()
		c.asked = append(c.asked, body.Addresses)
		answer := answers[min(len(c.asked), len(answers))-1]
		c.mu.Unlock()
		answer(t, w, body.Addresses)
	}))
	t.Cleanup(c.Close)
	return c
}

// first runs firstCertificate against c, with lists as what the node holds at
// each reading after the first, and the last of them from then on.
func first(t *testing.T, ctx context.Context, c *controlPlane, lists ...any) (self netip.Addr, lines []string, err error) {
	t.Helper()
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	upstream, err := url.Parse(c.URL)
	if err != nil {
		t.Fatal(err)
	}
	say := func(format string, args ...any) { lines = append(lines, fmt.Sprintf(format, args...)) }
	certs := gateway.NewCerts(upstream, []byte("secret"), nil, say)
	read := 0
	held := func(context.Context) ([]netip.Addr, error) {
		read++
		switch list := lists[min(read, len(lists)-1)].(type) {
		case error:
			return nil, list
		default:
			return list.([]netip.Addr), nil
		}
	}
	leaf, self, err := firstCertificate(ctx, &asking{control: upstream.Host, say: say}, certs, lists[0].([]netip.Addr), held)
	if (leaf == nil) != (err != nil) {
		t.Errorf("firstCertificate = %v, %v", leaf, err)
	}
	return self, lines, err
}

// The gateway names itself by the lowest of its addresses that its certificate
// names, which is the lowest of all where it names them all.
func TestTheGatewayNamesItselfByAnAddressItsCertificateNames(t *testing.T) {
	waits(t, time.Millisecond, time.Hour)
	all := []netip.Addr{high, low, middle}
	for what, c := range map[string]struct {
		answer func(*testing.T, http.ResponseWriter, []netip.Addr)
		self   netip.Addr
		// unnamed is what the log says that the certificate leaves out.
		unnamed string
	}{
		"all of them":        {issues(), low, ""},
		"not the lowest":     {issues(high, middle), middle, low.String()},
		"one of them":        {issues(high), high, low.String() + " " + middle.String()},
		"one it has not got": {issues(append(all, netip.MustParseAddr("fd06:6e7::1"))...), low, ""},
	} {
		t.Run(what, func(t *testing.T) {
			control := answering(t, c.answer)
			self, lines, err := first(t, t.Context(), control, all)
			if err != nil || self != c.self || len(control.requests()) != 1 {
				t.Errorf("names itself %s, want %s: %v, after %d requests", self, c.self, err, len(control.requests()))
			}
			want := []string{"certificate issued, good until "}
			if c.unnamed != "" {
				want = append(want, "the certificate does not name "+c.unnamed+", which")
			}
			if !slices.EqualFunc(lines, want, strings.Contains) {
				t.Errorf("said %q, want %q", lines, want)
			}
		})
	}
}

// A control plane that knows none of the addresses is asked again, with the
// addresses as they are then. One that issues for none of them is too.
func TestAGatewayNoneOfWhoseAddressesIsKnownAsksAgain(t *testing.T) {
	waits(t, time.Millisecond, time.Hour)
	for what, answer := range map[string]func(*testing.T, http.ResponseWriter, []netip.Addr){
		"declined":                   unknown,
		"a certificate without them": issues(netip.MustParseAddr("fd06:6e7::1")),
	} {
		t.Run(what, func(t *testing.T) {
			control := answering(t, answer, answer, issues())
			self, lines, err := first(t, t.Context(), control,
				[]netip.Addr{low}, errors.New("not now"), []netip.Addr{}, []netip.Addr{low}, []netip.Addr{high, middle})
			if err != nil || self != middle {
				t.Fatalf("names itself %s, want %s, of the last list: %v", self, middle, err)
			}
			// Nothing is asked for while the addresses cannot be read, or there are none.
			if want := [][]netip.Addr{{low}, {low}, {high, middle}}; !slices.EqualFunc(control.requests(), want, slices.Equal) {
				t.Errorf("asked for %v, want %v", control.requests(), want)
			}
			if !slices.EqualFunc(lines, []string{"asking again every 1ms, and listening on nothing", "certificate issued"}, strings.Contains) {
				t.Errorf("said %q, want the wait once and the certificate", lines)
			}
		})
	}
}

// It says the first refusal at once, and the wait once in each interval.
func TestAGatewayThatWaitsForItsCertificateSaysSoNowAndThen(t *testing.T) {
	waits(t, time.Millisecond, 0)
	_, lines, err := first(t, t.Context(), answering(t, unknown, unknown, unknown, issues()), []netip.Addr{low}, errors.New("not now"), []netip.Addr{low})
	if err != nil || len(lines) != 5 || !strings.Contains(lines[0], "422 invalid_address") || !strings.Contains(lines[4], "certificate issued") {
		t.Fatalf("said %q (%v), want the refusal, three lines and the certificate", lines, err)
	}
	for _, line := range lines[1:4] {
		if !strings.Contains(line, "still no certificate after ") {
			t.Errorf("said %q", line)
		}
	}
	if !strings.Contains(lines[1], "not now") || !strings.Contains(lines[2], "422 invalid_address") {
		t.Errorf("the lines do not say why: %q", lines)
	}
}

// It waits before each request after the first, for as long as the README says.
func TestAGatewayWaitsBeforeItAsksAgain(t *testing.T) {
	if certAgain != 5*time.Second || certStill != 5*time.Minute {
		t.Errorf("asks every %s and says so every %s", certAgain, certStill)
	}
	waits(t, 50*time.Millisecond, time.Hour)
	began := time.Now()
	_, _, err := first(t, t.Context(), answering(t, unknown, unknown, issues()), []netip.Addr{low}, errors.New("not now"), []netip.Addr{low})
	if took := time.Since(began); err != nil || took < 3*certAgain {
		t.Errorf("took %s over three waits of %s: %v", took, certAgain, err)
	}
}

// A control plane that does not answer, or answers with a 5xx, is asked until it does,
// with longer waits each time. It is another wait than the one for its addresses: the
// one may turn into the other, and each is said as it begins.
func TestAGatewayWaitsForAControlPlaneThatIsNotUp(t *testing.T) {
	const s = time.Second
	fails := declines(http.StatusInternalServerError, "")
	for what, c := range map[string]struct {
		answers []func(*testing.T, http.ResponseWriter, []netip.Addr)
		waits   []time.Duration
		says    []string
	}{
		"for long": {
			[]func(*testing.T, http.ResponseWriter, []netip.Addr){absent, down, fails, absent, down, down, down, issues()},
			[]time.Duration{2 * s, 4 * s, 8 * s, 16 * s, 30 * s, 30 * s, 30 * s},
			[]string{"does not answer yet: ", "certificate issued"},
		},
		"as it waits for its addresses": {
			[]func(*testing.T, http.ResponseWriter, []netip.Addr){unknown, unknown, down, down, unknown, absent, issues()},
			[]time.Duration{5 * s, 5 * s, 2 * s, 4 * s, 5 * s, 2 * s},
			[]string{"422 invalid_address; asking", "does not answer yet: ", "422 invalid_address; asking", "does not answer yet: ", "certificate issued"},
		},
	} {
		t.Run(what, func(t *testing.T) {
			took := pauses(t)
			control := answering(t, c.answers...)
			self, lines, err := first(t, t.Context(), control, []netip.Addr{low}, []netip.Addr{low}, []netip.Addr{high, middle})
			if err != nil || self != middle || !slices.Equal(*took, c.waits) {
				t.Errorf("names itself %s, want %s of the last list, after %v, want %v: %v", self, middle, *took, c.waits, err)
			}
			if !slices.EqualFunc(lines, c.says, strings.Contains) {
				t.Errorf("said %q, want %q", lines, c.says)
			}
			for _, line := range lines {
				if strings.Contains(line, "does not answer") && !strings.Contains(line, strings.TrimPrefix(control.URL, "http://")) {
					t.Errorf("does not say whom it asks: %q", line)
				}
			}
		})
	}
}

// While it stays away that is said now and then, as the other wait is.
func TestAControlPlaneThatIsNotUpIsSaidNowAndThen(t *testing.T) {
	waits(t, time.Millisecond, 0)
	_, lines, err := first(t, t.Context(), answering(t, down, absent, down, issues()), []netip.Addr{low})
	if err != nil || !slices.EqualFunc(lines, []string{"does not answer yet: ", "still no certificate after ", "still no certificate after ", "certificate issued"}, strings.Contains) ||
		!strings.Contains(lines[1], "EOF") || !strings.Contains(lines[2], "503") {
		t.Errorf("said %q (%v), want the first, two lines that say why, and the certificate", lines, err)
	}
}

// However often it asks, it says so once in each interval, and for how long it has waited.
func TestAWaitIsSaidOnceInEachInterval(t *testing.T) {
	waits(t, time.Millisecond, time.Hour)
	pauses(t)
	var lines []string
	a := &asking{say: func(format string, args ...any) { lines = append(lines, fmt.Sprintf(format, args...)) }}
	for _, want := range []string{"does not answer yet: ", "still no certificate after 2h0m0s: "} {
		lines = nil
		for range 3 {
			if err := a.wait(t.Context(), true, errors.New("not now")); err != nil {
				t.Fatal(err)
			}
		}
		if len(lines) != 1 || !strings.Contains(lines[0], want) {
			t.Errorf("said %q over three waits, want %q once", lines, want)
		}
		a.began, a.said = a.began.Add(-2*time.Hour), a.said.Add(-2*time.Hour)
	}
}

// Told to stop while it asks, it ends there, and does not say that it asks again.
func TestAStopEndsTheWaitForTheControlPlane(t *testing.T) {
	waits(t, time.Hour, time.Hour)
	ctx, stop := context.WithCancel(t.Context())
	control := answering(t, func(*testing.T, http.ResponseWriter, []netip.Addr) { stop(); panic(http.ErrAbortHandler) })
	began := time.Now()
	_, lines, err := first(t, ctx, control, []netip.Addr{low})
	_, exchange := identity(ctx, &asking{say: func(string, ...any) { lines = append(lines, "the exchange") }}, func() (state.Node, error) {
		return state.Node{}, &url.Error{Op: "Post", URL: control.URL, Err: ctx.Err()}
	})
	if !errors.Is(err, context.Canceled) || !errors.Is(exchange, context.Canceled) || len(lines) != 0 || time.Since(began) > 5*time.Second {
		t.Errorf("ends with %v and %v after %s, and said %q", err, exchange, time.Since(began), lines)
	}
}

// The first start's exchange is asked again while the control plane does not answer,
// and every refusal of it is the answer at once, with its own code.
func TestTheExchangeWaitsForAControlPlaneThatIsNotUp(t *testing.T) {
	for what, c := range map[string]struct {
		answers []int // 0 is none
		code    int
		waits   int
	}{
		"up":                     {[]int{200}, exitcodes.OK, 0},
		"up later":               {[]int{0, 503, 500, 0, 200}, exitcodes.OK, 4},
		"refused":                {[]int{403}, exitcodes.EnrollRefused, 0},
		"refused later":          {[]int{503, 0, 403}, exitcodes.EnrollRefused, 2},
		"expired":                {[]int{0, 410}, exitcodes.MaterialExpired, 1},
		"an older one":           {[]int{426}, exitcodes.CapverTooOld, 0},
		"malformed":              {[]int{422}, exitcodes.Usage, 0},
		"not read":               {[]int{400}, exitcodes.Usage, 0},
		"a peer not established": {[]int{401}, exitcodes.Temporary, 0},
		"no such path":           {[]int{503, 404}, exitcodes.Temporary, 1},
	} {
		t.Run(what, func(t *testing.T) {
			took := pauses(t)
			requests := 0
			control := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				requests++
				switch status := c.answers[min(requests, len(c.answers))-1]; status {
				case 0:
					panic(http.ErrAbortHandler)
				case http.StatusOK:
					fmt.Fprint(w, `{"node_id":"the-node","node_credential":"the-credential"}`)
				default:
					w.WriteHeader(status)
				}
			}))
			defer control.Close()
			store := &state.Store{Dir: t.TempDir()}
			stored, err := identity(t.Context(), &asking{control: control.URL, say: func(string, ...any) {}}, func() (state.Node, error) {
				return enroll.Exchange(t.Context(), http.DefaultClient, control.URL, enroll.Env{EnrollmentID: "one", Nonce: "two"}, store)
			})
			if len(*took) != c.waits || requests != len(c.answers) {
				t.Errorf("waited %v over %d requests, want %d over %d", *took, requests, c.waits, len(c.answers))
			}
			kept, unkept := store.LoadNode()
			if c.code == exitcodes.OK {
				if err != nil || unkept != nil || stored.NodeID != "the-node" || kept.NodeID != "the-node" {
					t.Errorf("answers %+v (%v), and kept %+v (%v)", stored, err, kept, unkept)
				}
				return
			}
			_, complain := narrate(&strings.Builder{}, &strings.Builder{})
			if err == nil || complain(err) != c.code || !state.IsNotEnrolled(unkept) {
				t.Errorf("%v, want code %d, and nothing kept: %v", err, c.code, unkept)
			}
		})
	}
}

// Any other answer is the end of it at once: at the first request and in the wait.
func TestAnyOtherAnswerEndsTheWaitForACertificate(t *testing.T) {
	waits(t, time.Millisecond, time.Hour)
	for what, c := range map[string]struct {
		answer func(*testing.T, http.ResponseWriter, []netip.Addr)
		code   int
	}{
		"401":                       {declines(http.StatusUnauthorized, "invalid_bearer"), exitcodes.Usage},
		"401 invalid_address":       {declines(http.StatusUnauthorized, "invalid_address"), exitcodes.Usage},
		"403":                       {declines(http.StatusForbidden, "overlay_peer_on_internal_surface"), exitcodes.Temporary},
		"422 no_addresses":          {declines(http.StatusUnprocessableEntity, "no_addresses"), exitcodes.Temporary},
		"422 with no known reason":  {declines(http.StatusUnprocessableEntity, "something else"), exitcodes.Temporary},
		"400 invalid_address":       {declines(http.StatusBadRequest, "invalid_address"), exitcodes.Temporary},
		"404":                       {declines(http.StatusNotFound, ""), exitcodes.Temporary},
		"429":                       {declines(http.StatusTooManyRequests, ""), exitcodes.Temporary},
		"no certificate in the 200": {declines(http.StatusOK, ""), exitcodes.Temporary},
	} {
		for waited, before := range [][]func(*testing.T, http.ResponseWriter, []netip.Addr){{}, {unknown}, {unknown, down}} {
			t.Run(fmt.Sprintf("%s, after %d", what, waited), func(t *testing.T) {
				answers := append(slices.Clone(before), c.answer)
				control := answering(t, answers...)
				_, _, err := first(t, t.Context(), control, []netip.Addr{low})
				if err == nil || len(control.requests()) != waited+1 {
					t.Fatalf("%v, after %d requests", err, len(control.requests()))
				}
				_, complain := narrate(&strings.Builder{}, &strings.Builder{})
				if code := complain(firstCertFailure(err)); code != c.code {
					t.Errorf("exits %d, want %d: %v", code, c.code, err)
				}
			})
		}
	}
}

// The gateway itself, started where the control plane knows none of its
// addresses, or is not up. Neither of its doors accepts a connection while it waits, and both
// do once it has its certificate. It asks for its document by an address that
// the certificate names.
// What ends a gateway ends one that waits, with the code it has always had.
func TestAGatewayStartsBeforeItsAddressIsKnown(t *testing.T) {
	for what, c := range map[string]struct {
		then func(t *testing.T, head *tsnodetest.Head, answer func(func(*testing.T, http.ResponseWriter, []netip.Addr)), stop func())
		code int
		says string
	}{
		"known later": {code: exitcodes.OK},
		"a stop": {func(_ *testing.T, _ *tsnodetest.Head, _ func(func(*testing.T, http.ResponseWriter, []netip.Addr)), stop func()) {
			stop()
		}, exitcodes.Temporary, context.Canceled.Error()},
		"a revocation": {func(_ *testing.T, head *tsnodetest.Head, _ func(func(*testing.T, http.ResponseWriter, []netip.Addr)), _ func()) {
			head.Answer(tsnodetest.NodeNotFound)
		}, exitcodes.EnrollRefused, tsnode.ErrNodeRevoked.Error()},
		"another secret": {func(_ *testing.T, _ *tsnodetest.Head, answer func(func(*testing.T, http.ResponseWriter, []netip.Addr)), _ func()) {
			answer(declines(http.StatusUnauthorized, "invalid_bearer"))
		}, exitcodes.Usage, gateway.VarIngressSecret},
	} {
		for why, answer := range map[string]func(*testing.T, http.ResponseWriter, []netip.Addr){"unknown": unknown, "not up": down} {
			t.Run(what+", "+why, func(t *testing.T) {
				waits(t, 20*time.Millisecond, time.Hour)
				t.Cleanup(func() { trafficAfter = nil })
				trafficAfter = func(time.Duration) <-chan time.Time { return time.After(20 * time.Millisecond) }
				ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
				defer cancel()
				var mu sync.Mutex
				change := func(to func(*testing.T, http.ResponseWriter, []netip.Addr)) {
					mu.Lock()
					defer mu.Unlock()
					answer = to
				}
				asked, document, beat, counted := make(chan []netip.Addr, 1024), make(chan string, 1), make(chan string, 1), make(chan string, 1)
				upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					switch r.URL.Path {
					case gateway.CertPath:
						var body struct {
							Addresses []netip.Addr `json:"addresses"`
						}
						if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
							t.Error(err)
						}
						mu.Lock()
						now := answer
						mu.Unlock()
						now(t, w, body.Addresses)
						select {
						case asked <- body.Addresses:
						default:
						}
					case config.Path:
						select {
						case document <- r.Header.Get(gateway.PeerHeader):
						default:
						}
						if r.URL.Query().Has("since") {
							<-r.Context().Done()
							return
						}
						json.NewEncoder(w).Encode(config.Document{
							RendererVersion: config.RendererVersion, Revision: 1, NodeID: "gateway",
							Grants: []tsnode.ConfigGrant{{Org: "acme", Address: r.Header.Get(gateway.PeerHeader)}},
						})
					case report.Path:
						select {
						case beat <- r.Header.Get(gateway.PeerHeader):
						default:
						}
						w.WriteHeader(http.StatusNoContent)
					case traffic.Path:
						select {
						case counted <- r.Header.Get(gateway.PeerHeader):
						default:
						}
						w.WriteHeader(http.StatusNoContent)
					default:
						w.WriteHeader(http.StatusNoContent)
					}
				}))
				defer upstream.Close()

				head := tsnodetest.NewHead(t)
				store := &state.Store{Dir: t.TempDir()}
				head.Enroll(t, ctx, filepath.Join(store.Dir, state.TSNetDir))
				seedNode(t, store.Dir)
				restartEnvironment(t, store.Dir)
				leases := freePort(t)
				t.Setenv(gateway.VarLeaseAddr, leases)
				t.Setenv(enroll.VarHeadURL, head.URL)
				t.Setenv(gateway.VarUpstream, upstream.URL)

				running, stop := context.WithCancel(ctx)
				defer stop()
				var stdout, stderr lockedBuffer
				done := make(chan int, 1)
				go func() { done <- run(running, nil, &stdout, &stderr) }()
				// asks waits until the gateway has asked three times more for a
				// certificate for these addresses, and for any where there are none, and
				// answers the last it asked for.
				asks := func(addresses ...netip.Addr) (last []netip.Addr) {
					t.Helper()
					for left := 3; left > 0; {
						select {
						case by := <-asked:
							if addresses == nil || slices.Equal(slices.SortedFunc(slices.Values(by), netip.Addr.Compare), addresses) {
								left--
							}
							last = by
						case code := <-done:
							t.Fatalf("exit %d, want it to ask again:\n%s%s", code, stdout.String(), stderr.String())
						}
					}
					return last
				}
				first := asks()

				if c.then != nil {
					c.then(t, head, change, stop)
				} else {
					doors := doorsOf{leases, head.Device(t, ctx)}
					// At the addresses it has had since it joined, where a door that was
					// open would be by now: one at an address it is given comes later.
					doors.shut(t, ctx, first...)
					head.Give(t, high, low, middle)
					asks(low, middle, high)
					doors.shut(t, ctx, low, middle, high)
					asks(low, middle, high)

					change(issues(middle, high))
					for what, requests := range map[string]chan string{"asks for its document": document, "beats": beat, "reports its traffic": counted} {
						select {
						case by := <-requests:
							if by != middle.String() {
								t.Errorf("%s as %s, want %s", what, by, middle)
							}
						case code := <-done:
							t.Fatalf("exit %d:\n%s%s", code, stdout.String(), stderr.String())
						}
					}
					for door, dial := range doors.at(ctx, low, middle, high) {
						conn, err := dial()
						for ; err != nil && ctx.Err() == nil; conn, err = dial() {
							time.Sleep(10 * time.Millisecond)
						}
						if err != nil {
							t.Errorf("%s of a gateway with its certificate: %v", door, err)
							continue
						}
						conn.Close()
					}
					stop()
				}
				if code := <-done; code != c.code || !strings.Contains(stderr.String(), c.says) {
					t.Errorf("exit %d, want %d and %q:\n%s", code, c.code, c.says, stderr.String())
				}
				if n := strings.Count(stdout.String(), "asking again"); n != 1 {
					t.Errorf("the refusal is said %d times:\n%s", n, stdout.String())
				}
				if c.then == nil && strings.Count(stdout.String(), "does not name "+low.String()+", which") != 1 {
					t.Errorf("the address the certificate leaves out is not said once:\n%s", stdout.String())
				}
				if issued := strings.Contains(stdout.String(), "certificate issued"); issued != (c.then == nil) {
					t.Errorf("a certificate issued: %t:\n%s", issued, stdout.String())
				}
			})
		}
	}
}

// doorsOf is a gateway's two doors: its lease port, and what dials the other.
type doorsOf struct {
	leases string
	device func(context.Context, netip.AddrPort) (net.Conn, error)
}

func (d doorsOf) at(ctx context.Context, addresses ...netip.Addr) map[string]func() (net.Conn, error) {
	doors := map[string]func() (net.Conn, error){
		"the lease port": func() (net.Conn, error) { return net.Dial("tcp", d.leases) },
	}
	for _, address := range addresses {
		doors["the inbound door at "+address.String()] = func() (net.Conn, error) {
			ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
			defer cancel()
			return d.device(ctx, netip.AddrPortFrom(address, gateway.Port))
		}
	}
	return doors
}

// shut holds both doors to refusing a connection, which is not merely to leave it
// unanswered: the dial reached the gateway.
func (d doorsOf) shut(t *testing.T, ctx context.Context, addresses ...netip.Addr) {
	t.Helper()
	for door, dial := range d.at(ctx, addresses...) {
		conn, err := dial()
		for ; err != nil && !refusedByPeer(err) && ctx.Err() == nil; conn, err = dial() {
		}
		if err == nil {
			conn.Close()
			t.Errorf("%s accepts while the gateway waits", door)
		} else if !refusedByPeer(err) {
			t.Errorf("%s does not refuse while the gateway waits: %v", door, err)
		}
	}
}

// A first start, with an enrollment and no identity, waits for a control plane that is
// not up, with both doors shut, and then goes on to serve on the one identity it was
// given.
func TestAFirstStartWaitsForTheControlPlane(t *testing.T) {
	waits(t, 20*time.Millisecond, time.Hour)
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	var up atomic.Bool
	asked, served := make(chan netip.Addr, 1024), make(chan struct{}, 1)
	var exchanged, certificates atomic.Int32
	control := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case enroll.Path:
			if !up.Load() {
				asked <- netip.MustParseAddr(r.Header.Get(gateway.PeerHeader))
				panic(http.ErrAbortHandler)
			}
			exchanged.Add(1)
			fmt.Fprint(w, `{"node_id":"the-node","node_credential":"the-credential"}`)
		case gateway.CertPath:
			// Away again, as a control plane that restarts is.
			if certificates.Add(1) == 1 {
				w.WriteHeader(http.StatusBadGateway)
				return
			}
			var body struct {
				Addresses []netip.Addr `json:"addresses"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Error(err)
			}
			json.NewEncoder(w).Encode(selfSigned(t, body.Addresses))
		case config.Path:
			select {
			case served <- struct{}{}:
			default:
			}
			<-r.Context().Done()
		default:
			w.WriteHeader(http.StatusNoContent)
		}
	}))
	defer control.Close()
	store := &state.Store{Dir: t.TempDir()}
	head := tsnodetest.NewHead(t)
	firstBootEnvironment(t, store.Dir)
	leases := freePort(t)
	t.Setenv(gateway.VarLeaseAddr, leases)
	t.Setenv(enroll.VarHeadURL, head.URL)
	t.Setenv(gateway.VarUpstream, control.URL)

	running, stop := context.WithCancel(ctx)
	defer stop()
	var stdout, stderr lockedBuffer
	done := make(chan int, 1)
	go func() { done <- run(running, nil, &stdout, &stderr) }()
	var own netip.Addr
	for range 3 {
		select {
		case own = <-asked:
		case code := <-done:
			t.Fatalf("exit %d, want it to ask again:\n%s%s", code, stdout.String(), stderr.String())
		}
	}
	doors := doorsOf{leases, head.Device(t, ctx)}
	doors.shut(t, ctx, own)
	if _, err := store.LoadNode(); !state.IsNotEnrolled(err) {
		t.Errorf("an identity is kept before the exchange was answered: %v", err)
	}
	up.Store(true)
	select {
	case <-served:
	case code := <-done:
		t.Fatalf("exit %d:\n%s%s", code, stdout.String(), stderr.String())
	}
	stop()
	// Each of the two waits names the control plane.
	says := "the control plane at " + control.Listener.Addr().String() + " does not answer yet"
	if code := <-done; code != exitcodes.OK || exchanged.Load() != 1 || strings.Count(stdout.String(), says) != 2 {
		t.Errorf("exit %d after %d exchanges:\n%s%s", code, exchanged.Load(), stdout.String(), stderr.String())
	}
	if kept, err := store.LoadNode(); err != nil || kept.NodeID != "the-node" {
		t.Errorf("kept %+v: %v", kept, err)
	}
}

// A stop and a revocation end a first start that waits for its exchange, in the middle
// of a request too, each with its own code, and no identity is kept.
func TestWhatEndsAGatewayEndsItsWaitForTheExchange(t *testing.T) {
	for what, c := range map[string]struct {
		code int
		says string
	}{
		"a stop":       {exitcodes.Temporary, context.Canceled.Error()},
		"a revocation": {exitcodes.EnrollRefused, tsnode.ErrNodeRevoked.Error()},
	} {
		t.Run(what, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
			defer cancel()
			asked := make(chan struct{}, 1)
			control := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
				var body map[string]string
				if err := json.NewDecoder(r.Body).Decode(&body); err != nil || r.URL.Path != enroll.Path {
					t.Errorf("%s: %v", r.URL.Path, err)
				}
				asked <- struct{}{}
				<-r.Context().Done()
			}))
			defer control.Close()
			store := &state.Store{Dir: t.TempDir()}
			head := tsnodetest.NewHead(t)
			firstBootEnvironment(t, store.Dir)
			t.Setenv(enroll.VarHeadURL, head.URL)
			t.Setenv(gateway.VarUpstream, control.URL)

			running, stop := context.WithCancel(ctx)
			defer stop()
			var stdout, stderr lockedBuffer
			done := make(chan int, 1)
			go func() { done <- run(running, nil, &stdout, &stderr) }()
			select {
			case <-asked:
			case code := <-done:
				t.Fatalf("exit %d before it asked:\n%s", code, stderr.String())
			}
			began := time.Now()
			if what == "a stop" {
				stop()
			} else {
				head.Answer(tsnodetest.NodeNotFound)
			}
			if code := <-done; code != c.code || !strings.Contains(stderr.String(), c.says) || time.Since(began) > 15*time.Second {
				t.Errorf("exit %d after %s, want %d and %q:\n%s", code, time.Since(began), c.code, c.says, stderr.String())
			}
			if _, err := store.LoadNode(); !state.IsNotEnrolled(err) {
				t.Errorf("an identity is kept: %v", err)
			}
		})
	}
}

// freePort is an address that nothing listens on.
func freePort(t *testing.T) string {
	t.Helper()
	free, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer free.Close()
	return free.Addr().String()
}

// refusedByPeer says whether the far end answered a dial that it listens on
// nothing there. The overlay's own stack has an error of its own for it.
func refusedByPeer(err error) bool {
	return errors.Is(err, syscall.ECONNREFUSED) || strings.Contains(err.Error(), "connection was refused")
}
