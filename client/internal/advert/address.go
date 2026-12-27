// Package advert holds what another machine says about an update to what it
// may say. The control plane is believed about where a release is and which
// version it is, and about nothing else: not about what to print, what to
// run, or which machine to ask. So a version it names is a version by the
// grammar or it is dropped, an address is an address by the grammar or it is
// dropped, and whatever else reaches a terminal is escaped first.
//
// It imports nothing of the updater, so the daemon and the library may use it.
package advert

import (
	"errors"
	"net/url"
	"regexp"
	"strconv"
	"strings"
)

// ErrAddress is the one thing said about an address that is refused.
var ErrAddress = errors.New("not https://HOST[:PORT]/PATH with a host name, and no credentials, query string or fragment")

// hostName is a DNS name: dot-separated labels of letters, digits and inner
// hyphens, the last of which starts with a letter. That last rule is what
// keeps an IPv4 address, written in any of its forms, from being a name.
const hostName = `(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)*[A-Za-z](?:[A-Za-z0-9-]*[A-Za-z0-9])?`

// address is the whole of an address a release is fetched from: the manifest,
// and every archive a manifest names. The control plane refuses to start with
// a CONNECTOR_MANIFEST_URL outside the same pattern (control/config/runtime.exs),
// and the cases both must agree on are in contracttest's
// connector/manifest_urls.json. It is written out and not left to a URL parser
// because the two languages' parsers disagree about spaces, escapes, empty
// ports and more.
//
// The first group is the port, the second the path.
var address = regexp.MustCompile(`\Ahttps://(?:` + hostName + `)(?::([1-9][0-9]{0,4}))?((?:/(?:[A-Za-z0-9._~!$&'()*+,;=:@-]|%[0-9A-Fa-f]{2})+)+)\z`)

// host is hostName alone, for an address that is checked piece by piece.
var host = regexp.MustCompile(`\A(?:` + hostName + `)\z`)

// Address refuses an address a release is not fetched from.
func Address(raw string) error {
	_, err := parse(raw)
	return err
}

// SignatureAddress returns where the signature of the manifest at manifestURL
// is: ".sig" appended to the path. It refuses an address that is not a
// manifest's, which is what keeps the suffix from landing anywhere else: on a
// query string, a fragment, or a host with no path after it.
func SignatureAddress(manifestURL string) (string, error) {
	parsed, err := parse(manifestURL)
	if err != nil {
		return "", err
	}
	parsed.Path += ".sig"
	if parsed.RawPath != "" {
		parsed.RawPath += ".sig"
	}
	return parsed.String(), nil
}

func parse(raw string) (*url.URL, error) {
	match := address.FindStringSubmatch(raw)
	if match == nil || !portInRange(match[1]) {
		return nil, ErrAddress
	}
	for _, segment := range strings.Split(match[2], "/") {
		if segment == "." || segment == ".." {
			return nil, ErrAddress
		}
	}
	parsed, err := url.Parse(raw)
	if err != nil || parsed.Scheme != "https" || parsed.Host == "" || parsed.User != nil ||
		parsed.RawQuery != "" || parsed.ForceQuery || parsed.Fragment != "" || parsed.RawFragment != "" {
		return nil, ErrAddress
	}
	return parsed, nil
}

func portInRange(port string) bool {
	if port == "" {
		return true
	}
	n, err := strconv.Atoi(port)
	return err == nil && n >= 1 && n <= 65535
}

// Redirect refuses an address a fetch may not be redirected to. A release
// host redirects a download to its storage, whose address carries a query
// string, so this is looser than Address about what follows the host and
// exactly as strict about the host: https, a name, no credentials.
func Redirect(to *url.URL) error {
	if to.Scheme != "https" || to.User != nil || to.Opaque != "" ||
		!host.MatchString(to.Hostname()) || !portInRange(to.Port()) || strings.HasSuffix(to.Host, ":") {
		return errors.New("redirected to an address that is not https on a host name")
	}
	return nil
}
