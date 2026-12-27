package sixnet

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/attach"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/serve"
	"github.com/sho/6net/client/internal/state"
)

// A device that is on 6net gains an organization through Attach and through
// nothing else in this package. Staging refuses it, and a start reconnects on
// the identity it has without spending whatever enrollment is lying about.
func TestAttachIsTheOnlyWayAJoinedDeviceGainsAnOrganization(t *testing.T) {
	e := fixture(t)
	e.Origin = "https://control.example"

	joined := func(t *testing.T) (Client, state.Node) {
		c := Client{Dir: t.TempDir()}
		node := state.Node{NodeID: "node-1", NodeCredential: "the-nodes-own-credential", Origin: "https://control.example",
			HeadURL: "https://head.example", Hostname: "box", GatewayAddr: "fd06:6e7:0:9::1", GatewayPort: 443, CAPEM: e.GatewayCA, LastRevision: 3}
		if err := c.store().SaveNode(node); err != nil {
			t.Fatal(err)
		}
		if err := c.store().StartClaims("node-1", state.Claim{Via: state.ViaLogin, EnrollmentID: "enrollment-0"}); err != nil {
			t.Fatal(err)
		}
		return c, node
	}

	var presented atomic.Int32
	control := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != enroll.AttachPath || r.Header.Get("Authorization") != "Bearer the-nodes-own-credential" {
			t.Errorf("unexpected %s, or no node credential", r.URL.Path)
		}
		presented.Add(1)
		io.WriteString(w, `{"node_id":"node-1","network_id":"network-2"}`)
	}))
	defer control.Close()
	deps := attach.Deps{Session: func(context.Context, enroll.Env, state.Node) (string, overlayhttp.Client, func(), error) {
		return control.URL, control.Client(), func() {}, nil
	}}

	t.Run("staging an enrollment on a joined device is refused", func(t *testing.T) {
		c, was := joined(t)
		if err := c.Stage(e); err == nil {
			t.Fatal("an enrollment was staged on a device that has an identity")
		}
		if _, err := os.Stat(filepath.Join(c.Dir, "enrollment.json")); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("enrollment.json: %v", err)
		}
		if now, err := c.store().LoadNode(); err != nil || now != was {
			t.Fatalf("the identity changed: %v", err)
		}
	})

	t.Run("a start with an enrollment lying beside the identity reconnects and spends nothing", func(t *testing.T) {
		c, _ := joined(t)
		if err := c.store().SaveEnrollment(e); err != nil {
			t.Fatal(err)
		}
		reached := errors.New("reached the session")
		err := c.run(t.Context(), serve.Deps{
			Join: func(_ context.Context, env enroll.Env) (serve.Session, error) {
				if env.Nonce != "" || env.PreauthKey != "" || env.EnrollmentID != "" {
					t.Error("a reconnect carried enrollment material")
				}
				return serve.Session{}, reached
			},
			Exchange: func(context.Context, enroll.Env, *state.Store, serve.Session) (state.Node, error) {
				t.Error("a joined device exchanged")
				return state.Node{}, nil
			},
		})
		if !errors.Is(err, reached) || presented.Load() != 0 {
			t.Fatalf("run = %v after %d attach(es)", err, presented.Load())
		}
	})

	t.Run("Attach adds the organization and leaves the device what it was", func(t *testing.T) {
		c, was := joined(t)
		presented.Store(0)
		result, err := c.attach(t.Context(), e, deps)
		if err != nil {
			t.Fatal(err)
		}
		if result != (AttachResult{NodeID: "node-1", NetworkID: "network-2"}) || presented.Load() != 1 {
			t.Fatalf("result = %+v after %d call(s)", result, presented.Load())
		}
		if now, err := c.store().LoadNode(); err != nil || now != was {
			t.Fatalf("the identity changed: %v", err)
		}
		if _, err := os.Stat(filepath.Join(c.Dir, "enrollment.json")); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("an enrollment was staged: %v", err)
		}
		// An enrollment handed to the library is another tenant's claim.
		if c.store().OnlyLogin("node-1") {
			t.Fatal("the record still says login is all that holds the device")
		}
	})

	t.Run("Attach refuses what it would refuse to join with", func(t *testing.T) {
		c, _ := joined(t)
		presented.Store(0)
		expired := e
		expired.ExpiresAt = time.Now().Add(-time.Minute).Format(time.RFC3339)
		if _, err := c.attach(t.Context(), expired, deps); err == nil {
			t.Fatal("an expired enrollment was accepted")
		} else if code, _ := exitcodes.Of(err); code != exitcodes.MaterialExpired {
			t.Fatalf("exit = %d: %v", code, err)
		}
		incomplete := e
		incomplete.Nonce = ""
		if _, err := c.attach(t.Context(), incomplete, deps); err == nil {
			t.Fatal("an enrollment with no nonce was accepted")
		}
		elsewhere := e
		elsewhere.HeadURL = "https://head.elsewhere.example"
		if _, err := c.attach(t.Context(), elsewhere, deps); !errors.Is(err, enroll.ErrOtherInstallation) {
			t.Fatalf("another installation's enrollment = %v", err)
		}
		if presented.Load() != 0 {
			t.Fatal("a refused enrollment was presented")
		}
	})

	t.Run("a machine that is not on 6net has nothing to attach", func(t *testing.T) {
		c := Client{Dir: t.TempDir()}
		presented.Store(0)
		if _, err := c.attach(t.Context(), e, deps); err == nil || presented.Load() != 0 {
			t.Fatalf("attach = %v after %d call(s)", err, presented.Load())
		}
	})
}
