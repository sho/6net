// Package origin validates control origins without echoing untrusted input.
package origin

import (
	"errors"
	"net/url"
	"strings"

	"github.com/sho/6net/client/internal/version"
)

func Normalize(raw string) (string, error) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err == nil && u.Hostname() != "" && u.User == nil && u.RawQuery == "" && !u.ForceQuery && u.Fragment == "" && (u.Path == "" || u.Path == "/") {
		host := u.Hostname()
		local := host == "localhost" || host == "127.0.0.1" || host == "::1" || (version.Connector == "dev" && strings.HasSuffix(host, ".localhost"))
		if u.Scheme == "https" || (u.Scheme == "http" && local) {
			return u.Scheme + "://" + u.Host, nil
		}
	}
	return "", errors.New("expected an HTTPS origin (HTTP only on loopback)")
}
