// Package terminal makes untrusted text safe to include in terminal output.
package terminal

import (
	"strings"
	"unicode"
)

// Text replaces terminal controls, including embedded line breaks. Callers
// supply their own layout after sanitizing fields; decoded data stays intact.
func Text(value string) string {
	return strings.Map(func(r rune) rune {
		if r < 32 || r >= 127 && r <= 159 {
			return '\uFFFD'
		}
		return r
	}, value)
}

// Name is Text for a name a process gives itself, which is said in the middle of a
// sentence: what sets the direction of the text after it, or is not seen at all
// (Unicode's format characters, Cf), is replaced too.
func Name(value string) string {
	return strings.Map(func(r rune) rune {
		if unicode.Is(unicode.Cf, r) {
			return '\uFFFD'
		}
		return r
	}, Text(value))
}
