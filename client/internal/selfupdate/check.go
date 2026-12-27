package selfupdate

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net/http"
	"time"

	"github.com/sho/6net/client/internal/advert"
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
// build that is not a release is neither behind nor below anything. What was
// advertised is held to advert.Sound first, so a notice names a version or
// names nothing.
func Assess(running string, advertised *state.UpdateStatus) Notice {
	notice := Notice{Running: running}
	advertised = advert.Sound(advertised)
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
	// HTTP is the client to fetch with. Nil is one that connects only to
	// public addresses and uses no proxy; a test stands in one that reaches
	// its own server. Its redirect policy is replaced by this package's
	// whatever it is.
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
	signatureURL, err := advert.SignatureAddress(manifestURL)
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
	advertised = advert.Sound(advertised)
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

// client is what a release is fetched with: the Checker's client or, with
// none, one over the public transport, and in either case this package's
// redirect policy.
func (c Checker) client() *http.Client {
	client := http.Client{Transport: public}
	if c.HTTP != nil {
		client = *c.HTTP
	}
	client.CheckRedirect = redirects
	return &client
}

func (c Checker) fetch(ctx context.Context, address string, limit int64) ([]byte, error) {
	var body bytes.Buffer
	if err := c.download(ctx, address, &body, limit); err != nil {
		return nil, err
	}
	return body.Bytes(), nil
}

// download writes what address answers to w, and fails on anything but a 200
// or on more than limit bytes.
func (c Checker) download(ctx context.Context, address string, w io.Writer, limit int64) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return err
	}
	response, err := c.client().Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		// The code and not the status line: the words after the code are the
		// server's own.
		return fmt.Errorf("%s answered %d", request.URL.Host, response.StatusCode)
	}
	written, err := io.Copy(w, io.LimitReader(response.Body, limit+1))
	if err != nil {
		return err
	}
	if written > limit {
		return fmt.Errorf("more than %d bytes", limit)
	}
	return nil
}
