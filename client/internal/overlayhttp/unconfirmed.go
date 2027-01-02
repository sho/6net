package overlayhttp

import (
	"crypto/x509"
	"errors"
)

// WaitingForGateway is what a wait for the gateway says, in the log of the program
// that waits and in `6net status`.
const WaitingForGateway = "waiting for the network to name its gateway; nothing has been sent to the one written here"

// UntrustedGateway is what is said of a gateway whose certificate the roots this
// machine was given do not vouch for, by a machine that has applied no config
// document yet. Its roots are then the ones it was enrolled with, and nothing but
// another enrollment gives it others.
const UntrustedGateway = "the gateway's certificate is not one this machine was told to trust: enroll this machine again"

// Untrusted says whether err is a call that ended, before it sent anything, over
// a certificate from an issuer that the client's roots do not vouch for.
func Untrusted(err error) bool { return errors.As(err, new(x509.UnknownAuthorityError)) }
