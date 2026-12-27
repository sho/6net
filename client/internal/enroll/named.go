package enroll

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"net/http"
	"net/netip"
	"time"
)

// A gateway is given an address in an organization when the organization's
// first device is enrolled, and answers on it within a second. Its certificate
// names that address only once it has fetched another, which it does at its
// next check and, when organizations are being made faster than it will
// fetch, up to a minute later. A device that dials in between is refused by
// its own verification: the certificate is the gateway's and in date, and
// does not name the address yet.
//
// That is the one refusal worth waiting out, because it ends by itself.
var (
	// namedWait is how long a call waits for the certificate to name the
	// address. Two minutes covers a gateway that has used up the fetches it
	// allows itself in a row, and one from before it fetched at its next
	// check, which waited out a minute.
	namedWait = 2 * time.Minute

	// namedFirst is the first wait, doubled each time up to namedMost. A
	// gateway that is not behind names the address within a second or two.
	namedFirst = time.Second
	namedMost  = 8 * time.Second

	// The clock the wait is counted on. A test puts its own here, and counts
	// the wait without spending it.
	namedNow   = time.Now
	namedPause = pause
)

// pause waits, and stops waiting when ctx is done, which it then answers.
func pause(ctx context.Context, wait time.Duration) error {
	timer := time.NewTimer(wait)
	defer timer.Stop()

	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}

type logKey struct{}

// WithLog gives the calls made under ctx somewhere to say that they are
// waiting. Without it they wait in silence.
func WithLog(ctx context.Context, logf func(format string, args ...any)) context.Context {
	return context.WithValue(ctx, logKey{}, logf)
}

// AwaitNamed makes one call to 6net with httpClient, and makes it again for as
// long as it fails only because the gateway's certificate does not name the
// address dialled yet, up to namedWait. Any other failure is returned as it
// is, at once, and so is that one when the wait is over.
//
// Nothing about verification is relaxed. Every attempt is verified against
// the pinned roots and the address, the way the first was, and none is
// accepted that would not have been.
func AwaitNamed(ctx context.Context, httpClient *http.Client, call func() error) error {
	logf, _ := ctx.Value(logKey{}).(func(string, ...any))
	deadline := namedNow().Add(namedWait)

	for wait := namedFirst; ; wait = min(wait*2, namedMost) {
		err := call()
		if err == nil {
			return nil
		}

		address, ok := notNamedYet(err, httpClient)
		if !ok {
			return err
		}
		if deadline.Sub(namedNow()) < wait {
			return fmt.Errorf("%w (and it still did not after %s)", err, namedWait)
		}

		if logf != nil {
			logf("the gateway's certificate does not name %s yet; trying again in %s", address, wait)
		}

		if err := namedPause(ctx, wait); err != nil {
			return err
		}
	}
}

// notNamedYet says whether err is a gateway's certificate that is right in
// every way but one: it does not name the address that was dialled. It answers
// that address.
//
// The verification that failed says only what it found first, and it looks at
// the name before it looks at the issuer. So the chain is verified again here,
// against the roots the client pins and without a name: a certificate from
// another issuer, one that has expired, or one not for a server fails that and
// is not waited for. Neither is one that names no address at all, which is not
// a gateway's, or a failure to verify a name that is not an address.
func notNamedYet(err error, httpClient *http.Client) (netip.Addr, bool) {
	var verification *tls.CertificateVerificationError
	if !errors.As(err, &verification) || len(verification.UnverifiedCertificates) == 0 {
		return netip.Addr{}, false
	}

	var hostname x509.HostnameError
	if !errors.As(verification.Err, &hostname) {
		return netip.Addr{}, false
	}

	address, parseErr := netip.ParseAddr(hostname.Host)
	if parseErr != nil {
		return netip.Addr{}, false
	}

	trusted := verifiedWith(httpClient)
	if trusted == nil {
		return netip.Addr{}, false
	}

	leaf := verification.UnverifiedCertificates[0]
	if len(leaf.IPAddresses) == 0 {
		return netip.Addr{}, false
	}

	intermediates := x509.NewCertPool()
	for _, certificate := range verification.UnverifiedCertificates[1:] {
		intermediates.AddCert(certificate)
	}

	if _, err := leaf.Verify(x509.VerifyOptions{
		Roots:         trusted,
		Intermediates: intermediates,
		KeyUsages:     []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}); err != nil {
		return netip.Addr{}, false
	}

	return address, true
}

// verifiedWith is the roots a client built by Client verifies the gateway
// with, or nil for any other client and for one that verifies nothing.
func verifiedWith(httpClient *http.Client) *x509.CertPool {
	if httpClient == nil {
		return nil
	}

	transport := httpClient.Transport
	if named, ok := transport.(peerHeader); ok {
		transport = named.inner
	}

	plain, ok := transport.(*http.Transport)
	if !ok || plain.TLSClientConfig == nil {
		return nil
	}

	return plain.TLSClientConfig.RootCAs
}
