package advert

import (
	"fmt"
	"strings"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/version"
)

// Sound returns what of an update block can be believed: a version that is
// one, and a manifest address that is one. Every other field is dropped, and
// the result is nil when nothing is left. A dropped field reads as one the
// control plane never set, so a block that is not sound advertises less, and
// never something else.
//
// The daemon does this to what the control plane sends before it writes it
// down, and the command line does it again to what it reads: the file is the
// daemon's account's to write, and an older daemon wrote down everything.
func Sound(update *state.UpdateStatus) *state.UpdateStatus {
	if update == nil {
		return nil
	}
	var sound state.UpdateStatus
	if version.Valid(update.LatestVersion) {
		sound.LatestVersion = update.LatestVersion
	}
	if version.Valid(update.MinVersion) {
		sound.MinVersion = update.MinVersion
	}
	if Address(update.ManifestURL) == nil {
		sound.ManifestURL = update.ManifestURL
	}
	if sound == (state.UpdateStatus{}) {
		return nil
	}
	return &sound
}

// Printable returns s with every byte that is not printable ASCII written as
// an escape. A server's words can then be shown to a person without the
// server moving the cursor, clearing a line or starting a new one.
func Printable(s string) string {
	clean := true
	for i := 0; i < len(s) && clean; i++ {
		clean = s[i] >= 0x20 && s[i] <= 0x7e
	}
	if clean {
		return s
	}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if c := s[i]; c >= 0x20 && c <= 0x7e {
			b.WriteByte(c)
		} else {
			fmt.Fprintf(&b, `\x%02x`, c)
		}
	}
	return b.String()
}

// Shown wraps an error so that its message is Printable. The error under it
// is still the one errors.Is and errors.As find.
func Shown(err error) error {
	if err == nil {
		return nil
	}
	return shown{err}
}

type shown struct{ err error }

func (s shown) Error() string { return Printable(s.err.Error()) }
func (s shown) Unwrap() error { return s.err }
