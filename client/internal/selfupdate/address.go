package selfupdate

import (
	"errors"
	"net/url"
	"regexp"
	"strconv"
	"strings"
)

// errManifestAddress is the one thing said about an address that is refused.
var errManifestAddress = errors.New("not https://HOST[:PORT]/PATH with no credentials, query string or fragment")

// manifestPattern is the whole of an address a manifest may be published at.
// The control plane refuses to start with a CONNECTOR_MANIFEST_URL outside the
// same pattern (control/config/runtime.exs), and the cases both must agree on
// are in contracttest's connector/manifest_urls.json. It is written out and
// not left to a URL parser because the two languages' parsers disagree about
// spaces, escapes, empty ports and more.
//
// The first group is the port, the second the path.
var manifestPattern = regexp.MustCompile(`\Ahttps://[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*(?::([1-9][0-9]{0,4}))?((?:/(?:[A-Za-z0-9._~!$&'()*+,;=:@-]|%[0-9A-Fa-f]{2})+)+)\z`)

// signatureAddress returns where the signature of the manifest at manifestURL
// is: SignatureSuffix appended to the path. It refuses an address that is not
// a manifest's, which is what keeps the suffix from landing anywhere else: on
// a query string, a fragment, or a host with no path after it.
func signatureAddress(manifestURL string) (string, error) {
	match := manifestPattern.FindStringSubmatch(manifestURL)
	if match == nil {
		return "", errManifestAddress
	}
	if port := match[1]; port != "" {
		if n, err := strconv.Atoi(port); err != nil || n > 65535 {
			return "", errManifestAddress
		}
	}
	for _, segment := range strings.Split(match[2], "/") {
		if segment == "." || segment == ".." {
			return "", errManifestAddress
		}
	}
	parsed, err := url.Parse(manifestURL)
	if err != nil || parsed.Scheme != "https" || parsed.Host == "" || parsed.User != nil ||
		parsed.RawQuery != "" || parsed.ForceQuery || parsed.Fragment != "" || parsed.RawFragment != "" {
		return "", errManifestAddress
	}
	parsed.Path += SignatureSuffix
	if parsed.RawPath != "" {
		parsed.RawPath += SignatureSuffix
	}
	return parsed.String(), nil
}
