// Command sign signs a release's update manifest, and checks a signature, for
// the release workflow. It is not part of the client.
//
//	sign sign MANIFEST SIGNATURE   write MANIFEST's signature to SIGNATURE
//	sign verify MANIFEST SIGNATURE check it against the keys the client trusts
//	sign public                    print the public half, for the client's list
//	sign check MANIFEST            say whether a client would read MANIFEST at all
//
// The private key is read from the environment variable
// CLIENT_MANIFEST_SIGNING_KEY and from nowhere else: the PEM that
// `openssl genpkey -algorithm ed25519` writes. It is never an argument, never
// written anywhere and never printed.
//
// sign refuses a key the client at this commit does not trust. A manifest
// signed with a key no client holds would be a release no client can install.
package main

import (
	"crypto/ed25519"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"errors"
	"fmt"
	"os"

	"github.com/sho/6net/client/internal/selfupdate"
)

const keyEnv = "CLIENT_MANIFEST_SIGNING_KEY"

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "sign:", err)
		os.Exit(1)
	}
}

func run(args []string) error {
	switch {
	case len(args) == 3 && args[0] == "sign":
		manifest, err := os.ReadFile(args[1])
		if err != nil {
			return err
		}
		signature, err := sign(manifest, os.Getenv(keyEnv), selfupdate.ReleaseKeys())
		if err != nil {
			return err
		}
		return os.WriteFile(args[2], signature, 0644)

	case len(args) == 3 && args[0] == "verify":
		manifest, err := os.ReadFile(args[1])
		if err != nil {
			return err
		}
		signature, err := os.ReadFile(args[2])
		if err != nil {
			return err
		}
		verify := selfupdate.Compiled()
		if verify == nil {
			return errors.New("the client at this commit trusts no release key, so nothing can be verified")
		}
		if err := verify(manifest, signature); err != nil {
			return err
		}
		_, err = selfupdate.ParseManifest(manifest)
		return err

	case len(args) == 2 && args[0] == "check":
		// No key and no signature: the client's own reader, on a manifest a
		// build has just written.
		manifest, err := os.ReadFile(args[1])
		if err != nil {
			return err
		}
		_, err = selfupdate.ParseManifest(manifest)
		return err

	case len(args) == 1 && args[0] == "public":
		private, err := privateKey(os.Getenv(keyEnv))
		if err != nil {
			return err
		}
		fmt.Println(base64.StdEncoding.EncodeToString(private.Public().(ed25519.PublicKey)))
		return nil
	}
	return errors.New("usage: sign sign MANIFEST SIGNATURE | sign verify MANIFEST SIGNATURE | sign public | sign check MANIFEST")
}

// sign returns the signature file for manifest: the standard base64 of the
// raw signature and a newline. It signs only a well-formed manifest, and only
// with a key in trusted.
func sign(manifest []byte, keyPEM string, trusted []ed25519.PublicKey) ([]byte, error) {
	if _, err := selfupdate.ParseManifest(manifest); err != nil {
		return nil, err
	}
	private, err := privateKey(keyPEM)
	if err != nil {
		return nil, err
	}
	public := private.Public().(ed25519.PublicKey)
	listed := false
	for _, key := range trusted {
		listed = listed || key.Equal(public)
	}
	if !listed {
		return nil, fmt.Errorf("the key in %s is not one the client at this commit trusts: "+
			"add its public half to client/internal/selfupdate/keys.go one release before signing with it", keyEnv)
	}
	signature := base64.StdEncoding.EncodeToString(ed25519.Sign(private, manifest)) + "\n"
	if err := selfupdate.Pinned(trusted...)(manifest, []byte(signature)); err != nil {
		return nil, fmt.Errorf("the signature just made does not verify: %w", err)
	}
	return []byte(signature), nil
}

// privateKey reads an ed25519 private key from PKCS#8 PEM. No error names
// any part of the key.
func privateKey(keyPEM string) (ed25519.PrivateKey, error) {
	if keyPEM == "" {
		return nil, fmt.Errorf("%s is not set", keyEnv)
	}
	block, _ := pem.Decode([]byte(keyPEM))
	if block == nil || block.Type != "PRIVATE KEY" {
		return nil, fmt.Errorf("%s is not a PEM private key", keyEnv)
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("%s is not a PKCS#8 private key", keyEnv)
	}
	private, ok := parsed.(ed25519.PrivateKey)
	if !ok {
		return nil, fmt.Errorf("%s is not an ed25519 key", keyEnv)
	}
	return private, nil
}
