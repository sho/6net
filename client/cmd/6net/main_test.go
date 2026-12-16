package main

import (
	"bytes"
	"encoding/json"
	"encoding/pem"
	"errors"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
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
	for _, want := range []string{"acme", "beta", "fd06:6e7:0:1::a/64", "fd06:6e7:0:2::a/64"} {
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
	if err := command(t.Context(), []string{"serve"}, nil, &out, &out, check); !errors.Is(err, other) {
		t.Fatalf("interface guard: %v", err)
	}
	if err := command(t.Context(), []string{"serve", "--userspace"}, nil, &out, &out, check); err == nil || !strings.Contains(err.Error(), "not enrolled") {
		t.Fatalf("userspace did not reach state check: %v", err)
	}
}
