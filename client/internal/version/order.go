package version

import (
	"strconv"
	"strings"
)

// Compare orders two release strings by semantic version precedence: -1 when
// a is older than b, 0 when neither is, 1 when a is newer. ok is false when
// either is not a release version, which is every unstamped and "dev" build,
// and then nothing may be concluded from the number.
//
// Versions are written the way the control plane writes them, without a
// leading "v", and are read by the grammar the control plane reads them by
// (see parse). Build metadata after "+" is not part of the order.
func Compare(a, b string) (order int, ok bool) {
	x, okA := parse(a)
	y, okB := parse(b)
	if !okA || !okB {
		return 0, false
	}
	for i := range x.core {
		if x.core[i] != y.core[i] {
			return sign(x.core[i] > y.core[i]), true
		}
	}
	return comparePre(x.pre, y.pre), true
}

// Valid reports whether v is a release version by the grammar parse reads.
// Such a string is made of ASCII letters, digits, ".", "-" and "+" alone, so
// it is safe to show and to put in a command a person will run.
func Valid(v string) bool {
	_, ok := parse(v)
	return ok
}

// Below reports whether running is a release older than floor. A build that is
// not a release, or a floor that is not a version, is never below.
func Below(running, floor string) bool {
	order, ok := Compare(running, floor)
	return ok && order < 0
}

// Prerelease reports whether v is a release version with a pre-release part,
// such as 1.2.0-rc.1.
func Prerelease(v string) bool {
	parsed, ok := parse(v)
	return ok && len(parsed.pre) > 0
}

type semver struct {
	core [3]uint64
	pre  []identifier
}

// identifier is one dot-separated piece of a pre-release part. It is numeric
// when it is all digits, and then orders as the number.
type identifier struct {
	text    string
	number  uint64
	numeric bool
}

// maxDigits is the longest numeric field a version may carry. It is the limit
// Elixir's Version applies, so the control plane refuses anything longer, and
// it keeps every number inside a uint64.
const maxDigits = 14

// parse reads MAJOR.MINOR.PATCH[-PRE][+BUILD] and nothing looser, so that a
// string is a version here exactly when it is one to the control plane, which
// reads it with Elixir's Version.parse. The cases both sides must agree on are
// in contracttest's connector/versions.json.
//
//   - MAJOR, MINOR and PATCH are numbers: digits only, no leading zero, at
//     most maxDigits digits.
//   - PRE and BUILD are dot-separated identifiers, none of them empty, made of
//     ASCII letters, digits and hyphens.
//   - A PRE identifier that is all digits is a number and follows the rule for
//     numbers. A BUILD identifier may be anything in the alphabet.
func parse(v string) (semver, bool) {
	var out semver
	v, build, hasBuild := strings.Cut(v, "+")
	if hasBuild {
		for _, id := range strings.Split(build, ".") {
			if !wellFormed(id) {
				return out, false
			}
		}
	}
	core, pre, hasPre := strings.Cut(v, "-")
	parts := strings.Split(core, ".")
	if len(parts) != 3 {
		return out, false
	}
	for i, part := range parts {
		n, ok := number(part)
		if !ok {
			return out, false
		}
		out.core[i] = n
	}
	if !hasPre {
		return out, true
	}
	for _, text := range strings.Split(pre, ".") {
		if !wellFormed(text) {
			return out, false
		}
		id := identifier{text: text}
		if digits(text) {
			n, ok := number(text)
			if !ok {
				return out, false
			}
			id.number, id.numeric = n, true
		}
		out.pre = append(out.pre, id)
	}
	return out, true
}

// wellFormed reports whether s is a non-empty identifier in the alphabet.
func wellFormed(s string) bool {
	return s != "" && strings.Trim(s, "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-") == ""
}

func digits(s string) bool {
	return s != "" && strings.Trim(s, "0123456789") == ""
}

// number reads a numeric field: digits only, no leading zero, and no longer
// than maxDigits.
func number(s string) (uint64, bool) {
	if !digits(s) || len(s) > maxDigits || (len(s) > 1 && s[0] == '0') {
		return 0, false
	}
	n, err := strconv.ParseUint(s, 10, 64)
	return n, err == nil
}

// comparePre orders two pre-release parts. A version with none is newer than
// the same version with one; numeric identifiers order as numbers and below
// every other identifier; a longer part is newer than its own prefix.
func comparePre(a, b []identifier) int {
	if len(a) == 0 || len(b) == 0 {
		return sign(len(a) == 0) * boolInt(len(a) != len(b))
	}
	for i := 0; i < len(a) && i < len(b); i++ {
		x, y := a[i], b[i]
		if x.text == y.text {
			continue
		}
		switch {
		case x.numeric && y.numeric:
			return sign(x.number > y.number)
		case x.numeric != y.numeric:
			return sign(y.numeric)
		default:
			return sign(x.text > y.text)
		}
	}
	if len(a) == len(b) {
		return 0
	}
	return sign(len(a) > len(b))
}

func sign(greater bool) int {
	if greater {
		return 1
	}
	return -1
}

func boolInt(b bool) int {
	if b {
		return 1
	}
	return 0
}
