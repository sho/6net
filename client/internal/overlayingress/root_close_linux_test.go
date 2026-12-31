//go:build linux && interface_root

package overlayingress

import (
	"errors"
	"net"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/nftables"
)

// Close lets go of the overlay interface before it removes a table: at the
// moment the first table goes, an interface nobody else holds is gone.
func TestCloseLetsTheInterfaceGoBeforeItsTables(t *testing.T) {
	rooted(t)
	const name = "oiclose0"
	filter, err := Install(name, range48, t.Logf)
	if err != nil {
		t.Fatal(err)
	}
	dev, err := tunNamed(name)
	if err != nil {
		t.Fatal(err)
	}
	if err := filter.Hold(dev); err != nil {
		t.Fatal(err)
	}
	if err := dev.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := net.InterfaceByName(name); err != nil {
		t.Fatalf("the filter does not hold the interface: %v", err)
	}
	was := removeTable
	t.Cleanup(func() { removeTable = was })
	asked := false
	removeTable = func(held *kept, table string) error {
		if table == tableName(name) {
			asked = true
			if _, err := net.InterfaceByName(name); err == nil {
				t.Error("the first table is being removed and the interface is still there")
			}
		}
		return was(held, table)
	}
	if err := filter.Close(); err != nil {
		t.Fatal(err)
	}
	if !asked {
		t.Fatal("the first table was not removed")
	}
}

// A table that is replaced is replaced in one transaction: whoever listens to
// the kernel hears the old one go and the new one come under one generation.
func TestATableIsReplacedInOneTransaction(t *testing.T) {
	rooted(t)
	const name = "oiswap0"
	if _, _, err := install(&kept{plain: true}, name, range48); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { Remove(name) })
	c, err := nftables.New(nftables.AsLasting())
	if err != nil {
		t.Fatal(err)
	}
	defer c.CloseLasting()
	monitor := nftables.NewMonitor(nftables.WithMonitorEventBuffer(256))
	groups, err := c.AddGenerationalMonitor(monitor)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := install(&kept{plain: true}, name, range48); err != nil {
		t.Fatal(err)
	}
	for group := range groups {
		var gone, made bool
		for _, change := range group.Changes {
			if table, is := change.Data.(*nftables.Table); is && table.Name == tableName(name) {
				gone = gone || change.Type == nftables.MonitorEventTypeDelTable
				made = made || change.Type == nftables.MonitorEventTypeNewTable
			}
		}
		if gone || made {
			if !gone || !made {
				t.Fatalf("one transaction removed the table (%v) or made it (%v), want both in one", gone, made)
			}
			return
		}
	}
}

// A filter that is out and could not be put back is tried again every
// retryEvery, with nothing in the kernel changing to bring the look on.
func TestAFilterThatCouldNotBePutBackIsTriedAgain(t *testing.T) {
	rooted(t)
	const name = "oiagain0"
	wasInstall, wasOwners := installTable, tableOwners
	t.Cleanup(func() { installTable, tableOwners = wasInstall, wasOwners })
	tableOwners = false
	var refused atomic.Bool
	installTable = func(held *kept, tun string, overlay netip.Prefix) ([]string, error, error) {
		if refused.Load() {
			return nil, nil, errors.New("refused for now")
		}
		return wasInstall(held, tun, overlay)
	}
	filter, err := Install(name, range48, t.Logf)
	if err != nil {
		t.Fatal(err)
	}
	defer filter.Close()
	refused.Store(true)
	c, err := nftables.New()
	if err != nil {
		t.Fatal(err)
	}
	c.DelTable(&nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName(name)})
	if err := c.Flush(); err != nil {
		t.Fatal(err)
	}
	for start := time.Now(); !filter.State().Lost; time.Sleep(10 * time.Millisecond) {
		if time.Since(start) > 5*time.Second {
			t.Fatalf("%+v, want it lost", filter.State())
		}
	}
	refused.Store(false)
	for start := time.Now(); !filter.State().Installed; time.Sleep(10 * time.Millisecond) {
		if time.Since(start) > 5*retryEvery {
			t.Fatalf("%v after it could be, the filter is not back: %+v", time.Since(start).Round(time.Millisecond), filter.State())
		}
	}
}

// Clean-up beside a daemon that has its second table only, and not the lock,
// leaves that table and is no error.
func TestCleanUpLeavesATableItsOwnerStillHas(t *testing.T) {
	rooted(t)
	if !ownersHere(t) {
		t.Skip("this kernel has no table owners")
	}
	const name = "oiclean0"
	was := lockDirs
	lockDirs = []string{t.TempDir() + "/none"}
	filter, err := Install(name, range48, t.Logf)
	lockDirs = was
	if err != nil {
		t.Fatal(err)
	}
	defer filter.Close()
	if state := filter.State(); state.Tables != TablesOwned {
		t.Fatalf("%+v, want the second table only", state)
	}
	if err := Remove(name); err != nil {
		t.Errorf("Remove beside it: %v", err)
	}
	if !strings.Contains(listing(), ownedName(name)) {
		t.Error("the table went")
	}
}
