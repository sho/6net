package forward

import (
	"context"
	"crypto/hmac"
	"crypto/pbkdf2"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/gateway"
)

// theDoor is a gateway's directory that holds one service, the forward's.
type theDoor struct{}

func (theDoor) Lookup(string) (gateway.Target, error) {
	return gateway.Target{
		Org:    "one",
		Source: netip.MustParseAddr(gatewayAddress),
		Dest:   netip.AddrPortFrom(netip.MustParseAddr(nodeAddress), RunnerPort),
	}, nil
}

// bearer is what a gateway with that secret takes for a lease of the service.
func bearer(t *testing.T, secret, service string) string {
	t.Helper()
	key, err := pbkdf2.Key(sha256.New, secret, []byte("overlay gateway lease v1"), 1000, 32)
	if err != nil {
		t.Fatal(err)
	}
	said := fmt.Sprintf("lease:%d:%s", time.Now().Unix(), service)
	mac := hmac.New(sha256.New, key)
	_, _ = io.WriteString(mac, said)
	return base64.RawURLEncoding.EncodeToString([]byte(said)) + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

// The caller of a lease to a forward whose socket is missing reads an error,
// and not an answer that is empty and whole: the forward resets the gateway,
// and the gateway its caller. That is so for a caller that waits to be spoken
// to, and for one that has ended its side.
//
// Neither says anything. The gateway's onward connection is a kernel's here, and
// that gives the error of a reset once, to a write as soon as to a read. The
// node's own, which a gateway has, gives it to the read whatever a write met.
func TestTheCallerOfALeaseToAMissingSocketIsReset(t *testing.T) {
	const secret, service = "a secret for the tests of a forward", "the-door"

	h := newHarness(t)
	h.apply(document(vmrunner("approved", true)))
	leases := gateway.NewLease([][]byte{[]byte(secret)}, theDoor{},
		func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
			h.dialling.Lock()
			defer h.dialling.Unlock()
			return net.Dial("tcp", h.listener().Addr().String())
		}, t.Logf)
	api := httptest.NewServer(leases)
	t.Cleanup(api.Close)
	t.Cleanup(func() { leases.Stop() })

	for name, then := range map[string]func(*net.TCPConn){
		"it waits":              func(*net.TCPConn) {},
		"it has ended its side": func(c *net.TCPConn) { _ = c.CloseWrite() },
	} {
		t.Run(name, func(t *testing.T) {
			request, err := http.NewRequest(http.MethodPost, api.URL+gateway.LeasePath, strings.NewReader(`{"node_service_id":"`+service+`"}`))
			if err != nil {
				t.Fatal(err)
			}
			request.Header.Set("Authorization", "Bearer "+bearer(t, secret, service))
			response, err := http.DefaultClient.Do(request)
			if err != nil {
				t.Fatal(err)
			}
			defer response.Body.Close()
			var granted struct {
				Host string `json:"host"`
				Port int    `json:"port"`
			}
			if response.StatusCode != http.StatusOK {
				t.Fatalf("the lease was refused with %d", response.StatusCode)
			}
			if err := json.NewDecoder(response.Body).Decode(&granted); err != nil {
				t.Fatal(err)
			}
			before := h.dials.Load()
			h.dialling.Lock()
			caller, err := net.Dial("tcp", net.JoinHostPort(granted.Host, strconv.Itoa(granted.Port)))
			h.dialling.Unlock()
			if err != nil {
				t.Fatal(err)
			}
			defer caller.Close()
			then(caller.(*net.TCPConn))
			wasReset(t, caller)
			if h.dials.Load() != before+1 {
				t.Error("the forward never came to dial its socket")
			}
		})
	}
}
