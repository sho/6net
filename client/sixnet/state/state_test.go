package state_test

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/rotationtest"
	"github.com/sho/6net/client/sixnet/state"
)

func TestStoreNodeEnrollmentStatusAndPermissions(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	store := state.New(dir)

	if _, err := store.LoadNode(); !state.IsNotEnrolled(err) {
		t.Fatalf("expected ErrNotEnrolled, got %v", err)
	}
	if _, err := store.LoadEnrollment(); !state.IsNoEnrollment(err) {
		t.Fatalf("expected ErrNoEnrollment, got %v", err)
	}
	if _, err := store.LoadStatus(); !state.IsNoStatus(err) {
		t.Fatalf("expected ErrNoStatus, got %v", err)
	}

	enrollment := state.Enrollment{
		Origin:       "https://control.example",
		EnrollmentID: "enr-1",
		PreauthKey:   "super-secret-preauth",
		Nonce:        "super-secret-nonce",
		HeadURL:      "https://head.example",
		ExpiresAt:    time.Now().Add(time.Hour).Format(time.RFC3339),
		GatewayAddr:  "fd06:6e7:0:1::1",
		GatewayPort:  443,
	}
	if s := enrollment.String(); strings.Contains(s, "super-secret") {
		t.Fatalf("Enrollment.String leaked secret: %s", s)
	}
	if err := store.SaveEnrollment(enrollment); err != nil {
		t.Fatal(err)
	}
	if !store.Unexchanged() || !store.HoldsMachine() {
		t.Fatal("expected staged enrollment to be Unexchanged and HoldsMachine")
	}
	info, err := os.Stat(filepath.Join(dir, "enrollment.json"))
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatalf("enrollment.json mode = %v, err = %v", info.Mode().Perm(), err)
	}

	node := state.Node{
		Origin:         "https://control.example",
		NodeID:         "node-1",
		NodeCredential: "super-secret-cred",
		RuntimeToken:   "super-secret-runtime",
		LastRevision:   state.NoRevision,
		HeadURL:        "https://head.example",
		Hostname:       "box",
	}
	if s := node.String(); strings.Contains(s, "super-secret") {
		t.Fatalf("Node.String leaked secret: %s", s)
	}
	if err := store.SaveNode(node); err != nil {
		t.Fatal(err)
	}
	if store.Unexchanged() {
		t.Fatal("expected exchanged node not to report Unexchanged")
	}
	if err := store.RecordOrigin("https://other.example"); err == nil {
		t.Fatal("expected origin mismatch error")
	} else {
		var mismatch *state.OriginMismatchError
		if !errors.As(err, &mismatch) {
			t.Fatalf("expected OriginMismatchError, got %T: %v", err, err)
		}
	}
	if err := store.AdvanceRevision(5); err != nil {
		t.Fatal(err)
	}
	if err := store.RecordGateway("fd06:6e7:0:1::1", 443, "pem"); err == nil {
		t.Fatal("expected roots that cannot be read to be rejected")
	}
	if err := store.RecordGateway("fd06:6e7:0:1::1", 443, rotationtest.NewRoot(t, "root").PEM); err != nil {
		t.Fatal(err)
	}
	loaded, err := store.LoadNode()
	if err != nil || loaded.LastRevision != 5 || loaded.GatewayAddr != "fd06:6e7:0:1::1" {
		t.Fatalf("unexpected loaded node: %+v err=%v", loaded, err)
	}

	if err := state.ValidateGateway("127.0.0.1", 443); err == nil {
		t.Fatal("expected non-overlay gateway to be rejected")
	}
	if err := state.ValidateGateway("fd06:6e7:0:1::1", 443); err != nil {
		t.Fatalf("ValidateGateway valid: %v", err)
	}

	now := time.Now().UTC().Truncate(time.Second)
	if err := store.SaveStatus(state.Status{WrittenAt: now, Revision: 5}); err != nil {
		t.Fatal(err)
	}
	statusInfo, err := os.Stat(filepath.Join(dir, "status.json"))
	if err != nil || statusInfo.Mode().Perm() != 0644 {
		t.Fatalf("status.json mode = %v, err = %v", statusInfo.Mode().Perm(), err)
	}
	if err := store.SaveNetCheck(state.NetCheck{WrittenAt: now}); err != nil {
		t.Fatal(err)
	}
	checkInfo, err := os.Stat(filepath.Join(dir, "net-check.json"))
	if err != nil || checkInfo.Mode().Perm() != 0600 {
		t.Fatalf("net-check.json mode = %v, err = %v", checkInfo.Mode().Perm(), err)
	}
	if _, err := store.LoadNetCheck(); err != nil {
		t.Fatal(err)
	}

	if err := store.ClearIdentity(); err != nil {
		t.Fatal(err)
	}
	if err := store.ClearEnrollment(); err != nil {
		t.Fatal(err)
	}
	if store.HoldsMachine() {
		t.Fatal("expected clean store after ClearIdentity + ClearEnrollment")
	}
}
