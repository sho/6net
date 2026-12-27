package selfupdate

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"time"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/version"
)

// Notice is what can be said about an update for one running version.
type Notice struct {
	// Running is the version asked about.
	Running string
	// Latest is the newest release named, and empty where none was.
	Latest string
	// Min is the oldest version the control plane supports, and empty where
	// it set none.
	Min string
	// Available says Latest is a newer release than Running.
	Available bool
	// Required says Running is older than Min.
	Required bool
	// Verified says Latest came from a manifest a Verifier accepted. Without
	// it Latest is only what the control plane said.
	Verified bool
}

// Assess compares the running version with what the control plane advertised.
// It asks nobody and verifies nothing, so the notice is never Verified. A
// build that is not a release is neither behind nor below anything.
func Assess(running string, advertised *state.UpdateStatus) Notice {
	notice := Notice{Running: running}
	if advertised == nil {
		return notice
	}
	notice.Latest = advertised.LatestVersion
	notice.Min = advertised.MinVersion
	notice.Available = version.Below(running, advertised.LatestVersion)
	notice.Required = version.Below(running, advertised.MinVersion)
	return notice
}

// Checker fetches a release manifest and its signature.
type Checker struct {
	// Verify decides whether a manifest is a release. Nil is a build with no
	// release key, which fetches nothing.
	Verify Verifier
	// HTTP is the client to fetch with. Nil is one that only follows https.
	HTTP *http.Client
}

const (
	manifestLimit  = 1 << 20
	signatureLimit = 1 << 10
	fetchTimeout   = 30 * time.Second
)

// Manifest fetches the manifest at manifestURL and the signature beside it,
// and returns the manifest only if the Verifier accepts the pair. With no
// Verifier it fetches nothing and returns ErrCannotVerify.
func (c Checker) Manifest(ctx context.Context, manifestURL string) (Manifest, error) {
	if c.Verify == nil {
		return Manifest{}, ErrCannotVerify
	}
	signatureURL, err := signatureAddress(manifestURL)
	if err != nil {
		return Manifest{}, fmt.Errorf("the manifest address is %w", err)
	}
	ctx, cancel := context.WithTimeout(ctx, fetchTimeout)
	defer cancel()

	raw, err := c.fetch(ctx, manifestURL, manifestLimit)
	if err != nil {
		return Manifest{}, fmt.Errorf("fetching the manifest: %w", err)
	}
	signature, err := c.fetch(ctx, signatureURL, signatureLimit)
	if err != nil {
		return Manifest{}, fmt.Errorf("fetching the manifest's signature: %w", err)
	}
	if err := c.Verify(raw, signature); err != nil {
		return Manifest{}, fmt.Errorf("the manifest is not a signed release: %w", err)
	}
	return ParseManifest(raw)
}

// Check is Assess, with Latest taken from the signed manifest where this
// build can verify one and the control plane named where it is. The floor is
// the control plane's alone: no manifest carries it.
func (c Checker) Check(ctx context.Context, running string, advertised *state.UpdateStatus) (Notice, error) {
	notice := Assess(running, advertised)
	if c.Verify == nil || advertised == nil || advertised.ManifestURL == "" {
		return notice, nil
	}
	manifest, err := c.Manifest(ctx, advertised.ManifestURL)
	if err != nil {
		return notice, err
	}
	notice.Latest = manifest.LatestVersion
	notice.Available = version.Below(running, manifest.LatestVersion)
	notice.Verified = true
	return notice, nil
}

func (c Checker) fetch(ctx context.Context, address string, limit int64) ([]byte, error) {
	client := c.HTTP
	if client == nil {
		client = &http.Client{CheckRedirect: httpsRedirects}
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return nil, err
	}
	response, err := client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("%s answered %s", request.URL.Host, response.Status)
	}
	body, err := io.ReadAll(io.LimitReader(response.Body, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(body)) > limit {
		return nil, fmt.Errorf("more than %d bytes", limit)
	}
	return body, nil
}

// httpsRedirects follows a redirect only to another https address. A release
// host redirects a download to its storage, and that is the only reason to
// follow one at all.
func httpsRedirects(request *http.Request, via []*http.Request) error {
	if len(via) >= 5 {
		return errors.New("too many redirects")
	}
	if request.URL.Scheme != "https" {
		return errors.New("redirected to an address that is not https")
	}
	return nil
}
