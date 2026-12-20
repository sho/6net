package join_test

import (
	"fmt"
	"strings"
	"testing"

	"github.com/sho/6net/client/sixnet"
	"github.com/sho/6net/client/sixnet/exitcodes"
	"github.com/sho/6net/client/sixnet/join"
	"github.com/sho/6net/client/sixnet/state"
)

func TestReadEnvAndRejoinDoors(t *testing.T) {
	dir := t.TempDir()
	vars := map[string]string{
		join.VarHeadURL:         "https://head.example",
		join.VarPreauthKey:      "key-1",
		join.VarEnrollmentID:    "enr-1",
		join.VarNonce:           "nonce-1",
		join.VarGatewayAddr:     "[fd06:6e7:0:1::1]:443",
		join.VarStateDir:        dir,
		join.VarHostname:        "sandbox-1",
		join.VarEphemeral:       "1",
		join.VarGatewayInsecure: "0",
	}
	lookup := func(k string) (string, bool) {
		v, ok := vars[k]
		return v, ok
	}

	env, err := join.ReadEnv(lookup)
	if err != nil {
		t.Fatalf("ReadEnv: %v", err)
	}
	if !env.Ephemeral || env.GatewayInsecure || env.Hostname != "sandbox-1" || env.GatewayAddr.Port() != 443 {
		t.Fatalf("unexpected env: %+v", env)
	}

	// Rejoin mode skips one-shot enrollment vars when node.json exists.
	if err := state.New(dir).SaveNode(state.Node{
		NodeID:         "node-1",
		NodeCredential: "cred",
		HeadURL:        "https://head.example",
		Hostname:       "sandbox-1",
		LastRevision:   state.NoRevision,
	}); err != nil {
		t.Fatal(err)
	}
	delete(vars, join.VarPreauthKey)
	delete(vars, join.VarEnrollmentID)
	delete(vars, join.VarNonce)

	rejoinEnv, err := join.ReadEnvOrRejoin(lookup)
	if err != nil {
		t.Fatalf("ReadEnvOrRejoin: %v", err)
	}
	if rejoinEnv.PreauthKey != "" || rejoinEnv.Nonce != "" {
		t.Fatalf("expected empty one-shot vars on rejoin: %+v", rejoinEnv)
	}
}

func TestEnvFromEnrollmentAndNode(t *testing.T) {
	dir := t.TempDir()
	env, err := join.EnvFromEnrollment(state.Enrollment{
		Origin:       "https://control.example",
		EnrollmentID: "enr-1",
		PreauthKey:   "key-1",
		Nonce:        "nonce-1",
		HeadURL:      "https://head.example",
		GatewayAddr:  "fd06:6e7:0:1::1",
		GatewayPort:  443,
	}, join.EnrollmentOptions{StateDir: dir, Hostname: "srv-1"})
	if err != nil {
		t.Fatalf("EnvFromEnrollment: %v", err)
	}
	if env.Ephemeral || env.GatewayInsecure || env.Hostname != "srv-1" {
		t.Fatalf("unexpected enrollment env: %+v", env)
	}

	nodeEnv, err := join.EnvFromNode(state.Node{
		Origin:      "https://control.example",
		HeadURL:     "https://head.example",
		Hostname:    "srv-1",
		GatewayAddr: "fd06:6e7:0:1::1",
		GatewayPort: 443,
		CAPEM:       "pem",
	}, join.EnrollmentOptions{StateDir: dir, Hostname: "ignored"})
	if err != nil {
		t.Fatalf("EnvFromNode: %v", err)
	}
	if nodeEnv.Hostname != "srv-1" || nodeEnv.PreauthKey != "" {
		t.Fatalf("unexpected node env: %+v", nodeEnv)
	}
}

func TestRunRejectsMissingEnvAndForwardWithInterface(t *testing.T) {
	err := join.Run(t.Context(), join.Options{
		LookupEnv: func(string) (string, bool) { return "", false },
	})
	if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
		t.Fatalf("expected Usage for missing OVERLAY_* env, got code=%d fatal=%v err=%v", code, fatal, err)
	}

	err = join.Run(t.Context(), join.Options{
		Env:     join.Env{HeadURL: "https://head.example", StateDir: t.TempDir(), Hostname: "box", Interface: true},
		Forward: sixnet.ForwardSpec{Kind: "vmrunner", Socket: "/run/vmrunner/door.sock"},
	})
	if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
		t.Fatalf("expected Usage for Forward+Interface, got code=%d fatal=%v err=%v", code, fatal, err)
	}

	if sixnet.HasPeerAPIServer {
		sr, err := sixnet.SiteRuntimeForwardFor("/run/gentility-sites/http.sock")
		if err != nil {
			t.Fatal(err)
		}
		err = join.Run(t.Context(), join.Options{
			LookupEnv: func(string) (string, bool) { return "", false },
			Forward:   sr,
		})
		if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage || !strings.Contains(err.Error(), "ts_omit_peerapiserver") {
			t.Fatalf("expected Usage naming ts_omit_peerapiserver, got code=%d fatal=%v err=%v", code, fatal, err)
		}
	}
}

func TestEnvRedactsSecrets(t *testing.T) {
	env := join.Env{
		Origin:       "https://control.example",
		HeadURL:      "https://head.example",
		PreauthKey:   "secret-preauth-key",
		EnrollmentID: "enr-1",
		Nonce:        "secret-nonce-value",
		StateDir:     "/var/lib/6net",
		Hostname:     "box",
	}
	for _, formatted := range []string{
		fmt.Sprintf("%s", env),
		fmt.Sprintf("%v", env),
		fmt.Sprintf("%+v", env),
		fmt.Sprintf("%#v", env),
		fmt.Sprintf("%v", &env),
		fmt.Sprintf("%+v", &env),
		fmt.Sprintf("%#v", &env),
	} {
		if strings.Contains(formatted, "secret-preauth-key") || strings.Contains(formatted, "secret-nonce-value") {
			t.Fatalf("join.Env leaked secret: %s", formatted)
		}
		if !strings.Contains(formatted, "REDACTED") {
			t.Fatalf("join.Env missing REDACTED marker: %s", formatted)
		}
	}
}
