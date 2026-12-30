package egress

import (
	"io"
	"net"
	"strings"
	"testing"
	"time"
)

// shutAsItAnswers is a client's connection whose relay is shut as the relay
// writes to it.
type shutAsItAnswers struct {
	*net.TCPConn
	shut func()
}

func (c *shutAsItAnswers) Write(b []byte) (int, error) {
	n, err := c.TCPConn.Write(b)
	c.shut()
	return n, err
}

// A refusal is the client's from when the relay begins to give it: one that is
// being written as the relay is shut is not cut, and the client's connection is
// not among those the relay resets.
func TestARefusalThatIsBeingGivenIsNotReset(t *testing.T) {
	relay, _, ln := newTestRelay(t, "")
	relay.Peers = invalidPeers{}
	client, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	accepted, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	conn := &shutAsItAnswers{TCPConn: accepted.(*net.TCPConn), shut: func() {
		go relay.Shutdown(t.Context())
		<-relay.life().Done()
	}}
	if !relay.accept(conn) {
		t.Fatal("the relay is shut already")
	}
	go func() {
		defer relay.unaccept(conn)
		relay.handle(conn)
	}()

	_, _ = io.WriteString(client, "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\n")
	_ = client.SetReadDeadline(time.Now().Add(5 * time.Second))
	// The answer has arrived before the relay is shut, so what tells is how the
	// stream ends.
	got, err := io.ReadAll(client)
	if err != nil || !strings.HasPrefix(string(got), "HTTP/1.1 403 ") {
		t.Errorf("the client read %q and then %v, want a refusal and the end of the stream", got, err)
	}
	relay.WaitIdle()
}
