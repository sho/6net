package main

import (
	"os"
	"os/signal"
	"slices"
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
	if err := realInstall(t.Context(), sixnet.Service{}, ""); err == nil {
		t.Fatal("an install by an account that is not root passed")
	}
	for _, s := range lost {
		if !signal.Ignored(s) {
			t.Errorf("%v ends the install", s)
		}
	}
}

// An install and an uninstall are told of no hangup, so that none calls them off
// part of the way through. Every other command is.
func TestAnInstallIsNeverToldOfAHangup(t *testing.T) {
	t.Cleanup(func() { signal.Reset(syscall.SIGHUP) })
	for command, told := range map[string]bool{"install": false, "uninstall": false, "serve": true, "leave": true} {
		// As a program starts that nothing had ignore them.
		signal.Notify(make(chan os.Signal, 1), syscall.SIGHUP)
		signal.Reset(syscall.SIGHUP)
		if got := slices.Contains(callsOff([]string{command}), os.Signal(syscall.SIGHUP)); got != told || signal.Ignored(syscall.SIGHUP) == told {
			t.Errorf("%s is told of a hangup: %t, and ignores them: %t", command, got, signal.Ignored(syscall.SIGHUP))
		}
	}
}

// An update goes on after a hangup too: it has the service to restart.
func TestAnUpdateGoesOnAfterAHangup(t *testing.T) {
	updatable(t)
	lost := []os.Signal{syscall.SIGHUP, syscall.SIGPIPE}
	// Another test here may have ignored them, which only waiting for one undoes.
	signal.Notify(make(chan os.Signal, 1), lost...)
	signal.Reset(lost...)
	t.Cleanup(func() { signal.Reset(lost...) })
	if out, code := cli(t, "update"); code != 0 {
		t.Fatalf("update exited %d:\n%s", code, out)
	}
	for _, s := range lost {
		if !signal.Ignored(s) {
			t.Errorf("%v ends the update", s)
		}
	}
}
