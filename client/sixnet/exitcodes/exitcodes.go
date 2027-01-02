// Package exitcodes exposes the connector's process exit vocabulary so
// supervisors and CLIs can distinguish retryable failures from fatal refusals.
package exitcodes

import internal "github.com/sho/6net/client/internal/exitcodes"

const (
	OK              = internal.OK
	Failure         = internal.Failure
	Usage           = internal.Usage
	EnrollRefused   = internal.EnrollRefused
	MaterialExpired = internal.MaterialExpired
	CapverTooOld    = internal.CapverTooOld
	NotRunning      = internal.NotRunning
	Temporary       = internal.Temporary
	Restart         = internal.Restart
)

// Fatal marks an error the caller must not retry and carries its exit code.
type Fatal = internal.Fatal

// Wrap marks err fatal with the exit code it calls for.
func Wrap(code int, err error) error { return internal.Wrap(code, err) }

// Of reports the fatal exit code err carries, if any.
func Of(err error) (int, bool) { return internal.Of(err) }
