//go:build linux && interface_root

package tsnode

import (
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"tailscale.com/net/netmon"
	"tailscale.com/net/tstun"
	"tailscale.com/tsd"
	"tailscale.com/util/eventbus"
	"tailscale.com/wgengine/router"
)

// The OS router a start makes puts a rule of its own back when something else
// deletes it, and is closed at once while the engine says which ports it
// listens on, as a start that fails and a stop may close it.
func TestAFailedStartsRouterIsClosedWhilePortsAreSaid(t *testing.T) {
	if os.Geteuid() != 0 || !JoinAsked {
		t.Skip("needs root, and OVERLAY_INGRESS_JOIN=1 on a machine that is thrown away")
	}
	bus := tsd.NewSystem().Bus.Get()
	defer bus.Close()
	netMon, err := netmon.New(bus, t.Logf)
	if err != nil {
		t.Fatal(err)
	}
	netMon.Start()
	defer netMon.Close()
	own, closeOwn := routerBus(bus)
	defer closeOwn()
	dev, _, err := tstun.New(t.Logf, "6net0")
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	inner, err := router.New(t.Logf, dev, netMon, nil, own)
	if err != nil {
		t.Fatal(err)
	}
	rtr := &overlayRouter{Router: inner, logf: t.Logf}
	if err := rtr.Up(); err != nil {
		t.Fatal(err)
	}

	// The last of its rules, which leads to its own table.
	there := func() bool {
		out, err := exec.Command("ip", "-6", "rule", "show").CombinedOutput()
		if err != nil {
			t.Fatalf("%v: %s", err, out)
		}
		return strings.Contains(string(out), "5170:")
	}
	if !there() {
		t.Fatal("the router has no rule at 5170, and the test shows nothing")
	}
	// Both families', as what flushes the rules of others does.
	for _, family := range []string{"-6", "-4"} {
		if out, err := exec.Command("ip", family, "rule", "del", "pref", "5170").CombinedOutput(); err != nil {
			t.Fatalf("%v: %s", err, out)
		}
	}
	for end := time.Now().Add(10 * time.Second); !there(); time.Sleep(50 * time.Millisecond) {
		if time.Now().After(end) {
			t.Error("a rule of the router's that was deleted is not put back")
			break
		}
	}

	stop, stopped := make(chan struct{}), make(chan struct{})
	port := eventbus.Publish[router.PortUpdate](bus.Client("ports"))
	go func() {
		defer close(stopped)
		for {
			select {
			case <-stop:
				return
			default:
				port.Publish(router.PortUpdate{UDPPort: 41641, EndpointNetwork: "udp6"})
			}
		}
	}()
	time.Sleep(100 * time.Millisecond)
	began := time.Now()
	if err := rtr.Close(); err != nil {
		t.Errorf("closing it: %v", err)
	}
	if took := time.Since(began); took > 5*time.Second {
		t.Errorf("closing it took %s", took.Round(time.Second))
	}
	close(stop)
	<-stopped
	if there() {
		t.Error("the router's rule is still there after its close")
	}
}
