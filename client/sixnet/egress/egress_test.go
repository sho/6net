package egress_test

import (
	"fmt"
	"net/netip"
	"strings"
	"testing"

	"github.com/sho/6net/client/sixnet"
	"github.com/sho/6net/client/sixnet/egress"
	"github.com/sho/6net/client/sixnet/exitcodes"
	"github.com/sho/6net/client/sixnet/join"
)

func TestProxyListenAddr(t *testing.T) {
	addr, err := egress.ProxyListenAddr(func(string) (string, bool) { return "", false })
	if err != nil || addr != "127.0.0.1:0" {
		t.Fatalf("default ProxyListenAddr = (%q, %v)", addr, err)
	}

	addr, err = egress.ProxyListenAddr(func(k string) (string, bool) {
		if k == join.VarProxyPort {
			return "18080", true
		}
		return "", false
	})
	if err != nil || addr != "127.0.0.1:18080" {
		t.Fatalf("pinned ProxyListenAddr = (%q, %v)", addr, err)
	}

	for _, bad := range []string{"0", "-1", "65536", "not-a-port"} {
		_, err := egress.ProxyListenAddr(func(k string) (string, bool) {
			if k == join.VarProxyPort {
				return bad, true
			}
			return "", false
		})
		if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
			t.Fatalf("bad port %q: expected Usage, got code=%d fatal=%v err=%v", bad, code, fatal, err)
		}
	}
}

func TestRunProxyAndRunRelayPreflightValidation(t *testing.T) {
	// Non-loopback ListenAddr must be rejected with Usage before touching the overlay.
	err := egress.RunProxy(t.Context(), egress.ProxyOptions{
		ListenAddr: "0.0.0.0:8080",
		LookupEnv:  func(string) (string, bool) { return "", false },
	})
	if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
		t.Fatalf("expected Usage for non-loopback ListenAddr, got code=%d fatal=%v err=%v", code, fatal, err)
	}

	// Missing env in RunProxy and RunRelay must return Usage.
	err = egress.RunProxy(t.Context(), egress.ProxyOptions{
		LookupEnv: func(string) (string, bool) { return "", false },
	})
	if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
		t.Fatalf("RunProxy missing env: expected Usage, got code=%d fatal=%v err=%v", code, fatal, err)
	}

	err = egress.RunRelay(t.Context(), egress.RelayOptions{
		LookupEnv: func(string) (string, bool) { return "", false },
	})
	if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
		t.Fatalf("RunRelay missing env: expected Usage, got code=%d fatal=%v err=%v", code, fatal, err)
	}

	// Relative or malformed SiteRuntimeSocket must be rejected with Usage.
	err = egress.RunProxy(t.Context(), egress.ProxyOptions{
		SiteRuntime:       true,
		SiteRuntimeSocket: "relative/http.sock",
		LookupEnv:         func(string) (string, bool) { return "", false },
	})
	if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
		t.Fatalf("invalid SiteRuntimeSocket: expected Usage, got code=%d fatal=%v err=%v", code, fatal, err)
	}

	// SiteRuntime with custom trusted socket must still enforce ts_omit_peerapiserver when PeerAPI is compiled in.
	err = egress.RunProxy(t.Context(), egress.ProxyOptions{
		SiteRuntime:       true,
		SiteRuntimeSocket: "/run/gentility-sites/http.sock",
		LookupEnv:         func(string) (string, bool) { return "", false },
	})
	if sixnet.HasPeerAPIServer {
		if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage || !strings.Contains(err.Error(), "ts_omit_peerapiserver") {
			t.Fatalf("SiteRuntime with PeerAPI enabled: expected Usage naming ts_omit_peerapiserver, got code=%d fatal=%v err=%v", code, fatal, err)
		}
	} else {
		// In restricted builds, SiteRuntimeSocket validation passes and fails later on missing OVERLAY_* env.
		if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage || strings.Contains(err.Error(), "ts_omit_peerapiserver") {
			t.Fatalf("SiteRuntime in restricted build: expected env Usage error, got code=%d fatal=%v err=%v", code, fatal, err)
		}
	}
}

func TestEgressEnvRedactsSecrets(t *testing.T) {
	env := egress.Env{
		HeadURL:    "https://head.example",
		PreauthKey: "secret-egress-preauth",
		Nonce:      "secret-egress-nonce",
		Hostname:   "relay",
	}
	for _, formatted := range []string{
		fmt.Sprintf("%v", env),
		fmt.Sprintf("%+v", env),
		fmt.Sprintf("%#v", env),
		fmt.Sprintf("%v", &env),
	} {
		if strings.Contains(formatted, "secret-egress") || !strings.Contains(formatted, "REDACTED") {
			t.Fatalf("egress.Env leaked secret: %s", formatted)
		}
	}
}

func TestCheckTargetAndCheckResolved(t *testing.T) {
	if err := egress.CheckTarget("example.com", nil); err != nil {
		t.Fatalf("CheckTarget public hostname: %v", err)
	}
	if err := egress.CheckTarget("127.0.0.1", nil); err == nil {
		t.Fatal("expected loopback target to be rejected")
	}
	if err := egress.CheckResolved([]netip.Addr{netip.MustParseAddr("10.0.0.1")}); err == nil {
		t.Fatal("expected RFC 1918 IP to be rejected")
	}
	if err := egress.CheckResolved([]netip.Addr{netip.MustParseAddr("93.184.216.34")}); err != nil {
		t.Fatalf("expected public IPv4 to pass, got %v", err)
	}
}
