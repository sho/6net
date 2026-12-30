package socks

import (
	"bytes"
	"errors"
	"io"
	"math/rand/v2"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

const sesame = "open sesame, open sesame"

// client is what one says, a few bytes at a time, and what it is told.
type client struct {
	says []byte
	step int
	told bytes.Buffer
}

func (c *client) Read(p []byte) (int, error) {
	if len(c.says) == 0 {
		return 0, io.EOF
	}
	n := copy(p, c.says[:min(c.step, len(c.says))])
	c.says = c.says[n:]
	return n, nil
}

func (c *client) Write(p []byte) (int, error) { return c.told.Write(p) }

func signsIn(name, password string) string {
	return "\x01" + string(byte(len(name))) + name + string(byte(len(password))) + password
}

// Every answer there is, byte for byte, and what each is the answer to. What a
// client says after its request is not read.
func TestWhatAClientIsAnswered(t *testing.T) {
	const (
		failed  = "\x05\x01\x00\x01\x00\x00\x00\x00\x00\x00"
		unknown = "\x05\x07\x00\x01\x00\x00\x00\x00\x00\x00"
		to      = "\x04\xfd\x06\x06\xe7\x00\x00\x00\x0a\x00\x00\x00\x00\x00\x00\x00\x09\x1f\x90"
	)
	long := strings.Repeat("n", 255)
	for name, c := range map[string]struct {
		password     bool
		says         string
		told, target string
	}{
		"an IPv6 address":      {false, "\x05\x01\x00" + "\x05\x01\x00" + to, "\x05\x00", "[fd06:6e7:0:a::9]:8080"},
		"an IPv4 address":      {false, "\x05\x01\x00" + "\x05\x01\x00\x01\xc0\x00\x02\x07\x01\xbb", "\x05\x00", "192.0.2.7:443"},
		"a name":               {false, "\x05\x01\x00" + "\x05\x01\x00\x03\x0bexample.com\x00\x50", "\x05\x00", "example.com:80"},
		"the longest name":     {false, "\x05\x01\x00" + "\x05\x01\x00\x03\xff" + long + "\xff\xff", "\x05\x00", long + ":65535"},
		"a name of nothing":    {false, "\x05\x01\x00" + "\x05\x01\x00\x03\x00\x00\x50", "\x05\x00", ":80"},
		"several ways in":      {false, "\x05\x03\x02\x01\x00" + "\x05\x01\x00" + to, "\x05\x00", "[fd06:6e7:0:a::9]:8080"},
		"BIND":                 {false, "\x05\x01\x00" + "\x05\x02\x00" + to, "\x05\x00" + unknown, ""},
		"UDP ASSOCIATE":        {false, "\x05\x01\x00" + "\x05\x03\x00" + to, "\x05\x00" + unknown, ""},
		"no such command":      {false, "\x05\x01\x00" + "\x05\xff\x00" + to, "\x05\x00" + unknown, ""},
		"no such address":      {false, "\x05\x01\x00" + "\x05\x01\x00\x02\x00\x00\x00", "\x05\x00" + failed, ""},
		"BIND, and no address": {false, "\x05\x01\x00" + "\x05\x02\x00\x07", "\x05\x00" + failed, ""},
		"half a request":       {false, "\x05\x01\x00" + "\x05\x01\x00\x04\xfd", "\x05\x00" + failed, ""},
		"no request":           {false, "\x05\x01\x00", "\x05\x00" + failed, ""},
		"nothing":              {false, "", "\x05\xff", ""},
		"half a greeting":      {false, "\x05\x02\x00", "\x05\xff", ""},
		"SOCKS4":               {false, "\x04\x01\x00\x50\x7f\x00\x00\x01\x00", "\x05\xff", ""},
		"no way in":            {false, "\x05\x00", "\x05\xff", ""},
		"only a password":      {false, "\x05\x01\x02", "\x05\xff", ""},
		"no password":          {true, "\x05\x01\x00", "\x05\xff", ""},

		"signed in":           {true, "\x05\x02\x00\x02" + signsIn(Username, sesame) + "\x05\x01\x00" + to, "\x05\x02\x01\x00", "[fd06:6e7:0:a::9]:8080"},
		"signed in, and BIND": {true, "\x05\x01\x02" + signsIn(Username, sesame) + "\x05\x02\x00" + to, "\x05\x02\x01\x00" + unknown, ""},
		"another name":        {true, "\x05\x01\x02" + signsIn("7net", sesame) + "\x05\x01\x00" + to, "\x05\x02\x01\x01", ""},
		"no name":             {true, "\x05\x01\x02" + signsIn("", sesame), "\x05\x02\x01\x01", ""},
		"another password":    {true, "\x05\x01\x02" + signsIn(Username, "open sesame, open sesamf"), "\x05\x02\x01\x01", ""},
		"a shorter one":       {true, "\x05\x01\x02" + signsIn(Username, sesame[:len(sesame)-1]), "\x05\x02\x01\x01", ""},
		"a longer one":        {true, "\x05\x01\x02" + signsIn(Username, sesame+"\x00"), "\x05\x02\x01\x01", ""},
		"the longest one":     {true, "\x05\x01\x02" + signsIn(Username, sesame+strings.Repeat("\x00", 255-len(sesame))), "\x05\x02\x01\x01", ""},
		"an empty one":        {true, "\x05\x01\x02" + signsIn(Username, ""), "\x05\x02\x01\x01", ""},
		"another sign-in":     {true, "\x05\x01\x02\x05" + signsIn(Username, sesame)[1:], "\x05\x02\x01\x01", ""},
		"half a sign-in":      {true, "\x05\x01\x02\x01\x046net\x18open", "\x05\x02\x01\x01", ""},
	} {
		for _, step := range []int{1, 1 << 10} {
			after := ""
			if c.target != "" {
				after = "and more"
			}
			client := &client{says: []byte(c.says + after), step: step}
			var wants *login
			if c.password {
				wants = &login{name: fieldOf(Username), password: fieldOf(sesame)}
			}
			target, err := handshake(client, wants)
			if target != c.target || (err == nil) != (c.target != "") {
				t.Errorf("%s, %d at a time: it goes to %q, %v, want %q", name, step, target, err, c.target)
			}
			if got := client.told.String(); got != c.told {
				t.Errorf("%s, %d at a time: it was answered %q, want %q", name, step, got, c.told)
			}
			if after != "" && string(client.says) != after {
				t.Errorf("%s, %d at a time: %q is left for the far side, want %q", name, step, client.says, after)
			}
		}
	}
}

// Every password there can be is the right one to itself, and only it.
func TestALoginIsComparedWhole(t *testing.T) {
	all := []string{"", "\x00", "a", "a\x00", "b", strings.Repeat("a", 254), strings.Repeat("a", 255), strings.Repeat("a", 254) + "b"}
	for _, wanted := range all {
		for _, given := range all {
			wants, gives := login{name: fieldOf("6net"), password: fieldOf(wanted)}, login{name: fieldOf("6net"), password: fieldOf(given)}
			if got := wants.is(&gives); got != (wanted == given) {
				t.Errorf("%.8q is taken for %.8q: %v", given, wanted, got)
			}
			// And so with the name.
			wants, gives = login{name: fieldOf(wanted)}, login{name: fieldOf(given)}
			if got := wants.is(&gives); got != (wanted == given) {
				t.Errorf("the name %.8q is taken for %.8q: %v", given, wanted, got)
			}
		}
	}
}

func TestAPasswordNoClientCanSendIsRefused(t *testing.T) {
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0", Password: strings.Repeat("p", 256)}, (&overlay{}).dial, nil)
	if err == nil {
		proxy.Close()
		t.Fatal("a password of 256 bytes was taken")
	}
}

func TestAReplySaysWhereItLeavesFrom(t *testing.T) {
	for from, want := range map[string]string{
		"[fd06:6e7:0:a::5]:40000": "\x05\x00\x00\x04\xfd\x06\x06\xe7\x00\x00\x00\x0a\x00\x00\x00\x00\x00\x00\x00\x05\x9c\x40",
		"192.0.2.7:443":           "\x05\x00\x00\x01\xc0\x00\x02\x07\x01\xbb",
		"":                        "\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00",
	} {
		at, _ := netip.ParseAddrPort(from)
		var told bytes.Buffer
		reply(&told, succeeded, at)
		if told.String() != want {
			t.Errorf("a connection from %q was answered %q, want %q", from, told.String(), want)
		}
	}
}

// heardAll is what handshake is to make of what a client says, read all at once.
func heardAll(says []byte, password bool) (told, target string, left []byte) {
	next := func(n int) []byte {
		if n > len(says) {
			says = nil
			return nil
		}
		part := says[:n]
		says = says[n:]
		return part
	}
	counted := func() ([]byte, bool) {
		n := next(1)
		if n == nil {
			return nil, false
		}
		part := next(int(n[0]))
		return part, part != nil
	}
	way := byte(0)
	if password {
		way = 2
	}
	if v := next(1); v == nil || v[0] != 5 {
		return "\x05\xff", "", nil
	}
	if ways, ok := counted(); !ok || !slices.Contains(ways, way) {
		return "\x05\xff", "", nil
	}
	told = "\x05" + string(rune(way))
	if password {
		v := next(1)
		name, named := counted()
		word, worded := counted()
		if v == nil || v[0] != 1 || !named || !worded || string(name) != "6net" || string(word) != sesame {
			return told + "\x01\x01", "", nil
		}
		told += "\x01\x00"
	}
	failed := func(code string) (string, string, []byte) {
		return told + "\x05" + code + "\x00\x01\x00\x00\x00\x00\x00\x00", "", nil
	}
	head := next(4)
	if head == nil {
		return failed("\x01")
	}
	var host string
	var ok bool
	switch head[3] {
	case 1, 4:
		at := next(int(head[3]) * 4)
		host, ok = net.IP(at).String(), at != nil
	case 3:
		var name []byte
		name, ok = counted()
		host = string(name)
	}
	port := next(2)
	if !ok || port == nil {
		return failed("\x01")
	}
	if head[1] != 1 {
		return failed("\x07")
	}
	return told, net.JoinHostPort(host, strconv.Itoa(int(port[0])<<8|int(port[1]))), says
}

func holds(t *testing.T, says []byte, password bool, step byte) {
	t.Helper()
	told, target, left := heardAll(says, password)
	c := &client{says: slices.Clone(says), step: 1 + int(step)}
	var wants *login
	if password {
		wants = &login{name: fieldOf(Username), password: fieldOf(sesame)}
	}
	got, err := handshake(c, wants)
	if c.told.String() != told || got != target || (err == nil) != (left != nil || target != "") {
		t.Fatalf("%q (password %v, %d at a time) was answered %q and goes to %q, %v, want %q and %q",
			says, password, c.step, c.told.String(), got, err, told, target)
	}
	if err == nil && !bytes.Equal(c.says, left) {
		t.Fatalf("%q (password %v, %d at a time) left %q for the far side, want %q", says, password, c.step, c.says, left)
	}
}

// What a program on this machine may say is anything.
//
//	go test -fuzz FuzzHandshake ./internal/socks
//
// What it begins with is in testdata/fuzz/FuzzHandshake.
func FuzzHandshake(f *testing.F) {
	f.Fuzz(holds)
}

// The same for two seconds of every run, from the same beginnings.
func TestAHandshakeOfAnything(t *testing.T) {
	files, err := filepath.Glob("testdata/fuzz/FuzzHandshake/*")
	if err != nil || len(files) < 10 {
		t.Fatalf("there is nothing to begin with: %v, %v", files, err)
	}
	var begins [][]byte
	for _, file := range files {
		content, err := os.ReadFile(file)
		if err != nil {
			t.Fatal(err)
		}
		quoted := strings.TrimSuffix(strings.TrimPrefix(strings.Split(string(content), "\n")[1], "[]byte("), ")")
		says, err := strconv.Unquote(quoted)
		if err != nil {
			t.Fatalf("%s: %v", file, err)
		}
		begins = append(begins, []byte(says))
	}
	seed := uint64(time.Now().UnixNano())
	defer func() {
		if t.Failed() {
			t.Logf("the seed was %d", seed)
		}
	}()
	random := rand.New(rand.NewPCG(seed, 0))
	for until := time.Now().Add(2 * time.Second); time.Now().Before(until); {
		says := slices.Clone(begins[random.IntN(len(begins))])
		for range random.IntN(4) {
			at := random.IntN(len(says) + 1)
			switch random.IntN(4) {
			case 0: // cut
				says = says[:at]
			case 1: // a byte more
				says = slices.Insert(says, at, byte(random.Uint32()))
			case 2: // another byte
				if at < len(says) {
					says[at] = byte(random.Uint32())
				}
			case 3: // the end of another
				other := begins[random.IntN(len(begins))]
				says = append(says[:at:at], other[random.IntN(len(other)+1):]...)
			}
		}
		holds(t, says, random.IntN(2) == 0, byte(random.Uint32()))
	}
}

// A client that says something every so often has no more time than another.
func TestAClientThatAsksSlowlyIsClosedWhenItsTimeIsUp(t *testing.T) {
	address, node, _ := small(t, 8, 300*time.Millisecond)
	conn := silent(t, address)
	began := time.Now()
	go func() {
		request, _ := asking(peer)
		for _, b := range append([]byte{5, 1, 0}, request...) {
			if _, err := conn.Write([]byte{b}); err != nil {
				return
			}
			time.Sleep(100 * time.Millisecond)
		}
	}()
	if !closedWithin(conn, 5*time.Second) {
		t.Fatal("a client that asked slowly was kept past the time it had")
	}
	if took := time.Since(began); took < 200*time.Millisecond || took > 1500*time.Millisecond {
		t.Errorf("it was closed after %s, want about 300 ms", took)
	}
	if got := node.dials(); len(got) != 0 {
		t.Errorf("the node was asked for %v", got)
	}
}

// Nothing is said of a wrong password, and what else is refused is.
func TestAWrongPasswordIsNotLogged(t *testing.T) {
	address, _, log := loopback(t, sesame)
	if _, err := through(t, "tcp", address, "not the password", peer); !errors.Is(err, errRefused) {
		t.Fatalf("a wrong password: %v, want a refusal", err)
	}
	if _, err := through(t, "tcp", address, "", peer); !errors.Is(err, errRefused) {
		t.Fatalf("no password: %v, want a refusal", err)
	}
	says(t, log, "it offers no password, and one is asked for")
	if said := log.all(); strings.Contains(said, "wrong") || strings.Contains(said, "not the password") {
		t.Errorf("the log says:\n%s", said)
	}
}
