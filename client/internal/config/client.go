package config

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"sync"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// Path is the node's config endpoint.
const Path = "/overlay/self/config"

const (
	// pollWindow is how long the mothership is asked to hold one poll open
	// (`timeout_ms`), and it is the client that names it because the client is
	// the one that cannot tell a quiet poll from a dead one. The poll is one
	// request on one connection through the overlay, already written; a gateway
	// that restarts forgets the connection, and nothing is ever sent on it
	// again that the gateway could refuse. The overlay's connections carry no
	// keep-alive and the gateway speaks HTTP/1.1, which has no ping. So the
	// only thing that ends such a poll is its bound, and the window is what
	// the bound is counted from.
	//
	// Thirty seconds is two asks a minute from an idle node where the
	// mothership's own ceiling of sixty would be one. Keep-alive on the
	// connections the overlay makes would let this go back to sixty.
	pollWindow = 30 * time.Second

	// pollMargin is what one ask is allowed beyond its window: the answer to a
	// poll that closed with nothing to say still has to cross the overlay.
	// Past the window and this, nothing is coming.
	pollMargin = 3 * time.Second

	// abandonGap is the least time between two asks given up on somebody
	// else's word (Abandon). It is what keeps a gateway that drops its
	// connections over and over from turning this loop into one ask each time.
	abandonGap = 5 * time.Second

	// defaultMinPoll is the floor between two pulls. The long poll is what
	// paces this loop, and this is only what keeps a mothership answering
	// instantly — a misconfigured window, a proxy that will not hold a
	// connection — from turning the loop into a spin.
	defaultMinPoll = time.Second

	// maxErrorBody caps how much of a refusal is quoted back. Enough to
	// recognise a proxy's complaint, not enough to fill a log.
	maxErrorBody = 2048
)

// ErrUnchanged is the mothership's 304: `since` already names the current
// revision. Not a failure — the poll's window closed with nothing to say.
var ErrUnchanged = errors.New("config: unchanged")

// ErrNotRendered is the mothership's 409: nothing has been rendered for this
// node yet. Also not a failure — the render is queued, and a node serves
// nothing until it holds a document.
var ErrNotRendered = errors.New("config: nothing rendered for this node yet")

// ErrAbandoned is an ask this client gave up itself, on being told the
// connection it was made on is gone (Abandon). Nothing was learnt about the
// mothership or this node's place, so it is neither a failure nor an answer:
// Run asks again at once.
var ErrAbandoned = errors.New("config: the poll's connection was dropped; asking again")

// CapverTooOldError is a 426: this binary speaks a node_capver below the
// mothership's floor. The floor is in the body because it is the one refusal
// the node can act on.
type CapverTooOldError struct {
	Declared int
	Floor    int
}

func (e *CapverTooOldError) Error() string {
	return fmt.Sprintf(
		"config: this connector speaks node_capver %d and the mothership's floor is %d; upgrade it",
		e.Declared, e.Floor,
	)
}

// UnknownRendererError is a document written by a renderer generation this
// binary does not know. It is refused rather than partly read, and
// only a new binary reads it — which is why it exits the way a capver floor
// does.
type UnknownRendererError struct {
	Version int
}

func (e *UnknownRendererError) Error() string {
	return fmt.Sprintf(
		"config: the document is renderer_version %d and this connector reads %d; upgrade it",
		e.Version, RendererVersion,
	)
}

// HTTPError is a status this package has no other name for. Reason is the
// mothership's own one-word `error`, which every refusal on the overlay
// listener carries, restricted to recognized public codes.
type HTTPError struct {
	StatusCode int
	Reason     string
}

func (e *HTTPError) Error() string {
	switch {
	case e.Reason != "":
		return fmt.Sprintf("config: the mothership answered %d %s", e.StatusCode, e.Reason)
	default:
		return fmt.Sprintf("config: the mothership answered %d", e.StatusCode)
	}
}

// Is makes the mothership's 401 node_revoked the same error as the head's
// answer that it holds no such node: one fact, whichever of them says it first.
func (e *HTTPError) Is(target error) bool {
	return target == tsnode.ErrNodeRevoked &&
		e.StatusCode == http.StatusUnauthorized && e.Reason == "node_revoked"
}

// Client pulls this node's config document and remembers how far it has got.
//
// One Client per node. It is safe for concurrent readers — Ready and Revision
// are what the rest of the connector asks before it serves anything — while
// Run is the single writer.
type Client struct {
	// OnUnchanged retries optional local work after a successful unchanged poll.
	OnUnchanged func()

	// Failover probes the other gateways that the network names, after a transport
	// failure or a refusal that another organization's gateway may not share. A
	// successful probe always asks for a complete document.
	Failover func(context.Context, error) (*Document, error)
	// unproven is a node that had applied no document when this was made.
	unproven bool
	full     bool // Run must fetch and apply even a previously seen revision

	base       string
	credential string
	store      *state.Store
	http       overlayhttp.Hop

	// MinPoll is the floor between two pulls. Exported for the tests, which
	// would otherwise spend a second per iteration proving the loop iterates.
	MinPoll time.Duration

	// Log is where this client says what it could not do about a refusal it
	// intends to retry. Nil is silence, which is what a test wants.
	Log func(format string, args ...any)

	// window is what `timeout_ms` names and bound is what one ask is given;
	// gap is the least time between two abandoned asks. Fields and not the
	// constants so the tests do not spend half a minute proving each.
	window, bound, gap time.Duration

	mu       sync.Mutex
	revision int64
	ready    bool
	retry    backoff

	// The ask in flight: when it was sent and how to end it. give is nil
	// between asks and once an ask has been answered.
	asked     time.Time
	give      context.CancelCauseFunc
	abandoned time.Time

	// refused is the gateway's refusal of this node for its place in an
	// organization, until a gateway serves it.
	refused error

	// failed is what the gateway in use last failed with, and failing since
	// when, where no gateway has served this node since. others is that Run is
	// to ask the other gateways next (AskOthers): turn ends the turn of the loop
	// that is under way, and early the wait before the next.
	failed  error
	failing time.Time
	others  bool
	turn    context.CancelCauseFunc
	early   chan struct{}
}

// errOthers ends a turn of the loop for AskOthers. The next one begins with the
// other gateways.
var errOthers = errors.New("config: the other gateways are asked first")

// New builds a client for one node.
//
// hop is the connector's way to 6net — the transport whose dials are pinned to
// this node's source address in the gateway's organization (tsnode.DialInOrg),
// and the roots it verifies the gateway with. A nil one gets a plain client
// that verifies with none, which is what the tests use.
//
// It is a Hop and not a bare client because this loop is where a node says
// which roots it trusts and where it is handed new ones. Every pull names the
// roots the hop is verifying with (`trust`), and every document's roots are
// installed in the hop once the document has been applied. A caller with a
// client that cannot take on new roots has to say so (overlayhttp.Unpinned),
// and then reports none.
//
// **The cursor starts at NoRevision however far the state file says this node
// once got.** A config document is applied into memory — grants, listeners,
// the relay — so a restarted process holds none of it, and a `since` seeded
// from disk would ask for something newer than a document it does not have,
// be told 304, and never become Ready: no grants, no listeners, and a
// heartbeat loop waiting on a readiness that could not arrive. So a restart
// asks for the whole document and applies it, which is free — every apply is
// a full replace.
//
// node.LastRevision stays what it is: the record of what this node did apply,
// for `6net status` and for whoever is reading an incident. It is not a
// resume point and nothing here reads it as one.
func New(baseURL string, node state.Node, store *state.Store, hop overlayhttp.Hop) *Client {
	if hop == nil {
		hop = overlayhttp.Unpinned(&http.Client{Timeout: pollWindow + pollMargin, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }})
	}

	return &Client{
		base:       baseURL,
		credential: node.NodeCredential,
		unproven:   node.LastRevision == state.NoRevision,
		store:      store,
		http:       hop,
		MinPoll:    defaultMinPoll,
		revision:   state.NoRevision,
		window:     pollWindow,
		bound:      pollWindow + pollMargin,
		gap:        abandonGap,
		early:      make(chan struct{}, 1),
	}
}

// Ready reports whether this node holds a config document. **It serves nothing
// until this is true**.
func (c *Client) Ready() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.ready
}

// Refused is the gateway's refusal of this node for its place in an organization
// (unknown_peer, organization_closed, claim_expired), from the ask that got it until
// a gateway serves the node. It is nil otherwise, and a failure that is no such
// refusal does not change it.
//
// A refused node asks for its config and for nothing else: 6net refuses whatever
// comes from its address alike, and the config is how it learns that it is served
// again. So every report asks here before it sends.
func (c *Client) Refused() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.refused
}

// Failing is since when this node's gateway has failed it, so that it looks for
// another, with no gateway having served it since. It is zero otherwise, and always
// where there is no Failover.
func (c *Client) Failing() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.failing
}

// AskOthers has Run ask the other gateways at once, in place of the ask that is under
// way or the wait before the next one. It is for whoever sees that the network names
// one that was not asked. It answers false, and does nothing, unless Failing.
func (c *Client) AskOthers() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.failed == nil || c.others {
		return false
	}
	c.others = true
	if c.turn != nil {
		c.turn(errOthers)
	}
	select {
	case c.early <- struct{}{}:
	default:
	}
	return true
}

// begin is the start of one turn of the loop. What it answers is the failure to ask
// the other gateways for, if that is how the turn is to begin.
func (c *Client) begin(turn context.CancelCauseFunc) (others error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.others {
		others = c.failed
	}
	c.others, c.turn = false, turn
	select {
	case <-c.early:
	default:
	}
	return others
}

func (c *Client) ended() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.turn = nil
}

// failedWith notes what the gateway in use answered an ask with. elsewhere says that
// it is something another gateway may not share.
func (c *Client) failedWith(err error, elsewhere bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if noPlace(err) {
		c.refused = err
	}
	switch {
	case !elsewhere:
		c.failed, c.failing = nil, time.Time{}
	case c.failed == nil:
		c.failed, c.failing = err, time.Now()
	default:
		c.failed = err
	}
}

// served notes that a gateway answered this node for its config.
func (c *Client) served() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.refused, c.failed, c.failing, c.others = nil, nil, time.Time{}, false
}

// noPlace says whether err is a gateway's refusal of this node for its place in one
// organization.
func noPlace(err error) bool { return UnknownPeer(err) || OrganizationClosed(err) || ClaimExpired(err) }

// Revision is the config revision this node has applied, or state.NoRevision.
func (c *Client) Revision() int64 {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.revision
}

// Pull asks once for a document newer than the one this node holds.
//
// It decodes and validates; it does not apply. The cursor moves in Run, after
// the document has actually been taken on — a cursor moved by the decode would
// mean a document the node failed to apply is never offered again.
func (c *Client) Pull(ctx context.Context) (*Document, error) {
	return c.pull(ctx, c.Revision())
}

func (c *Client) pull(ctx context.Context, revision int64) (*Document, error) {
	// The bound on one attempt, and it is the context's rather than the
	// client's: the connector's HTTP client dials through the overlay and has
	// no Timeout of its own, so without this a pull that never answers is a
	// loop that never turns again.
	//
	// Under it, the handle Abandon ends this ask by. It is taken before the
	// request is made and given back as soon as there is an answer, so an ask
	// is only ever given up while it is still waiting for one.
	ctx, give := context.WithCancelCause(ctx)
	defer give(nil)
	ctx, cancel := context.WithTimeout(ctx, c.bound)
	defer cancel()

	request, err := http.NewRequestWithContext(ctx, http.MethodGet, c.base+Path, nil)
	if err != nil {
		return nil, fmt.Errorf("config: building the request: %w", err)
	}

	query := request.URL.Query()

	// No cursor before the first document: an absent `since` asks for the
	// whole document, and `since=0` would be a claim to hold revision 0.
	if revision >= 0 {
		query.Set("since", strconv.FormatInt(revision, 10))
	}

	// How long to hold this ask open when there is nothing to say. Named on
	// every ask, so the bound above is the window plus a margin whatever the
	// mothership's own ceiling is; see pollWindow.
	query.Set("timeout_ms", strconv.FormatInt(c.window.Milliseconds(), 10))

	// The roots this request is about to be verified with. 6net replaces its
	// gateway's root only once every node has named the new one here, so this
	// is read off the hop and never off a document or the state file: a node
	// that named roots it had been handed and was not yet using would be
	// counted ready and then lose the gateway. A hop that verifies with none
	// names none, and 6net counts a node that names none as not ready.
	//
	// And the document they are from, because this is said before the answer
	// to it: the answer may carry roots that replace these, and what was said
	// here is then no longer so. 6net counts what a node says only of the
	// document it says it of. There is none until the first document, when
	// the roots are the ones this process was started with.
	if trust, from := c.http.Trust(); trust != "" {
		query.Set("trust", trust)
		if from != overlayhttp.NoDocument {
			query.Set("trust_from", strconv.FormatInt(from, 10))
		}
	}
	request.URL.RawQuery = query.Encode()

	request.Header.Set("Authorization", "Bearer "+c.credential)
	request.Header.Set("X-Node-Capver", strconv.Itoa(version.NodeCapver))
	request.Header.Set("Accept", "application/json")

	c.asking(give)
	response, err := c.http.Do(request)
	c.answered()

	// Given up, and not failed: an ask that ended because Abandon ended it,
	// or one whose answer began to arrive in the instant it did, which can no
	// longer be read. One that failed by itself is a failure whatever was said
	// about its connection afterwards.
	if context.Cause(ctx) == ErrAbandoned &&
		(err == nil || errors.Is(err, context.Canceled) || errors.Is(err, ErrAbandoned)) {
		if response != nil {
			response.Body.Close()
		}
		return nil, ErrAbandoned
	}

	if c.unproven && !c.Ready() && overlayhttp.Untrusted(err) {
		return nil, fmt.Errorf("config: %s (pulling: %w)", overlayhttp.UntrustedGateway, err)
	}
	if err != nil {
		// A transport failure is the overlay being unreachable, which is the
		// thing the backoff exists for.
		return nil, fmt.Errorf("config: pulling: %w", err)
	}
	defer response.Body.Close()

	return decode(response)
}

func (c *Client) asking(give context.CancelCauseFunc) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.asked, c.give = time.Now(), give
}

func (c *Client) answered() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.give = nil
}

// Abandon ends the ask in flight, if it was sent before `before`, and has Run
// ask again at once.
//
// It is for whoever shares this client's way to the gateway and has just seen
// that way fail: another request reset on a connection kept from before, or
// answered on a new connection after one could not be made. A gateway that
// dropped one connection dropped them all, and the poll is the one that cannot
// find out for itself (see pollWindow). `before` is when the request that
// found out was sent: an ask sent since then is left alone, because it went
// out after the gateway had gone and finds out as that request did.
//
// It does nothing between asks, to an ask that has been answered, or within
// abandonGap of the last ask it ended, so the most it adds is one ask in that
// gap however often it is called. An ask it leaves alone still ends at its own
// bound.
func (c *Client) Abandon(before time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()

	if c.give == nil || !c.asked.Before(before) {
		return
	}

	now := time.Now()
	if !c.abandoned.IsZero() && now.Sub(c.abandoned) < c.gap {
		return
	}

	c.abandoned = now
	c.give(ErrAbandoned)
	c.give = nil
}

func decode(response *http.Response) (*Document, error) {
	switch response.StatusCode {
	case http.StatusOK:
		return readDocument(response.Body)

	case http.StatusNotModified:
		return nil, ErrUnchanged

	// The node has no document at all. The server uses 409 for the same
	// shape for the head's World: "not the state you asked about", without
	// also meaning "and never will be".
	case http.StatusConflict:
		return nil, ErrNotRendered

	case http.StatusUpgradeRequired:
		return nil, exitcodes.Wrap(exitcodes.CapverTooOld, capverTooOld(response))

	// A 401 is two different things wearing one status, and only one of them
	// is this node's fault — see fatal401.
	case http.StatusUnauthorized:
		return nil, unauthorized(response)

	// Every request this client sends carries the capver header, so a 400 is a
	// proxy rewriting it or a binary talking to something that is not the
	// overlay listener. Retrying re-sends the same header.
	case http.StatusBadRequest:
		return nil, exitcodes.Wrap(exitcodes.Failure, refusal(response))

	// A 403 is among these. It is about the address this node asked from, and
	// not about the node: unknown_peer is answered alike for an address that
	// was withdrawn and for one that 6net does not know, and a node cannot
	// tell which. That it was revoked is said in so many words, by
	// node_revoked or by the head.
	default:
		return nil, refusal(response)
	}
}

func readDocument(body io.Reader) (*Document, error) {
	var doc Document
	if err := json.NewDecoder(body).Decode(&doc); err != nil {
		return nil, fmt.Errorf("config: reading the document: %w", err)
	}

	// Before anything else is read off it: a version this binary does not know
	// may have moved the meaning of every field below.
	if doc.RendererVersion != RendererVersion {
		return nil, exitcodes.Wrap(
			exitcodes.CapverTooOld,
			&UnknownRendererError{Version: doc.RendererVersion},
		)
	}

	return &doc, nil
}

// credentialRefusals are the 401s that are about the bearer this node
// presented. Everything else the overlay listener answers 401 to is about the
// PEER — no X-Overlay-Peer, two of them, or a verifier that would not believe
// the one there was — and every one of those is the gateway being
// misconfigured or a signature that has gone stale, which a node cannot fix by
// enrolling again and which the next request may well not see.
//
// So the fatal list is named rather than derived. Reading it the other way
// round — retry unless the reason is one this file knows — would make a node
// whose credential was refused sit in a backoff loop forever instead of
// telling its supervisor to enrol it again.
var credentialRefusals = map[string]bool{
	"no_credential":  true,
	"bad_credential": true,
	"node_revoked":   true,
}

// unauthorized decides whether a 401 ends this process.
func unauthorized(response *http.Response) error {
	err := refusal(response)

	var refused *HTTPError
	if errors.As(err, &refused) && credentialRefusals[refused.Reason] {
		return exitcodes.Wrap(exitcodes.EnrollRefused, err)
	}

	return err
}

func capverTooOld(response *http.Response) error {
	var body struct {
		Floor int `json:"floor"`
	}
	_ = json.NewDecoder(io.LimitReader(response.Body, maxErrorBody)).Decode(&body)

	return &CapverTooOldError{Declared: version.NodeCapver, Floor: body.Floor}
}

// refusal reads the mothership's one-word `error`, which every refusal on the
// overlay listener carries, and falls back to whatever did arrive.
func refusal(response *http.Response) error {
	raw, _ := io.ReadAll(io.LimitReader(response.Body, maxErrorBody))

	var body struct {
		Error string `json:"error"`
	}
	_ = json.Unmarshal(raw, &body)

	// A proxy or malformed response may echo submitted secrets.
	switch body.Error {
	case "material_purged", "refused", "compromised", "unknown_peer", "organization_closed", "claim_expired", "invalid_request", "no_overlay_peer", "ambiguous_peer", "peer_unverified", "no_credential", "bad_credential", "node_revoked":
		return &HTTPError{StatusCode: response.StatusCode, Reason: body.Error}
	default:
		return &HTTPError{StatusCode: response.StatusCode}
	}
}

// UnknownPeer identifies a retryable refusal specific to the source
// organization: 6net knows no place at the address this node asked from.
func UnknownPeer(err error) bool {
	var refused *HTTPError
	return errors.As(err, &refused) && refused.StatusCode == http.StatusForbidden && refused.Reason == "unknown_peer"
}

// OrganizationClosed identifies a retryable refusal for a closed source organization.
func OrganizationClosed(err error) bool {
	var refused *HTTPError
	return errors.As(err, &refused) && refused.StatusCode == http.StatusUnauthorized && refused.Reason == "organization_closed"
}

// ClaimExpired identifies a retryable refusal for a source organization this
// device's sign-in has lapsed in. It ends when somebody signs in on the device
// again, and until then another organization's gateway may still answer.
func ClaimExpired(err error) bool {
	var refused *HTTPError
	return errors.As(err, &refused) && refused.StatusCode == http.StatusUnauthorized && refused.Reason == "claim_expired"
}

// Run pulls, applies, and keeps pulling until ctx is cancelled or a fatal
// refusal arrives.
//
// apply is what the rest of the connector does with a document — bind
// listeners, set grants, start the relay. Its failure is retryable and leaves
// the cursor alone, because a document the node could not take on is one it
// still needs.
func (c *Client) Run(ctx context.Context, apply func(*Document) error) error {
	for {
		if err := ctx.Err(); err != nil {
			return err
		}

		wait, err := c.once(ctx, apply)
		if _, fatal := exitcodes.Of(err); fatal {
			return err
		}

		// A retryable refusal is the one thing this loop can neither fix nor
		// report anywhere else: it comes back, waits, and comes back again. A
		// node whose gateway has stopped signing peer headers would otherwise
		// sit silent for as long as it takes somebody to notice.
		switch {
		case ctx.Err() != nil, err == nil, errors.Is(err, ErrUnchanged), errors.Is(err, ErrNotRendered), errors.Is(err, errOthers):
		case errors.Is(err, ErrAbandoned):
			c.logf("%v", err)
		default:
			c.logf("error: %v; trying again in %s", err, wait)
		}

		if wait > 0 {
			timer := time.NewTimer(wait)
			select {
			case <-ctx.Done():
				timer.Stop()
				return ctx.Err()
			case <-timer.C:
			case <-c.early:
				timer.Stop()
			}
		}
	}
}

// once is one turn of the loop: what it answers is how long to wait before the
// next one, and the error is for the caller to decide fatality on.
func (c *Client) once(ctx context.Context, apply func(*Document) error) (time.Duration, error) {
	revision := c.Revision()
	if c.full {
		revision = state.NoRevision
	}
	turn, end := context.WithCancelCause(ctx)
	defer end(nil)
	var doc *Document
	err := c.begin(end)
	defer c.ended()
	if err == nil {
		doc, err = c.pull(turn, revision)
	}
	// Ended for AskOthers, and with no answer of its own.
	passed := func() bool {
		_, fatal := exitcodes.Of(err)
		return err != nil && !fatal && !errors.Is(err, ErrUnchanged) && !errors.Is(err, ErrNotRendered) &&
			context.Cause(turn) == errOthers
	}
	if passed() {
		return 0, errOthers
	}
	if errors.Is(err, ErrAbandoned) {
		// Straight back, with no wait and no probe of another gateway: the
		// ask was given up because its connection was, which says nothing
		// about this gateway or this node's place behind it. If the gateway
		// is not back, the ask that follows fails as any other does.
		return 0, err
	}

	var transport *url.Error
	elsewhere := c.Failover != nil && ctx.Err() == nil && (noPlace(err) || errors.As(err, &transport))
	if err != nil && ctx.Err() == nil && !errors.Is(err, ErrUnchanged) && !errors.Is(err, ErrNotRendered) {
		c.failedWith(err, elsewhere)
	}
	if elsewhere {
		doc, err = c.Failover(turn, err)
		if passed() {
			return 0, errOthers
		}
		if err == nil || errors.Is(err, ErrUnchanged) || errors.Is(err, ErrNotRendered) {
			// Never refresh the previous organization's binding on a probe's 304.
			c.full = true
		}
	}

	if err == nil || errors.Is(err, ErrUnchanged) || errors.Is(err, ErrNotRendered) {
		c.served()
	}

	switch {
	case errors.Is(err, ErrUnchanged), errors.Is(err, ErrNotRendered):
		// The mothership answered; there is simply nothing new. Its own window
		// is the pacing and MinPoll is only the guard against one that is not.
		c.reset()
		if !c.full && errors.Is(err, ErrUnchanged) && c.Ready() && c.OnUnchanged != nil {
			c.OnUnchanged()
		}
		return c.MinPoll, err

	case err != nil:
		return c.backoff(), err
	}

	// The document this node already holds, offered again. A mothership that
	// answers 200 to a `since` naming its own current revision is not one this
	// loop should spin against, and re-applying costs a listener reconcile for
	// nothing.
	if !c.full && doc.Revision == c.Revision() {
		if c.Ready() && c.OnUnchanged != nil {
			c.OnUnchanged()
		}
		c.reset()
		return c.MinPoll, nil
	}

	if err := apply(doc); err != nil {
		return c.backoff(), fmt.Errorf("config: applying revision %d: %w", doc.Revision, err)
	}

	// After apply, which is where a mode writes the roots down, and before the
	// next pull, which is where they are named. In that order a node never
	// names roots a restart would bring it back without. A failure leaves the
	// cursor where it was, so the document is offered and tried again.
	if err := c.http.Install(doc.Gateway.CAPEM, doc.Revision); err != nil {
		return c.backoff(), fmt.Errorf("config: trusting the roots in revision %d: %w", doc.Revision, err)
	}

	c.full = false
	c.applied(doc.Revision)
	// Straight back for the next one: the request that follows carries the
	// revision just applied and is held open by the mothership.
	return 0, nil
}

// applied records a document the node has taken on: the revision is written
// down so a restart resumes rather than re-applying, and only then does the
// node say it is ready.
//
// The disk write comes first because Ready is what the rest of the connector
// waits on, and a node that announced itself ready before its cursor was
// durable would be one whose next restart quietly re-applied the document it
// had just told everybody it held.
//
// A cursor that could not be persisted is one that will be re-fetched after a
// restart, which costs a single document — not worth refusing a document the
// node has already applied over.
func (c *Client) applied(revision int64) {
	if err := c.store.AdvanceRevision(revision); err != nil {
		c.logf("config: could not record revision %d: %v", revision, err)
	}

	c.mu.Lock()
	defer c.mu.Unlock()
	c.revision = revision
	c.ready = true
	c.retry.reset()
}

func (c *Client) reset() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.retry.reset()
}

func (c *Client) backoff() time.Duration {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.retry.next()
}

func (c *Client) logf(format string, args ...any) {
	if c.Log != nil {
		c.Log(format, args...)
	}
}
