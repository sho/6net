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
	if err == nil && u.Hostname() != "" && u.User == nil && u.RawQuery == "" && !u.ForceQuery && u.Fragment == "" && strings.Trim(u.EscapedPath(), "/") == "" {
		u.Scheme = strings.ToLower(u.Scheme)
		u.Host = strings.ToLower(u.Host)
		host := u.Hostname()
		local := host == "localhost" || host == "127.0.0.1" || host == "::1" || (version.Connector == "dev" && strings.HasSuffix(host, ".localhost"))
		if u.Scheme == "https" || (u.Scheme == "http" && local) {
			if u.Port() == "" {
				u.Host = strings.TrimSuffix(u.Host, ":")
			} else if u.Scheme == "https" && u.Port() == "443" || u.Scheme == "http" && u.Port() == "80" {
				u.Host = strings.TrimSuffix(u.Host, ":"+u.Port())
			}
			u.Path = ""
			return u.String(), nil
		}
	}
	return "", errors.New("expected an HTTPS origin (HTTP only on loopback)")
}
