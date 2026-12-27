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
//
// And what a node says is true of one document. A poll is made before it is
// answered, and the answer may carry roots that replace the ones the poll
// named. So with the roots a Hop says which config document they were
// installed from, and 6net decides on the two together: a root a node names
// counts only if that document carries it, and a root a node does not name is
// dropped only if no document rendered for the node since carries it.
type Hop interface {
	Client

	// Trust names the roots this client verifies the gateway with as it is
	// called: the SHA-256 of each certificate in its pool, in lowercase hex,
	// sorted, with commas between. "" when it verifies with none of 6net's
	// roots, which is a plaintext development hop and a gateway's own client.
	//
	// from is the revision of the config document those roots were installed
	// from, or NoDocument: a client verifies with what it was started with
	// until its first document. The two are read together, so from is never
	// the revision of a document whose roots are not the ones named.
	Trust() (roots string, from int64)

	// Install puts the roots the config document at revision carries into
	// use, so that the next request is verified with them and the next Trust
	// names them, and that revision. A document that carries the roots in use
	// already moves the revision alone. A client that verifies with none has
	// nothing to put them in, and does nothing.
	Install(caPEM string, revision int64) error
}

// NoDocument is the revision Trust answers when the roots in use are not
// from a config document. Revision 0 is a real document, so it is not that.
const NoDocument int64 = -1

// Unpinned is a Client that verifies with none of 6net's roots, as a Hop: it
// says it trusts nothing and has nowhere to install anything. It is for a
// gateway, which reaches 6net beside the overlay, and for tests. A node that
// reaches 6net through a gateway does not use it: 6net would never count it
// as holding a root.
func Unpinned(client Client) Hop { return unpinned{client} }

type unpinned struct{ Client }

func (unpinned) Trust() (string, int64)      { return "", NoDocument }
func (unpinned) Install(string, int64) error { return nil }
