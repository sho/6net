package main

import (
	"os"
	"os/signal"
	"syscall"
	"testing"

	"github.com/sho/6net/client/sixnet"
)

// An install that stopped the service has it to start again, whatever becomes
// of the session it was typed in.
func TestAnInstallGoesOnAfterAHangup(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root's install would be one")
	}
	lost := []os.Signal{syscall.SIGHUP, syscall.SIGPIPE}
	t.Cleanup(func() { signal.Reset(lost...) })
	if err := installService(t.Context(), sixnet.Service{}, ""); err == nil {
		t.Fatal("an install by an account that is not root passed")
	}
	for _, s := range lost {
		if !signal.Ignored(s) {
			t.Errorf("%v ends the install", s)
		}
	}
}
