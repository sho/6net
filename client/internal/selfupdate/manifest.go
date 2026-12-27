package selfupdate

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"

	"github.com/sho/6net/client/internal/advert"
	"github.com/sho/6net/client/internal/version"
)

// Manifest is manifest.json as client/release/package.sh writes it: whose
// release it is, the version, and for each platform ("linux/amd64") the
// SHA-256 of the binary and where the tarball that holds it is.
type Manifest struct {
	Product       string
	LatestVersion string
	Checksums     map[string]string
	Archives      map[string]Archive
}

// Archive is one platform's tarball.
type Archive struct {
	URL    string
	SHA256 string
}

// Product is what a manifest must say it is a release of. A key that signs
// more than one thing must not have a manifest for one read as another's.
const Product = "6net"

// ParseManifest reads a manifest and refuses one that is not well formed.
// Call it on bytes a Verifier has accepted: it checks shape, not origin.
//
// It reads exactly the fields a manifest has, spelled exactly as they are,
// each at most once. A looser reader and a stricter one can be shown the same
// signed bytes and take different releases from them, and the release
// workflow checks its manifests with a different reader than this one.
func ParseManifest(raw []byte) (Manifest, error) {
	manifest, err := decodeManifest(raw)
	if err != nil {
		return Manifest{}, fmt.Errorf("the manifest is not well formed: %w", err)
	}
	if manifest.Product != Product {
		return Manifest{}, fmt.Errorf("the manifest is not a %s release's", Product)
	}
	if !version.Valid(manifest.LatestVersion) {
		return Manifest{}, errors.New("the manifest names no release version")
	}
	for platform, sum := range manifest.Checksums {
		if !isSHA256(sum) {
			return Manifest{}, fmt.Errorf("the manifest's checksum for %q is not a SHA-256", platform)
		}
	}
	for platform, archive := range manifest.Archives {
		if !isSHA256(archive.SHA256) {
			return Manifest{}, fmt.Errorf("the manifest's archive checksum for %q is not a SHA-256", platform)
		}
		if err := advert.Address(archive.URL); err != nil {
			return Manifest{}, fmt.Errorf("the manifest's archive for %q is %w", platform, err)
		}
	}
	return manifest, nil
}

func decodeManifest(raw []byte) (Manifest, error) {
	var manifest Manifest
	dec := json.NewDecoder(bytes.NewReader(raw))
	err := object(dec, func(key string) (err error) {
		switch key {
		case "product":
			manifest.Product, err = text(dec)
		case "latest_version":
			manifest.LatestVersion, err = text(dec)
		case "checksums":
			manifest.Checksums = map[string]string{}
			err = object(dec, func(platform string) (err error) {
				manifest.Checksums[platform], err = text(dec)
				return err
			})
		case "archives":
			manifest.Archives = map[string]Archive{}
			err = object(dec, func(platform string) error {
				var archive Archive
				err := object(dec, func(key string) (err error) {
					switch key {
					case "url":
						archive.URL, err = text(dec)
					case "sha256":
						archive.SHA256, err = text(dec)
					default:
						err = fmt.Errorf("an archive has no field %q", key)
					}
					return err
				})
				manifest.Archives[platform] = archive
				return err
			})
		default:
			err = fmt.Errorf("a manifest has no field %q", key)
		}
		return err
	})
	if err != nil {
		return Manifest{}, err
	}
	if _, err := dec.Token(); err != io.EOF {
		return Manifest{}, errors.New("something follows the manifest")
	}
	return manifest, nil
}

// object reads one JSON object, handing each of its keys to field, which
// reads that key's value. A key that appears twice is refused: which of the
// two a reader takes is the reader's choice, and readers differ.
func object(dec *json.Decoder, field func(key string) error) error {
	if token, err := dec.Token(); err != nil || token != json.Delim('{') {
		return errors.New("not a JSON object where one belongs")
	}
	seen := map[string]bool{}
	for dec.More() {
		token, err := dec.Token()
		if err != nil {
			return errors.New("not JSON")
		}
		key, ok := token.(string)
		if !ok {
			return errors.New("not JSON")
		}
		if seen[key] {
			return fmt.Errorf("the field %q appears twice", key)
		}
		seen[key] = true
		if err := field(key); err != nil {
			return err
		}
	}
	if token, err := dec.Token(); err != nil || token != json.Delim('}') {
		return errors.New("not JSON")
	}
	return nil
}

// text reads one JSON string, and refuses every other kind of value.
func text(dec *json.Decoder) (string, error) {
	token, err := dec.Token()
	if err != nil {
		return "", errors.New("not JSON")
	}
	value, ok := token.(string)
	if !ok {
		return "", errors.New("a value that is not text where text belongs")
	}
	return value, nil
}

func isSHA256(s string) bool {
	raw, err := hex.DecodeString(s)
	return err == nil && len(raw) == 32
}
