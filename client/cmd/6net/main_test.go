package main

import (
	"bytes"
	"context"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/sixnet"
)

func TestCLIJoin(t *testing.T) {
	server := httptest.NewTLSServer(nil)
	defer server.Close()
	raw, err := json.Marshal(map[string]any{"enrollment": state.Enrollment{
		EnrollmentID: "id", PreauthKey: "secret-key", Nonce: "secret-nonce", Origin: "https://ignored.example",
		ExpiresAt: time.Now().Add(time.Hour).Format(time.RFC3339), HeadURL: "https://head.example",
		GatewayAddr: "fd06:6e7:0:1::1", GatewayPort: 443, GatewayCA: string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw})),
	}, "replaced": []string{}})
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	path := filepath.Join(dir, "enrollment")
	if err := os.WriteFile(path, raw, 0600); err != nil {
		t.Fatal(err)
	}
	const origin = "https://control.example"
	for _, args := range [][]string{{"--file", path}, {path}, {"-"}, {"--file", "-"}} {
		store := &state.Store{Dir: t.TempDir()}
		t.Setenv("SIXNET_STATE_DIR", store.Dir)
		var output bytes.Buffer
		code := run(t.Context(), append([]string{"join", "--origin", origin, "--stage"}, args...), bytes.NewReader(raw), &output, &output)
		if code != 0 || strings.Contains(output.String(), "secret") {
			t.Fatalf("stage failed %d: %s", code, &output)
		}
		got, err := store.LoadEnrollment()
		if err != nil || got.Origin != origin || got.Nonce != "secret-nonce" {
			t.Fatal("wrong material or origin")
		}
	}
}

func TestCLIRejectsUnsafeInputsWithoutEcho(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("SIXNET_STATE_DIR", dir)
	path := filepath.Join(dir, "secret-file")
	if err := os.WriteFile(path, []byte("secret-nonce"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, 0644); err != nil {
		t.Fatal(err)
	}
	if f, err := openPrivate(path); err == nil {
		f.Close()
		t.Fatal("accepted world-readable material")
	}
	for _, args := range [][]string{{"--nonce", "secret-nonce"}, {"--preauth-key=secret-key"}, {path}, {`{"nonce":"secret-nonce"}`}, {"-"}, {"--file", "-", "secret-key"}} {
		var output bytes.Buffer
		code := run(t.Context(), append([]string{"join", "--origin", "https://control.example", "--stage"}, args...), strings.NewReader("secret-nonce"), &output, &output)
		if code == 0 || strings.Contains(output.String(), "secret") {
			t.Fatalf("bad rejection: %d %s", code, &output)
		}
	}
}

func TestCLIComposedStatus(t *testing.T) {
	s := &state.Store{Dir: t.TempDir()}
	t.Setenv("SIXNET_STATE_DIR", s.Dir)
	if err := s.SaveNode(state.Node{NodeID: "device", NodeCredential: "secret"}); err != nil {
		t.Fatal(err)
	}
	if err := s.SaveStatus(state.Status{WrittenAt: time.Now(), Organizations: []state.OrgStatus{
		{Org: "beta", Address: "fd06:6e7:0:1::a"}, {Org: "acme", Address: "fd06:6e7:0:2::a"},
	}}); err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	if run(t.Context(), []string{"status"}, nil, &out, &out) != 0 || strings.Contains(out.String(), "secret") {
		t.Fatal("status failed")
	}
	for _, want := range []string{"acme", "beta", "fd06:6e7:0:1::a/80", "fd06:6e7:0:2::a/80"} {
		if !strings.Contains(out.String(), want) {
			t.Fatalf("missing %s in %s", want, &out)
		}
	}
}

func TestServiceCommands(t *testing.T) {
	for _, args := range [][]string{{"serve", "--state-dir", "/var/lib/6net", "--interface", "--help"}, {"cleanup", "--interface", "--help"}} {
		var out bytes.Buffer
		if run(t.Context(), args, nil, &out, &out) != 0 {
			t.Fatalf("unsupported unit arguments %v", args)
		}
	}
}

func TestServeUserspaceWithGentilityInstalled(t *testing.T) {
	other := errors.New("Gentility owns the interface")
	check := func(sixnet.Service) error { return other }
	t.Setenv("SIXNET_STATE_DIR", t.TempDir())
	var out bytes.Buffer
	if err := command(t.Context(), []string{"serve"}, nil, &out, &out, check, accountDeps{}); !errors.Is(err, other) {
		t.Fatalf("interface guard: %v", err)
	}
	if err := command(t.Context(), []string{"serve", "--userspace"}, nil, &out, &out, check, accountDeps{}); err == nil || !strings.Contains(err.Error(), "not enrolled") {
		t.Fatalf("userspace did not reach state check: %v", err)
	}
}

// --socks5 and --forward-shares are for a node in userspace, and the proxy
// listens only on this machine. Each refusal is made before anything is
// joined, and is a usage error: a supervisor does not start it again.
func TestServeRefusesUserspaceTrafficItCannotCarry(t *testing.T) {
	check := func(sixnet.Service) error { return nil }
	t.Setenv("SIXNET_STATE_DIR", t.TempDir())
	password := filepath.Join(t.TempDir(), "password")
	if err := os.WriteFile(password, []byte("open sesame, open sesame\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	// Short enough to be one a person chose, and so to be guessed: nothing
	// counts the wrong ones.
	chosen := filepath.Join(t.TempDir(), "password")
	if err := os.WriteFile(chosen, []byte("open sesame\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, args := range [][]string{
		{"serve", "--userspace", "--socks5", "127.0.0.1:1080", "--socks5-password-file", chosen},
		{"serve", "--userspace", "--socks5", "unix:/" + strings.Repeat("a-long-directory/", 8) + "socks"},
		{"serve", "--socks5", "127.0.0.1:1080"},
		{"serve", "--interface", "--socks5", "127.0.0.1:1080"},
		{"serve", "--forward-shares"},
		{"serve", "--userspace", "--socks5", "0.0.0.0:1080"},
		{"serve", "--userspace", "--socks5", "[::]:1080"},
		{"serve", "--userspace", "--socks5", "192.168.1.5:1080"},
		{"serve", "--userspace", "--socks5", "localhost:1080"},
		{"serve", "--userspace", "--socks5", "unix:relative/socket"},
		{"serve", "--userspace", "--socks5-password-file", password},
		{"serve", "--userspace", "--socks5", "127.0.0.1:1080", "--socks5-password-file", filepath.Join(t.TempDir(), "missing")},
		{"join", "--userspace", "--socks5", "127.0.0.1:1080", "--origin", "https://control.example", "-"},
		// --forward is for a node in userspace that does nothing else for
		// others, and names a kind as the control plane spells one.
		{"serve", "--forward", "printer=/run/printer.sock"},
		{"serve", "--interface", "--forward", "printer=/run/printer.sock"},
		{"serve", "--userspace", "--forward", "printer=/run/printer.sock", "--forward-shares"},
		{"serve", "--userspace", "--forward", "Printer=/run/printer.sock"},
		{"serve", "--userspace", "--forward", "printer=run/printer.sock"},
		{"serve", "--userspace", "--forward", "printer@Acme=/run/printer.sock"},
		{"serve", "--userspace", "--forward", "printer@=/run/printer.sock"},
		{"serve", "--userspace", "--forward", "printer"},
		// Given and empty is not "not given": a unit whose variable is unset
		// starts no device that forwards nothing.
		{"serve", "--userspace", "--forward", ""},
		{"serve", "--userspace", "--forward="},
		{"serve", "--userspace", "--forward", "", "--forward-shares"},
		{"daemon", "--userspace", "--forward", ""},
		// One forward a process.
		{"serve", "--userspace", "--forward", "printer=/run/printer.sock", "--forward", "printer=/run/other.sock"},
		{"serve", "--userspace", "--forward", "", "--forward", "printer=/run/printer.sock"},
		{"serve", "--userspace", "--forward", "site_runtime=/run/6net-sites/http.sock"},
		{"join", "--userspace", "--forward", "printer=/run/printer.sock", "--origin", "https://control.example", "-"},
	} {
		var out bytes.Buffer
		err := command(t.Context(), args, strings.NewReader(""), &out, &out, check, accountDeps{})
		// Not being enrolled is a usage error too, and is not the one meant:
		// these are refused before the state directory is looked at.
		if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage || strings.Contains(err.Error(), "not enrolled") {
			t.Errorf("%v: %v, want a usage error about the flags", args, err)
		}
		if strings.Contains(fmt.Sprint(err), "sesame") {
			t.Errorf("%v: the refusal carries the password: %v", args, err)
		}
	}

	// What it does take reaches the state check, which is the first thing
	// that needs an enrolment.
	for _, args := range [][]string{
		{"serve", "--userspace", "--socks5", "127.0.0.1:0", "--forward-shares"},
		{"serve", "--userspace", "--socks5", "[::1]:1080", "--socks5-password-file", password},
		{"serve", "--userspace", "--socks5", "unix:/run/6net/socks"},
		{"serve", "--userspace", "--forward-shares"},
		{"serve", "--userspace", "--forward", "vmrunner=/run/vmrunner/door.sock"},
		{"serve", "--userspace", "--forward", "printer=/run/printer.sock"},
		{"serve", "--userspace", "--forward", "printer@acme=/run/printer.sock"},
		{"serve", "--userspace", "--forward", "printer@0195c0de-aaaa-7000-8000-00000000000a=/run/printer.sock"},
		{"serve", "--userspace", "--forward", "printer=/run/printer.sock", "--socks5", "127.0.0.1:0"},
	} {
		var out bytes.Buffer
		if err := command(t.Context(), args, nil, &out, &out, check, accountDeps{}); err == nil || !strings.Contains(err.Error(), "not enrolled") {
			t.Errorf("%v did not reach the state check: %v", args, err)
		}
	}
}

// What a supervisor and a person see of a revoked device: serve exits 3 and
// says what to do, and status then says revoked and exits 0.
func TestServeExitsThreeOnceRevokedAndStatusSaysSo(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	s := &state.Store{Dir: t.TempDir()}
	t.Setenv("SIXNET_STATE_DIR", s.Dir)
	head.Enroll(t, ctx, filepath.Join(s.Dir, state.TSNetDir))
	if err := s.SaveNode(state.Node{
		NodeID: "device", NodeCredential: "secret", HeadURL: head.URL, Hostname: "device",
		GatewayAddr: "fd06:6e7:0:1::1", GatewayPort: 443, CAPEM: "unused",
	}); err != nil {
		t.Fatal(err)
	}

	head.Answer(tsnodetest.LateNodeNotFound)
	var out bytes.Buffer
	if code := run(ctx, []string{"serve", "--userspace"}, nil, &out, &out); code != 3 || !strings.Contains(out.String(), "this device was revoked") {
		t.Fatalf("serve exited %d: %s", code, &out)
	}
	if strings.Contains(out.String(), "joined as") {
		t.Fatalf("serve joined on what the head no longer says: %s", &out)
	}

	for args, want := range map[string]string{"status": "sudo 6net leave", "status --json": `"state":"revoked"`} {
		out.Reset()
		if code := run(ctx, strings.Fields(args), nil, &out, &out); code != 0 || !strings.Contains(out.String(), want) || strings.Contains(out.String(), "secret") {
			t.Fatalf("%s exited %d: %s", args, code, &out)
		}
	}
}
