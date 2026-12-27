// Package sixnet runs one persistent overlay identity across all its organizations.
package sixnet

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/forward"
	"github.com/sho/6net/client/internal/origin"
	"github.com/sho/6net/client/internal/product"
	"github.com/sho/6net/client/internal/serve"
	"github.com/sho/6net/client/internal/socks"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/status"
	"golang.org/x/sys/unix"
)

type ProductConfig = product.ProductConfig
type Lifecycle = serve.Lifecycle
type Binding = serve.Binding
type Gateway = config.Gateway
type Status = status.Snapshot
type StatusState = status.State
type Enrollment = state.Enrollment
type ForwardSpec = forward.Spec

const (
	// DefaultEgressPort is the default TCP port a server advertises its egress
	// relay on unless overridden.
	DefaultEgressPort = serve.DefaultEgressPort

	// StaleAfter is how old a status or diagnostic snapshot must be before it
	// is considered stale.
	StaleAfter = status.StaleAfter

	StateNotEnrolled StatusState = status.NotEnrolled
	StateEnrolled    StatusState = status.Enrolled
	StateJoined      StatusState = status.Joined
	StateLive        StatusState = status.Live
	StateUnreadable  StatusState = status.Unreadable

	// StateRevoked is the state of a device whose daemon learned that it was
	// revoked and stopped. Its state directory is left as it was.
	StateRevoked StatusState = status.Revoked

	// StatusRevoked is StateRevoked.
	StatusRevoked = StateRevoked
)

func DefaultProduct() ProductConfig { return product.Default() }

// ParseForward parses a `<kind>=<absolute-unix-socket>` forward specification.
func ParseForward(value string) (ForwardSpec, error) { return forward.Parse(value) }

// SiteRuntimeForward returns the default forward specification used by Sites guests.
func SiteRuntimeForward() ForwardSpec { return forward.SiteRuntime() }

// SiteRuntimeForwardFor returns a site_runtime forward specification pinned to
// socket (or the default "/run/6net-sites/http.sock" when socket is empty).
func SiteRuntimeForwardFor(socket string) (ForwardSpec, error) {
	return forward.SiteRuntimeFor(socket)
}

// ForwardKinds returns a copy of the service kinds accepted by ParseForward.
func ForwardKinds() []string { return append([]string(nil), forward.Kinds...) }

// DecodeEnrollment accepts the inner object or a control API response. The
// caller supplies the trusted self-revocation origin separately. Neither the
// head nor an origin embedded in the untrusted document can select it.
func DecodeEnrollment(r io.Reader, trustedOrigin string) (Enrollment, error) {
	const limit = 64 << 10
	raw, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil || len(raw) > limit {
		return Enrollment{}, errors.New("cannot read enrollment (maximum 64 KiB)")
	}
	var envelope struct {
		Enrollment json.RawMessage `json:"enrollment"`
	}
	invalid := errors.New("invalid enrollment JSON")
	if json.Unmarshal(raw, &envelope) != nil {
		return Enrollment{}, invalid
	}
	if envelope.Enrollment != nil {
		raw = envelope.Enrollment
	}
	var e Enrollment
	if json.Unmarshal(raw, &e) != nil {
		return Enrollment{}, invalid
	}
	e.Origin, err = origin.Normalize(trustedOrigin)
	if err != nil {
		return Enrollment{}, err
	}
	if err = validate(e); err != nil {
		return Enrollment{}, err
	}
	return e, nil
}

func validate(e Enrollment) error { return validateEnrollment(e, true) }

func validateEnrollment(e Enrollment, requireOrigin bool) error {
	if e.EnrollmentID == "" || e.Nonce == "" || e.PreauthKey == "" {
		return errors.New("incomplete enrollment")
	}
	if requireOrigin || e.Origin != "" {
		if o, err := origin.Normalize(e.Origin); err != nil || o != e.Origin {
			return errors.New("invalid revocation origin")
		}
	}
	if _, err := origin.Normalize(e.HeadURL); err != nil {
		return errors.New("invalid head URL")
	}
	expiry, err := time.Parse(time.RFC3339, e.ExpiresAt)
	if err != nil || !expiry.After(time.Now()) {
		return exitcodes.Wrap(exitcodes.MaterialExpired, errors.New("expired or invalid enrollment expiry"))
	}
	if err := state.ValidateGateway(e.GatewayAddr, e.GatewayPort); err != nil {
		return err
	}
	_, _, err = enroll.Gateway(netip.AddrPortFrom(netip.MustParseAddr(e.GatewayAddr), uint16(e.GatewayPort)), e.GatewayCA, false)
	return err
}

// Client uses the product daemon directory unless Dir is set. The zero value
// uses 6net's standalone defaults. Interface mode requires root.
type Client struct {
	Product       ProductConfig
	Dir, Hostname string
	Interface     bool
	Lifecycle     Lifecycle
	// EgressPort explicitly opts a userspace server into offering a relay.
	EgressPort int
	// Forward carries a single server-declared forwardable service to a local
	// Unix socket. Mutually exclusive with Interface; a forwarding node stays
	// in userspace and advertises no egress relay.
	Forward ForwardSpec
	// Socks5 is where programs on this machine reach the overlay through a
	// userspace node: a loopback address and port, or `unix:` and an absolute
	// socket path. Empty is no proxy. Socks5PasswordFile, if set, holds the
	// password a client must present. Mutually exclusive with Interface.
	Socks5, Socks5PasswordFile string
	// ForwardShares carries each port a userspace node shares to the same
	// port on this machine. Mutually exclusive with Interface, Forward and
	// EgressPort.
	ForwardShares bool
	Log           func(string, ...any)
}

func (c Client) store() *state.Store {
	dir := c.Dir
	if dir == "" {
		dir = c.Product.Resolve().StateDir
	}
	return &state.Store{Dir: dir}
}

// Exclusive ownership covers staging, the entire session and leave. Lock the
// directory itself so unlinking state never lets another writer slip in.
func (c Client) exclusive(fn func(*state.Store) error) error {
	store := c.store()
	if !filepath.IsAbs(store.Dir) || filepath.Clean(store.Dir) == "/" {
		return errors.New("use an absolute, dedicated state directory")
	}
	if err := os.MkdirAll(store.Dir, 0711); err != nil {
		return err
	}
	d, err := os.OpenFile(store.Dir, os.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW, 0)
	if err != nil {
		return err
	}
	defer d.Close()
	var stat unix.Stat_t
	if err := unix.Fstat(int(d.Fd()), &stat); err != nil {
		return err
	}
	if int(stat.Uid) != os.Geteuid() || stat.Mode&0022 != 0 {
		return errors.New("state directory must be owned by the running account and writable only by it")
	}
	if err := unix.Flock(int(d.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		return errors.New("device state busy, stop the running daemon first")
	}
	return fn(store)
}

// Stage saves enrollment for a later Run. A fresh join must never replace a
// live identity or reuse a key left by an interrupted first exchange.
func (c Client) Stage(e Enrollment) error {
	if err := validate(e); err != nil {
		return err
	}
	return c.exclusive(func(store *state.Store) error {
		if store.HoldsMachine() {
			if prior, err := store.LoadEnrollment(); err == nil && prior == e {
				return nil
			}
			return errors.New("device already joined or staged, use serve to resume or leave to revoke the entire device")
		}
		return store.SaveEnrollment(e)
	})
}

// Run joins or reconnects and blocks until cancellation or fatal refusal.
// Cancel the context to stop without revoking the identity. A revoked device
// ends with ErrNodeRevoked and exit code EnrollRefused, its status becomes
// StateRevoked, and its state directory is kept.
func (c Client) Run(ctx context.Context) error {
	return c.run(ctx, serve.Default(c.Log))
}

func (c Client) run(ctx context.Context, deps serve.Deps) error {
	if err := forward.CheckAllowed(c.Forward); err != nil {
		return err
	}
	if c.Forward != (ForwardSpec{}) && c.Interface {
		return exitcodes.Wrap(exitcodes.Usage, errors.New("--forward cannot be used with --interface: a forwarding node stays in userspace"))
	}
	proxy, err := socks.Parse(c.Socks5, c.Socks5PasswordFile)
	if err != nil {
		return err
	}
	if (c.Socks5 != "" || c.ForwardShares) && c.Interface {
		return exitcodes.Wrap(exitcodes.Usage, errors.New(
			"--socks5 and --forward-shares are for --userspace: with an interface, programs on this machine use the overlay directly"))
	}
	if c.ForwardShares && (c.Forward != (ForwardSpec{}) || c.EgressPort != 0) {
		return exitcodes.Wrap(exitcodes.Usage, errors.New(
			"--forward-shares cannot be used on a node that forwards a service or offers an egress relay"))
	}
	if c.Interface {
		if err := (Service{Product: c.Product}).CheckOwner(); err != nil {
			return err
		}
		if os.Geteuid() != 0 {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("system interface requires root"))
		}
		// One host route and DNS owner, even across distinct state directories.
		lock, err := os.OpenFile("/var/run/6net-interface.lock", os.O_CREATE|os.O_RDWR|unix.O_NOFOLLOW, 0600)
		if err != nil {
			return err
		}
		defer lock.Close()
		if err := unix.Flock(int(lock.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
			return errors.New("another connector owns the system interface")
		}
	}
	return c.exclusive(func(store *state.Store) error {
		if _, err := store.LoadNode(); state.IsNotEnrolled(err) {
			if e, err := store.LoadEnrollment(); err == nil {
				// Unattended supervise.Install stages OVERLAY_* enrollments with an
				// empty Origin (which is filled from the first config document).
				// When Origin is present, still enforce strict canonicalization.
				if err := validateEnrollment(e, false); err != nil {
					if _, fatal := exitcodes.Of(err); !fatal {
						return exitcodes.Wrap(exitcodes.Usage, err)
					}
					return err
				}
			}
		}
		opts := serve.Options{
			StateDir:      store.Dir,
			Hostname:      c.Hostname,
			Interface:     c.Interface,
			Product:       c.Product,
			Lifecycle:     c.Lifecycle,
			EgressPort:    c.EgressPort,
			Forward:       c.Forward,
			Socks5:        proxy,
			ForwardShares: c.ForwardShares,
		}
		return serve.Run(ctx, opts, deps)
	})
}

func (c Client) Status() (Status, error) { return status.Load(c.store(), time.Now()) }

// LoadStatus reads a status snapshot from dir using now to compute age and
// staleness.
func LoadStatus(dir string, now time.Time) (Status, error) {
	return status.Load(&state.Store{Dir: dir}, now)
}

func RenderStatus(s Status) string { return status.Render(s) }

// RenderStatusFor renders a status snapshot using the product's CLI name in
// operator hints.
func RenderStatusFor(s Status, p ProductConfig) string { return status.RenderFor(s, p) }

// Revoke confirms whole-device withdrawal without removing local files.
func (c Client) Revoke(ctx context.Context) error {
	return enroll.RevokeNode(ctx, c.store())
}

// Leave discards a staged first join or revokes across every organization.
// Failure to confirm revocation preserves credentials for a retry.
func (c Client) Leave(ctx context.Context) error {
	return c.exclusive(func(store *state.Store) error {
		staged := store.Unexchanged()
		if !staged {
			if err := enroll.RevokeNode(ctx, store); err != nil {
				return err
			}
		}
		// Keep the staged file if cleanup of the partial node key fails.
		if err := store.ClearIdentity(); err != nil {
			return err
		}
		if err := store.ClearEnrollment(); err != nil {
			return err
		}
		if c.Log != nil {
			if staged {
				c.Log("Staged enrollment removed. There was no exchanged node to revoke.")
			} else {
				c.Log("No local identity remains. Device withdrawal applies to all organizations.")
			}
		}
		return nil
	})
}
