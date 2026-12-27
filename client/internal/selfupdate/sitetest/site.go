// Package sitetest gives a test a release server with a name.
//
// The updater fetches only from a host name, and its own transport connects
// only to public addresses, so a test server on loopback is reached the one
// way a test can reach it: through the client a Checker is handed, with one
// that connects each name to its server. Only tests import this package, and
// a test holds the command and the library to that.
package sitetest

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
)

// Site is a test server and the name it is reached by.
type Site struct {
	// URL is the site's address by name, with no path.
	URL string
	// Server is what answers.
	Server *httptest.Server
}

// Named starts a server to be reached as host: over TLS, or plain.
func Named(t testing.TB, host string, secure bool, handler http.Handler) *Site {
	t.Helper()
	var server *httptest.Server
	scheme := "http://"
	if secure {
		server, scheme = httptest.NewTLSServer(handler), "https://"
	} else {
		server = httptest.NewServer(handler)
	}
	t.Cleanup(server.Close)
	return &Site{URL: scheme + host, Server: server}
}

// Client reaches this site and no other.
func (s *Site) Client() *http.Client { return Reach(s) }

// Reach is a client that connects each of the sites' names to its server and
// knows no other name. A certificate is checked as the test server's own.
func Reach(sites ...*Site) *http.Client {
	roots := x509.NewCertPool()
	servers := map[string]string{}
	for _, s := range sites {
		address, err := url.Parse(s.URL)
		if err != nil {
			panic(err)
		}
		port := "80"
		if address.Scheme == "https" {
			port = "443"
			roots.AddCert(s.Server.Certificate())
		}
		servers[net.JoinHostPort(address.Hostname(), port)] = s.Server.Listener.Addr().String()
	}
	return &http.Client{Transport: &http.Transport{
		// The certificate httptest serves is example.com's.
		TLSClientConfig: &tls.Config{RootCAs: roots, ServerName: "example.com"},
		DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
			server, known := servers[address]
			if !known {
				return nil, fmt.Errorf("no test site is %s", address)
			}
			return (&net.Dialer{}).DialContext(ctx, network, server)
		},
	}}
}
