package selfupdate

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"

	"github.com/sho/6net/client/internal/version"
)

// Manifest is manifest.json as client/release/package.sh writes it: the
// version, and for each platform ("linux/amd64") the SHA-256 of the binary and
// where the tarball that holds it is.
type Manifest struct {
	LatestVersion string             `json:"latest_version"`
	Checksums     map[string]string  `json:"checksums"`
	Archives      map[string]Archive `json:"archives"`
}

// Archive is one platform's tarball.
type Archive struct {
	URL    string `json:"url"`
	SHA256 string `json:"sha256"`
}

// ParseManifest reads a manifest and refuses one that is not well formed.
// Call it on bytes a Verifier has accepted: it checks shape, not origin.
func ParseManifest(raw []byte) (Manifest, error) {
	var manifest Manifest
	if err := json.Unmarshal(raw, &manifest); err != nil {
		return Manifest{}, errors.New("the manifest is not JSON")
	}
	if _, ok := version.Compare(manifest.LatestVersion, manifest.LatestVersion); !ok {
		return Manifest{}, errors.New("the manifest names no release version")
	}
	for platform, sum := range manifest.Checksums {
		if !isSHA256(sum) {
			return Manifest{}, fmt.Errorf("the manifest's checksum for %s is not a SHA-256", platform)
		}
	}
	for platform, archive := range manifest.Archives {
		if !isSHA256(archive.SHA256) {
			return Manifest{}, fmt.Errorf("the manifest's archive checksum for %s is not a SHA-256", platform)
		}
		if err := httpsOnly(archive.URL); err != nil {
			return Manifest{}, fmt.Errorf("the manifest's archive for %s: %w", platform, err)
		}
	}
	return manifest, nil
}

func isSHA256(s string) bool {
	raw, err := hex.DecodeString(s)
	return err == nil && len(raw) == 32
}

// httpsOnly refuses every URL that is not an absolute https one. The
// signature is what makes a download trustworthy; https keeps what is being
// asked for, and by which machine, from everyone on the path.
func httpsOnly(raw string) error {
	parsed, err := url.Parse(raw)
	if err != nil || parsed.Scheme != "https" || parsed.Host == "" {
		return errors.New("not an https URL")
	}
	return nil
}
