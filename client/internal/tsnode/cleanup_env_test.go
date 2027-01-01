package tsnode

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"

	"tailscale.com/health"
	"tailscale.com/net/netmon"
	"tailscale.com/types/logger"
	"tailscale.com/util/eventbus"

	"github.com/sho/6net/client/internal/product"
	"github.com/sho/6net/client/internal/sysenv"
)

// The resolver cleanup is upstream's, and finds resolvconf through the
// process's PATH. Root's PATH may have somebody else's resolvconf first in
// it, and that one must not be what is found, nor anything of the caller's
// environment handed to what is.
func TestTheResolverCleanupFindsNothingThroughTheCallersPath(t *testing.T) {
	was := os.Environ()
	t.Cleanup(func() {
		os.Clearenv()
		for _, entry := range was {
			if name, value, ok := strings.Cut(entry, "="); ok && name != "" {
				os.Setenv(name, value)
			}
		}
	})
	planted := t.TempDir()
	ran := filepath.Join(planted, "ran")
	if err := os.WriteFile(filepath.Join(planted, "resolvconf"), []byte("#!/bin/sh\necho ran > "+ran+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	os.Setenv("PATH", planted+string(os.PathListSeparator)+os.Getenv("PATH"))
	os.Setenv("LD_PRELOAD_OF_SOMEBODY", "/tmp/x.so")

	var found string
	var foundErr error
	var environment []string
	previous := dnsCleanUp
	dnsCleanUp = func(logger.Logf, *netmon.Monitor, *eventbus.Bus, *health.Tracker, string) {
		// What upstream does first: look for resolvconf and run it.
		found, foundErr = exec.LookPath("resolvconf")
		if foundErr == nil && filepath.Dir(found) == planted {
			exec.Command("resolvconf", "--version").Run()
		}
		environment = os.Environ()
	}
	t.Cleanup(func() { dnsCleanUp = previous })
	// The filter's removal is restore's too, and is not to reach this machine.
	var removed []string
	previousRemove := removeIngress
	removeIngress = func(tun string) error { removed = append(removed, tun); return nil }
	t.Cleanup(func() { removeIngress = previousRemove })

	if err := restore(t.Logf, product.Default()); err != nil {
		t.Fatal(err)
	}
	if environment == nil {
		t.Fatal("the resolver cleanup was not run")
	}
	if want := []string{tunName(runtime.GOOS, product.Default())}; !slices.Equal(removed, want) {
		t.Errorf("the overlay ingress filter was removed for %q, want %q", removed, want)
	}
	if foundErr == nil && filepath.Dir(found) == planted {
		t.Errorf("resolvconf was found in the caller's PATH, at %s", found)
	}
	if _, err := os.Stat(ran); err == nil {
		t.Error("the resolvconf planted in the caller's PATH was run")
	}
	slices.Sort(environment)
	want := sysenv.Env()
	slices.Sort(want)
	if !slices.Equal(environment, want) {
		t.Errorf("the cleanup ran with the environment %q, want %q", environment, want)
	}
}
