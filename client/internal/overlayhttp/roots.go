package overlayhttp

import (
	"crypto/sha256"
	"crypto/x509"
	"encoding/hex"
	"encoding/pem"
	"slices"
	"strings"
)

// Roots reads the certificates in caPEM into a pool, and names them: the
// SHA-256 of each one's DER in lowercase hex, sorted, with commas between.
// 6net names a root the same way (Sixnet.Overlay.CA's fingerprint), which is
// what lets it find its own roots in what a node says. The name is "" when
// caPEM holds no certificate this connector could read.
//
// The pool and its name are made together, from the same parsed certificates,
// so that neither can be made without the other: 6net moves its gateway to a
// new root on the strength of that name.
//
// It is the one reader of roots a node has. What a hop verifies with
// (enroll.Pinned) and what a node is willing to write down
// (state.Store.RecordGateway) are both decided here, so a node never writes
// down roots it could not come back from a restart verifying with.
//
// It reads what x509.CertPool.AppendCertsFromPEM reads and skips what that
// skips, so a bundle this connector accepted before is still accepted.
func Roots(caPEM string) (*x509.CertPool, string) {
	pool := x509.NewCertPool()
	var names []string

	rest := []byte(caPEM)
	for {
		var block *pem.Block
		if block, rest = pem.Decode(rest); block == nil {
			break
		}
		if block.Type != "CERTIFICATE" || len(block.Headers) != 0 {
			continue
		}
		certificate, err := x509.ParseCertificate(block.Bytes)
		if err != nil {
			continue
		}
		pool.AddCert(certificate)
		sum := sha256.Sum256(certificate.Raw)
		names = append(names, hex.EncodeToString(sum[:]))
	}

	slices.Sort(names)
	return pool, strings.Join(slices.Compact(names), ",")
}
