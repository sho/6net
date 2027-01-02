package serve

import (
	"crypto/x509"
	"errors"
	"fmt"
	"testing"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/state"
)

// The word of an untrusted gateway is there from the first certificate the roots do not
// vouch for to the first answer that is verified, and never again once it is settled.
func TestTheWordOfAnUntrustedGatewayGoesAtTheFirstVerifiedAnswer(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	d := &doubt{mark: func() *enroll.UnconfirmedMark {
		return enroll.MarkUnconfirmed(store, state.GatewayUntrustedCertificate, enroll.GatewayWaitOf(t.Context()))
	}}
	untrusted := fmt.Errorf("the handshake: %w", x509.UnknownAuthorityError{})
	for _, step := range []struct {
		what string
		do   func()
		said bool
	}{
		{"a gateway that is not reached", func() { d.heard(errors.New("unreachable")) }, false},
		{"an untrusted certificate", func() { d.heard(untrusted) }, true},
		{"another", func() { d.heard(untrusted) }, true},
		{"then a gateway that is not reached", func() { d.heard(errors.New("unreachable")) }, true},
		{"a verified answer", func() { d.heard(nil) }, false},
		{"an untrusted certificate after it", func() { d.heard(untrusted) }, true},
		{"a document", d.settle, false},
		{"an untrusted certificate after the document", func() { d.heard(untrusted) }, false},
	} {
		step.do()
		last, err := store.LoadStatus()
		if said := err == nil && last.State == state.StateGatewayUnconfirmed && last.GatewayReason == state.GatewayUntrustedCertificate; said != step.said {
			t.Errorf("after %s the status is %+v, %v, want the word there: %t", step.what, last, err, step.said)
		}
	}
	d.settle()
	(*doubt)(nil).heard(untrusted)
	(*doubt)(nil).settle()
}
