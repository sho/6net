// Package overlayhttp defines the common request boundary for gateway clients.
package overlayhttp

import "net/http"

// Client is either a pinned HTTP client or the daemon's rotating gateway.
type Client interface {
	Do(*http.Request) (*http.Response, error)
}

// Hop is a Client a node's config loop can run over: one that can say which
// roots it verifies the gateway with, and take on the ones a config document
// carries.
//
// 6net replaces the root its gateway's certificate is signed by while nodes
// run (control/README.md, "Replacing the certificate authority's root"). It
// hands every node the new root in a config document, and moves to it only
// once each node has said it is verifying with it. So a node must not say so
// before it is: what a Hop answers from Trust is read off the pool it is
// making requests with, and never off a document or a file.
type Hop interface {
	Client

	// Trust names the roots this client verifies the gateway with as it is
	// called: the SHA-256 of each certificate in its pool, in lowercase hex,
	// sorted, with commas between. "" when it verifies with none of 6net's
	// roots, which is a plaintext development hop and a gateway's own client.
	Trust() string

	// Install puts the roots a config document carries into use, so that the
	// next request is verified with them and the next Trust names them. A
	// client that verifies with none has nothing to put them in, and does
	// nothing.
	Install(caPEM string) error
}

// Unpinned is a Client that verifies with none of 6net's roots, as a Hop: it
// says it trusts nothing and has nowhere to install anything. It is for a
// gateway, which reaches 6net beside the overlay, and for tests. A node that
// reaches 6net through a gateway does not use it: 6net would never count it
// as holding a root.
func Unpinned(client Client) Hop { return unpinned{client} }

type unpinned struct{ Client }

func (unpinned) Trust() string        { return "" }
func (unpinned) Install(string) error { return nil }
