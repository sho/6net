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
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/sysenv"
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

// The two switches for a node whose overlay ingress filter is missing are
// each a flag and a variable, and off without either: the daemon is run with
// what they say. A variable takes a yes or a no, and anything else is a usage
// error, so that a switch somebody meant to set is never quietly off.
func TestTheFilterSwitchesAreFlagsAndVariables(t *testing.T) {
	was := runClient
	t.Cleanup(func() { runClient = was })
	putBackTheEnvironment(t) // A start in interface mode settles it.
	var ran []sixnet.Client
	runClient = func(_ context.Context, c sixnet.Client) error { ran = append(ran, c); return nil }
	owner := func(sixnet.Service) error { return nil }
	try := func(args ...string) (sixnet.Client, error) {
		t.Helper()
		ran = nil
		var output bytes.Buffer
		args = append([]string{"serve", "--state-dir", filepath.Join(t.TempDir(), "state")}, args...)
		err := command(t.Context(), args, strings.NewReader(""), &output, &output, owner, defaultAccountDeps(&output))
		if err != nil {
			if len(ran) != 0 {
				t.Fatalf("%q was refused (%v) and ran the daemon all the same", args, err)
			}
			return sixnet.Client{}, err
		}
		if len(ran) != 1 {
			t.Fatalf("%q ran the daemon %d times", args, len(ran))
		}
		return ran[0], nil
	}
	serve := func(args ...string) sixnet.Client {
		t.Helper()
		c, err := try(args...)
		if err != nil {
			t.Fatalf("%q: %v", args, err)
		}
		return c
	}
	p := sixnet.DefaultProduct()
	if p.RequireFilterEnv != "SIXNET_REQUIRE_INGRESS_FILTER" || p.AllowUnfilteredEnv != "SIXNET_ALLOW_UNFILTERED_INTERFACE" {
		t.Fatalf("the variables are %q and %q", p.RequireFilterEnv, p.AllowUnfilteredEnv)
	}
	t.Setenv(p.RequireFilterEnv, "")
	t.Setenv(p.AllowUnfilteredEnv, "")
	if c := serve(); c.RequireIngressFilter || c.AllowUnfilteredInterface {
		t.Errorf("with neither flag nor variable: required %v, allowed %v", c.RequireIngressFilter, c.AllowUnfilteredInterface)
	}
	if c := serve("--require-ingress-filter"); !c.RequireIngressFilter || c.AllowUnfilteredInterface {
		t.Errorf("with --require-ingress-filter: required %v, allowed %v", c.RequireIngressFilter, c.AllowUnfilteredInterface)
	}
	if c := serve("--allow-unfiltered-interface"); c.RequireIngressFilter || !c.AllowUnfilteredInterface {
		t.Errorf("with --allow-unfiltered-interface: required %v, allowed %v", c.RequireIngressFilter, c.AllowUnfilteredInterface)
	}

	// Each variable alone, with every value it takes and some it does not.
	for _, variable := range []string{p.RequireFilterEnv, p.AllowUnfilteredEnv} {
		is := func(c sixnet.Client) bool {
			if variable == p.RequireFilterEnv {
				return c.RequireIngressFilter && !c.AllowUnfilteredInterface
			}
			return c.AllowUnfilteredInterface && !c.RequireIngressFilter
		}
		for _, yes := range []string{"1", "true", "TRUE", "yes", "on", " On "} {
			t.Setenv(variable, yes)
			if !is(serve()) {
				t.Errorf("%s=%q does not turn its switch on, and only it", variable, yes)
			}
		}
		for _, no := range []string{"", "0", "false", "no", "OFF"} {
			t.Setenv(variable, no)
			if c := serve(); c.RequireIngressFilter || c.AllowUnfilteredInterface {
				t.Errorf("%s=%q turns a switch on", variable, no)
			}
		}
		for _, neither := range []string{"2", "enabled", "y", " ", "1 yes"} {
			t.Setenv(variable, neither)
			_, err := try()
			if code, _ := exitcodes.Of(err); err == nil || code != exitcodes.Usage || !strings.Contains(err.Error(), fmt.Sprintf("%s=%q", variable, neither)) {
				t.Errorf("%s=%q: %v (exit %d), want a usage error naming it", variable, neither, err, code)
			}
			// A command that has no such flag does not read the variable.
			var output bytes.Buffer
			if err := command(t.Context(), []string{"version"}, strings.NewReader(""), &output, &output, owner, defaultAccountDeps(&output)); err != nil {
				t.Errorf("%s=%q: `6net version` is refused: %v", variable, neither, err)
			}
		}
		t.Setenv(variable, "")
	}

	// The two together are refused, however each was said.
	for what, set := range map[string]func() []string{
		"both flags": func() []string { return []string{"--require-ingress-filter", "--allow-unfiltered-interface"} },
		"the strict flag and the other's variable": func() []string {
			t.Setenv(p.AllowUnfilteredEnv, "yes")
			return []string{"--require-ingress-filter"}
		},
		"the strict variable and the other's flag": func() []string {
			t.Setenv(p.RequireFilterEnv, "true")
			return []string{"--allow-unfiltered-interface"}
		},
		"both variables": func() []string {
			t.Setenv(p.RequireFilterEnv, "1")
			t.Setenv(p.AllowUnfilteredEnv, "1")
			return nil
		},
	} {
		t.Setenv(p.RequireFilterEnv, "")
		t.Setenv(p.AllowUnfilteredEnv, "")
		_, err := try(set()...)
		if code, _ := exitcodes.Of(err); err == nil || code != exitcodes.Usage || !strings.Contains(err.Error(), "and not both") {
			t.Errorf("%s: %v (exit %d), want a usage error", what, err, code)
		}
	}

	for _, line := range []string{
		"6net join --origin https://control.example [--stage] [--userspace] [--yes] [--require-ingress-filter] [--file] PATH|-\n",
		"[--forward-shares | --forward KIND[@ORG]=SOCKET]] [--require-ingress-filter | --allow-unfiltered-interface]\n",
		"[--require-ingress-filter | --allow-unfiltered-interface]\n6net uninstall",
		"SIXNET_REQUIRE_INGRESS_FILTER", "SIXNET_ALLOW_UNFILTERED_INTERFACE",
	} {
		if !strings.Contains(usage, line) {
			t.Errorf("the usage does not say %q", line)
		}
	}
}

// A staged join runs no node, so the strict switch given to it would be taken
// and do nothing. It is refused as a usage error, before anything is read or
// written, naming the commands the switch belongs to.
func TestAStagedJoinRefusesTheStrictSwitch(t *testing.T) {
	t.Setenv(sixnet.DefaultProduct().RequireFilterEnv, "")
	dir := filepath.Join(t.TempDir(), "state")
	var output bytes.Buffer
	err := command(t.Context(), []string{"join", "--stage", "--require-ingress-filter", "--origin", "https://control.example", "--state-dir", dir, "-"},
		strings.NewReader("not read"), &output, &output, func(sixnet.Service) error { return nil }, defaultAccountDeps(&output))
	if code, _ := exitcodes.Of(err); err == nil || code != exitcodes.Usage {
		t.Fatalf("join --stage --require-ingress-filter: %v (exit %d), want a usage error", err, code)
	}
	for _, want := range []string{"does nothing with --stage", "`6net install` or `6net serve`"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("the refusal does not say %q: %v", want, err)
		}
	}
	if _, statErr := os.Stat(dir); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatalf("a refused staged join left its state directory: %v", statErr)
	}
}

// putBackTheEnvironment has this process's environment be at the end of a test
// what it is now.
func putBackTheEnvironment(t *testing.T) {
	was := os.Environ()
	t.Cleanup(func() { setEnvironment(was) })
}

func setEnvironment(environment []string) {
	os.Clearenv()
	for _, entry := range environment {
		name, value, _ := strings.Cut(entry, "=")
		os.Setenv(name, value)
	}
}

// A daemon in interface mode is run with a PATH of the system's directories,
// whatever it was started with, and with what it knows of the rest of its
// environment. What it does not keep it names once, and not what that held. One
// in userspace mode, and a join that runs none, change nothing and say nothing.
func TestADaemonInInterfaceModeRunsInAnEnvironmentOfItsOwn(t *testing.T) {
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
	wasRun, wasEuid, wasCheck, wasIPv6 := runClient, euid, checkIngress, checkIPv6
	t.Cleanup(func() { runClient, euid, checkIngress, checkIPv6 = wasRun, wasEuid, wasCheck, wasIPv6 })
	checkIPv6 = func() error { return nil }
	euid = func() int { return 0 }
	checkIngress = func(sixnet.ProductConfig) error { return nil }
	environ := func() []string { return slices.Sorted(slices.Values(os.Environ())) }
	var during []string
	ran := 0
	runClient = func(context.Context, sixnet.Client) error {
		during = environ()
		ran++
		return nil
	}
	// The environment of each run is this one, and the test's is put back.
	given := []string{
		"HTTPS_PROXY=http://proxy.example:3128", "IPTABLES_ANY=secret-value", "LANG=de_DE.UTF-8", "OVERLAY_LEAVE_WITHDRAWN_OPEN=0",
		"OVERLAY_OTHER=1", "PATH=/somebody/elses:/usr/bin", "SIXNET_NET_DEBUG=0", "SIXNET_OTHER=1",
		"SIXNET_REQUIRE_INGRESS_FILTER=0", "TS_DEBUG_USE_IP_COMMAND=true",
	}
	system := []string{
		"HTTPS_PROXY=http://proxy.example:3128", "LC_ALL=C", "OVERLAY_LEAVE_WITHDRAWN_OPEN=0",
		"PATH=" + strings.Join(sysenv.Dirs, ":"), "SIXNET_NET_DEBUG=0", "SIXNET_REQUIRE_INGRESS_FILTER=0",
	}
	const named = `Not kept: ["IPTABLES_ANY" "OVERLAY_OTHER" "SIXNET_OTHER" "TS_DEBUG_USE_IP_COMMAND"]`
	putBackTheEnvironment(t)

	join := []string{"join", "--origin", "https://control.example", "-"}
	for _, tc := range []struct {
		args  []string
		runs  int
		after []string
	}{
		{[]string{"serve"}, 1, system},
		{[]string{"daemon"}, 1, system},
		{join, 1, system},
		{[]string{"serve", "--userspace"}, 1, given},
		{[]string{"daemon", "--userspace"}, 1, given},
		{append([]string{"join", "--userspace"}, join[1:]...), 1, given},
		{append([]string{"join", "--stage"}, join[1:]...), 0, given},
	} {
		dir := filepath.Join(t.TempDir(), "state")
		setEnvironment(given)
		during, ran = given, 0
		args := append([]string{tc.args[0], "--state-dir", dir}, tc.args[1:]...)
		var output bytes.Buffer
		if err := command(t.Context(), args, bytes.NewReader(raw), &output, &output, func(sixnet.Service) error { return nil }, defaultAccountDeps(&output)); err != nil {
			t.Fatalf("%q: %v %s", args, err, &output)
		}
		if after := environ(); ran != tc.runs || !slices.Equal(during, tc.after) || !slices.Equal(after, tc.after) {
			t.Errorf("%q ran the daemon %d times, in %q (and %q after), want %d, in %q", tc.args, ran, during, after, tc.runs, tc.after)
		}
		wanted := 0
		if slices.Equal(tc.after, system) {
			wanted = 1
		}
		if said := output.String(); strings.Count(said, "Not kept") != wanted || strings.Count(said, named) != wanted || strings.Contains(said, "secret-value") {
			t.Errorf("%q said %q, want %d lines with %s", tc.args, said, wanted, named)
		}
	}

	// With nothing to drop there is nothing to say.
	setEnvironment(system)
	var output bytes.Buffer
	args := []string{"serve", "--state-dir", filepath.Join(t.TempDir(), "state")}
	if err := command(t.Context(), args, nil, &output, &output, func(sixnet.Service) error { return nil }, defaultAccountDeps(&output)); err != nil {
		t.Fatalf("%q: %v %s", args, err, &output)
	}
	if said := output.String(); strings.Contains(said, "Not kept") {
		t.Errorf("with nothing to drop it said %q", said)
	}
}

// A join on a device that is on 6net already runs no node, and changes nothing.
func TestAJoinThatRunsNoNodeLeavesThePath(t *testing.T) {
	dir, _, _ := onSixnet(t)
	const given = "/somebody/elses:/usr/bin"
	t.Setenv("PATH", given)
	var output bytes.Buffer
	err := command(t.Context(), []string{"join", "--state-dir", dir, "-"}, strings.NewReader(""), &output, &output,
		func(sixnet.Service) error { return nil }, defaultAccountDeps(&output))
	if err == nil || !strings.Contains(err.Error(), "join requires --origin") {
		t.Fatalf("the join was not refused for want of an origin: %v %s", err, &output)
	}
	if got := os.Getenv("PATH"); got != given {
		t.Errorf("a join that runs no node set PATH to %q", got)
	}
}

// A node in userspace mode has no filter, so the strict switch given to it
// would be taken and do nothing. It is refused as a usage error, by join and
// serve alike, before anything is read, written or run. The variable, which
// may be set for the whole machine, is not refused.
func TestTheStrictSwitchIsRefusedInUserspaceMode(t *testing.T) {
	variable := sixnet.DefaultProduct().RequireFilterEnv
	t.Setenv(variable, "")
	was := runClient
	t.Cleanup(func() { runClient = was })
	ran := 0
	runClient = func(context.Context, sixnet.Client) error { ran++; return nil }
	dir := filepath.Join(t.TempDir(), "state")
	try := func(args ...string) error {
		var output bytes.Buffer
		return command(t.Context(), append(args, "--userspace", "--state-dir", dir), strings.NewReader("not read"), &output, &output,
			func(sixnet.Service) error { return nil }, defaultAccountDeps(&output))
	}
	for _, args := range [][]string{
		{"serve", "--require-ingress-filter"},
		{"daemon", "--require-ingress-filter"},
		{"join", "--require-ingress-filter", "--origin", "https://control.example", "--file", "-"},
	} {
		err := try(args...)
		if code, _ := exitcodes.Of(err); err == nil || code != exitcodes.Usage || !strings.Contains(err.Error(), "--require-ingress-filter does nothing with --userspace") {
			t.Errorf("%q --userspace: %v (exit %d), want a usage error saying so", args, err, code)
		}
	}
	if _, err := os.Stat(dir); !errors.Is(err, os.ErrNotExist) || ran != 0 {
		t.Fatalf("a refused command left its state directory (%v) or ran the node (%d)", err, ran)
	}
	t.Setenv(variable, "yes")
	if err := try("serve"); err != nil || ran != 1 {
		t.Errorf("serve --userspace with %s set: %v, and ran %d times; want it run", variable, err, ran)
	}
}

// A join in interface mode on a system that cannot have the overlay ingress
// filter is refused before anything is written: no enrollment is left in the
// state directory for a daemon to be refused over again, and what it says
// names what can be done. Where the filter can be had, the same join gets as
// far as writing the enrollment.
func TestJoinRefusedForWantOfTheIngressFilterWritesNothing(t *testing.T) {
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
	wasEuid, wasCheck, wasIPv6 := euid, checkIngress, checkIPv6
	t.Cleanup(func() { euid, checkIngress, checkIPv6 = wasEuid, wasCheck, wasIPv6 })
	checkIPv6 = func() error { return nil }
	euid = func() int { return 0 }
	owner := func(sixnet.Service) error { return nil }
	join := func(dir string) (string, error) {
		var output bytes.Buffer
		err := command(t.Context(), []string{"join", "--origin", "https://control.example", "--state-dir", dir, "-"},
			bytes.NewReader(raw), &output, &output, owner, defaultAccountDeps(&output))
		return output.String(), err
	}

	asked := ""
	checkIngress = func(p sixnet.ProductConfig) error {
		asked = p.Resolve().TunName
		return errors.New("the overlay ingress filter cannot be installed: this kernel has no nf_tables")
	}
	dir := filepath.Join(t.TempDir(), "state")
	out, err := join(dir)
	if err == nil {
		t.Fatalf("the join was not refused: %s", out)
	}
	if code, ok := exitcodes.Of(err); !ok || code != exitcodes.Usage {
		t.Errorf("the refusal's exit code is %d (%v), want %d", code, ok, exitcodes.Usage)
	}
	// It names the mode that works for the join and for every start after
	// it, so that the node is not then started in interface mode.
	for _, want := range []string{"interface mode is refused", "this kernel has no nf_tables", "Nothing was written and the head was not asked", "A node is not joined in interface mode while that check fails", "mend what it names and join again", "join with --userspace", "`6net serve --userspace` every time after"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("the refusal %q does not say %q", err, want)
		}
	}
	if strings.Contains(err.Error()+out, "secret") {
		t.Errorf("the refusal repeats the enrollment: %v %s", err, out)
	}
	if asked != sixnet.DefaultProduct().Resolve().TunName {
		t.Errorf("the filter was asked about for %q", asked)
	}
	if _, statErr := os.Stat(dir); !errors.Is(statErr, os.ErrNotExist) {
		entries, _ := os.ReadDir(dir)
		t.Fatalf("a refused join left its state directory (%v), holding %v", statErr, entries)
	}

	// So is one on a system whose IPv6 cannot be used, before the filter is asked about.
	asked = ""
	checkIPv6 = func() error { return errors.New("this system's IPv6 cannot be used: disable_ipv6 is set") }
	out, err = join(dir)
	if code, _ := exitcodes.Of(err); err == nil || code != exitcodes.Usage || asked != "" {
		t.Fatalf("a join without IPv6 = %v, with the code %d, and the filter asked about for %q", err, code, asked)
	}
	for _, want := range []string{"interface mode is refused", "disable_ipv6 is set", "Nothing was written and the head was not asked", "make this system's IPv6 usable and join again", "join with --userspace", "`6net serve --userspace` every time after"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("the refusal %q does not say %q", err, want)
		}
	}
	if strings.Contains(err.Error()+out, "secret") {
		t.Errorf("the refusal repeats the enrollment: %v %s", err, out)
	}
	if _, statErr := os.Stat(dir); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatalf("a join refused for want of IPv6 left its state directory (%v)", statErr)
	}

	// A staged join, and one in userspace mode, start no interface: neither
	// asks, and the first writes the enrollment as it always has.
	if out, err := func() (string, error) {
		var output bytes.Buffer
		err := command(t.Context(), []string{"join", "--origin", "https://control.example", "--state-dir", dir, "--stage", "-"},
			bytes.NewReader(raw), &output, &output, owner, defaultAccountDeps(&output))
		return output.String(), err
	}(); err != nil {
		t.Fatalf("a staged join where there is no filter: %v %s", err, out)
	}
	if _, err := (&state.Store{Dir: dir}).LoadEnrollment(); err != nil {
		t.Fatalf("a staged join wrote no enrollment: %v", err)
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
	putBackTheEnvironment(t) // A start in interface mode settles it.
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

// A daemon that is refused its state directory with the code a service is not
// started again on says that it is to be started by hand, and what else a daemon
// ends with is said as it is.
func TestARefusedDaemonSaysToStartItAgain(t *testing.T) {
	was := runClient
	t.Cleanup(func() { runClient = was })
	putBackTheEnvironment(t) // A start in interface mode settles it.
	const says = ". Where a service runs this daemon, start it again once that is mended by hand\n"
	usage := func(err error) error { return exitcodes.Wrap(exitcodes.Usage, err) }
	for what, tc := range map[string]struct {
		ended error
		code  int
		says  bool
	}{
		"a file that is not root's":       {usage(state.ErrStateNotRoots), exitcodes.Usage, true},
		"a directory others may write in": {usage(state.ErrOpenDir), exitcodes.Usage, true},
		"a link":                          {usage(state.ErrLinkedDir), exitcodes.Usage, true},
		"another account's directory":     {usage(&state.OtherOwnerError{UID: 4242}), exitcodes.Usage, true},
		"one that is started again":       {&state.OtherOwnerError{UID: 4242}, 1, false},
		"another usage error":             {usage(state.ErrNotEnrolled), exitcodes.Usage, false},
	} {
		runClient = func(context.Context, sixnet.Client) error { return tc.ended }
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"serve", "--state-dir", filepath.Join(t.TempDir(), "state")}, nil, &out, &stderr,
			func(sixnet.Service) error { return nil }, defaultAccountDeps(&stderr))
		if code != tc.code || !strings.Contains(stderr.String(), tc.ended.Error()) || strings.HasSuffix(stderr.String(), says) != tc.says {
			t.Errorf("%s: exit %d, want %d, and it says %q", what, code, tc.code, &stderr)
		}
	}
	runClient = func(context.Context, sixnet.Client) error { return nil }
	var output bytes.Buffer
	if code := runWithDeps(t.Context(), []string{"serve", "--state-dir", filepath.Join(t.TempDir(), "state")}, nil, &output, &output,
		func(sixnet.Service) error { return nil }, defaultAccountDeps(&output)); code != 0 {
		t.Errorf("a daemon that was asked to stop ended with %d: %s", code, &output)
	}
}
