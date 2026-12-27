// Package selfupdate decides whether a newer release of the client exists and
// whether a release manifest is one the client's makers signed.
//
// It belongs to the 6net command. The library under client/sixnet does not
// import it: a product that embeds the client updates itself its own way.
package selfupdate

import (
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"fmt"
	"strings"
)

// ErrCannotVerify is why a build with no release key installs nothing.
var ErrCannotVerify = errors.New("this build cannot verify updates")

// SignatureSuffix is appended to the path of a manifest's URL to name its
// signature.
const SignatureSuffix = ".sig"

// A Verifier returns nil when signature is a release signature over exactly
// the bytes of manifest. Everything the updater believes about a release
// passes through one: the manifest names the checksums of what is downloaded,
// and nothing else is trusted.
//
// It is one function so the mechanism can change without the updater
// changing. Today it is a pinned ed25519 key; a Verifier that checked a
// Sigstore bundle would take its place here.
type Verifier func(manifest, signature []byte) error

// Compiled is the Verifier for the keys this binary was built with, and nil
// when it was built with none.
func Compiled() Verifier {
	keys := ReleaseKeys()
	if len(keys) == 0 {
		return nil
	}
	return Pinned(keys...)
}

// ReleaseKeys is the compiled-in list, decoded. It panics on an entry that is
// not a key, which a test catches before any build ships.
func ReleaseKeys() []ed25519.PublicKey {
	keys := make([]ed25519.PublicKey, 0, len(releaseKeys))
	for _, encoded := range releaseKeys {
		raw, err := base64.StdEncoding.DecodeString(encoded)
		if err != nil || len(raw) != ed25519.PublicKeySize {
			panic("selfupdate: releaseKeys holds an entry that is not an ed25519 public key")
		}
		keys = append(keys, ed25519.PublicKey(raw))
	}
	return keys
}

// Pinned verifies against a fixed list of ed25519 keys, accepting a signature
// any one of them made. The signature is the standard base64 of the 64 raw
// bytes, as client/release/sign writes it; surrounding white space is ignored.
func Pinned(keys ...ed25519.PublicKey) Verifier {
	return func(manifest, signature []byte) error {
		raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(signature)))
		if err != nil || len(raw) != ed25519.SignatureSize {
			return errors.New("the signature is not an ed25519 signature")
		}
		for _, key := range keys {
			if len(key) == ed25519.PublicKeySize && ed25519.Verify(key, manifest, raw) {
				return nil
			}
		}
		return fmt.Errorf("the signature was made by none of the %d release key(s) this build trusts", len(keys))
	}
}
