// Package overlayhttp defines the common request boundary for gateway clients.
package overlayhttp

import "net/http"

// Client is either a pinned HTTP client or the daemon's rotating gateway.
type Client interface {
	Do(*http.Request) (*http.Response, error)
}
