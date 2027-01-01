package enroll

import (
	"crypto/x509"
	"encoding/pem"
	"errors"
	"net/url"
	"regexp"
	"strings"
	"unicode"

	"github.com/sho/6net/client/internal/origin"
	"github.com/sho/6net/client/internal/state"
)

// What an install keeps of an identity or an enrollment that another account has
// had in its hands, before root's daemon runs on it: the fields this program
// writes there, each as this program writes it, and nothing else.
//
// The address of the control server is one that a person can be shown, since one is
// asked whether it is the right one (SameHead): a scheme, a host and no more than a
// path after it, in plain ASCII. Whether it is the one they mean is not to be told
// from the address.

// UnfitError is a field that is not as this program writes it.
type UnfitError struct {
	// Field is its name in the file.
	Field string
}

func (e *UnfitError) Error() string { return "its " + e.Field + " is not one this program writes" }

const (
	maxCredential = 4096
	maxHeadURL    = 2048
	maxHostname   = 253
	maxField      = 256
)

var nodeID = regexp.MustCompile(`\A[A-Za-z0-9._:-]{1,128}\z`)

// KeptNode is what is kept of node, or an UnfitError. A case node's token and the
// revision of a config document are not: the daemon is sent the document again.
func KeptNode(node state.Node) (state.Node, error) {
	kept := state.Node{
		NodeID:         node.NodeID,
		NodeCredential: node.NodeCredential,
		LastRevision:   state.NoRevision,
		Hostname:       node.Hostname,
	}
	var err error
	switch {
	case !nodeID.MatchString(node.NodeID):
		return state.Node{}, &UnfitError{"node_id"}
	case !opaque(node.NodeCredential, maxCredential):
		return state.Node{}, &UnfitError{"node_credential"}
	case !plain(node.Hostname, maxHostname):
		return state.Node{}, &UnfitError{"hostname"}
	}
	if kept.HeadURL, err = keptHead(node.HeadURL); err != nil {
		return state.Node{}, err
	}
	if kept.Origin, err = keptOrigin(node.Origin); err != nil {
		return state.Node{}, err
	}
	if kept.GatewayAddr, kept.GatewayPort, err = keptGateway(node.GatewayAddr, node.GatewayPort); err != nil {
		return state.Node{}, err
	}
	if kept.CAPEM, err = keptCertificates(node.CAPEM, "ca_pem"); err != nil {
		return state.Node{}, err
	}
	return kept, nil
}

// KeptEnrollment is what is kept of e, or an UnfitError.
func KeptEnrollment(e state.Enrollment) (state.Enrollment, error) {
	kept := e
	var err error
	switch {
	case !opaque(e.EnrollmentID, maxField):
		return state.Enrollment{}, &UnfitError{"enrollment_id"}
	case !opaque(e.PreauthKey, maxCredential):
		return state.Enrollment{}, &UnfitError{"preauth_key"}
	case !opaque(e.Nonce, maxCredential):
		return state.Enrollment{}, &UnfitError{"nonce"}
	case !plain(e.ExpiresAt, maxField):
		return state.Enrollment{}, &UnfitError{"expires_at"}
	}
	if kept.HeadURL, err = keptHead(e.HeadURL); err != nil {
		return state.Enrollment{}, err
	}
	if kept.Origin, err = keptOrigin(e.Origin); err != nil {
		return state.Enrollment{}, err
	}
	if kept.GatewayAddr, kept.GatewayPort, err = keptGateway(e.GatewayAddr, e.GatewayPort); err != nil {
		return state.Enrollment{}, err
	}
	if kept.GatewayCA, err = keptCertificates(e.GatewayCA, "gateway_ca"); err != nil {
		return state.Enrollment{}, err
	}
	return kept, nil
}

// SameHead says whether two addresses are of one control server, however each is
// written. An empty one is nobody's.
func SameHead(a, b string) bool { return sameHead(a) != "" && sameHead(a) == sameHead(b) }

// sameHead is canonical also for an address that is no origin: one of http, which
// a network of one's own may have, or one with a path.
func sameHead(head string) string {
	head = canonical(head)
	u, err := url.Parse(head)
	if err != nil || u.User != nil || u.Hostname() == "" || u.Scheme != "http" && u.Scheme != "https" {
		return head
	}
	u.Host = strings.ToLower(u.Host)
	if port := u.Port(); u.Scheme == "http" && port == "80" || u.Scheme == "https" && port == "443" {
		u.Host = strings.TrimSuffix(u.Host, ":"+port)
	}
	return u.String()
}

// opaque says whether s is 1 to max printable ASCII characters with no space.
func opaque(s string, max int) bool {
	return s != "" && len(s) <= max && !strings.ContainsFunc(s, func(r rune) bool { return r <= ' ' || r > '~' })
}

// plain says whether s is 1 to max bytes that a terminal and a file show as they
// are.
func plain(s string, max int) bool {
	return s != "" && len(s) <= max && !strings.ContainsFunc(s, func(r rune) bool { return r == unicode.ReplacementChar || !unicode.IsPrint(r) })
}

func keptHead(head string) (string, error) {
	head = canonical(head)
	at, err := url.Parse(head)
	if err != nil || !opaque(head, maxHeadURL) || at.Scheme != "https" && at.Scheme != "http" ||
		at.Hostname() == "" || at.User != nil || strings.ContainsAny(head, "?#") {
		return "", &UnfitError{"head_url"}
	}
	return head, nil
}

func keptOrigin(from string) (string, error) {
	if from == "" {
		return "", nil
	}
	normal, err := origin.Normalize(from)
	if err != nil || !opaque(normal, maxHeadURL) {
		return "", &UnfitError{"origin"}
	}
	return normal, nil
}

// keptGateway is where the gateway is, both halves or neither, in the range a
// gateway has its address in.
func keptGateway(address string, port int) (string, int, error) {
	if address == "" && port == 0 {
		return "", 0, nil
	}
	if address == "" {
		return "", 0, &UnfitError{"gateway_addr"}
	}
	at, err := gatewayAddrPort("it", address, port)
	switch {
	case port < 1 || port > 65535:
		return "", 0, &UnfitError{"gateway_port"}
	case err != nil || state.ValidateGateway(at.Addr().String(), port) != nil:
		return "", 0, &UnfitError{"gateway_addr"}
	}
	return at.Addr().String(), port, nil
}

// keptCertificates is the certificates in text that the daemon reads there, and
// nothing that stood between them. As to the daemon, what is no certificate is
// none of them, and text with none in it is an error.
func keptCertificates(text, field string) (string, error) {
	if text == "" {
		return "", nil
	}
	var kept strings.Builder
	for rest := []byte(text); ; {
		var block *pem.Block
		if block, rest = pem.Decode(rest); block == nil {
			break
		}
		if block.Type != "CERTIFICATE" || len(block.Headers) != 0 {
			continue
		}
		if _, err := x509.ParseCertificate(block.Bytes); err != nil {
			continue
		}
		if err := pem.Encode(&kept, &pem.Block{Type: block.Type, Bytes: block.Bytes}); err != nil {
			return "", err
		}
	}
	if kept.Len() == 0 {
		return "", &UnfitError{field}
	}
	return kept.String(), nil
}

// Unfit is the field err says is not as this program writes it, and "" for any
// other error.
func Unfit(err error) string {
	var unfit *UnfitError
	if errors.As(err, &unfit) {
		return unfit.Field
	}
	return ""
}
